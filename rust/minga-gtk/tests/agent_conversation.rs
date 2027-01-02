//! Renders and exercises `AgentSurface` (`SurfaceKind::AgentChat`) inside a real GTK4 window
//! on a private Xvfb server with Cairo.
//!
//! Covers all 3 bundled themes (`catppuccin_frappe`, `catppuccin_latte`, `astrodark`), split
//! `GuiSurfaceLayout` placement, focused/unfocused/hidden pane label, lifecycle states and remedies,
//! markdown blocks and non-actionable local prose URLs, live/folded thinking, tool calls (source
//! link, retained output, folder recovery, failed expanded, ungrouped reads, `minga_tool_group` rows),
//! `UserSentNow`, `ApprovalToolCall` fallback, follow-output pill & Reduce Motion, incremental
//! updates, narrow width, and `:backdrop` focus-lost styling.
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
use minga_gtk::shell::intents::IntentSink;
use minga_gtk::style::{self, BundledTheme, RoleColors, Stylesheet, bundled_themes};
use minga_gtk::surface::agent::transcript::ScrollGeometry;
use minga_gtk::surface::agent::{AgentSurface, SURFACE_ID_AGENT_CHAT_CONTENT};
use minga_gtk::surface::{Presented, Surface, SurfaceKind};
use minga_model::design_tokens::ColorRole;
use minga_model::{Frame, FrameEnd, Model};
use minga_reference::build::theme_slots;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_wire::Command;
use minga_wire::generated::enums::{
    AgentApprovalDecision, AgentWorkingFolderKind, StructuredListPlacement, StructuredListSurface,
};
use minga_wire::generated::messages::{
    AgentTranscriptEntryDetails, GuiAgentChatContinueTarget, GuiAgentChatConversationTitle,
    GuiAgentChatHeader, GuiAgentChatPaneLabel, GuiAgentChatStopKeyHint,
    GuiAgentChatTranscriptFocus, GuiAgentChatWorkingFolder, GuiAgentTranscriptDetails,
    GuiStructuredList, GuiSurfaceLayout, Rect, StructuredListBanner, SurfacePlacement,
};
use minga_wire::hand::agent_conversation::{
    ApprovalAction, ApprovalCard, AutoApproval, MarkdownBlock, MarkdownContent, MessageBody,
    PreviewKind, SourceLink, StyledLine, StyledRun, ToolCall, ToolCallFooter, ToolCallHeader,
    ToolStatus, Transcript, TranscriptMessage, TranscriptUpdate, Usage,
};
use minga_wire::hand::gui_agent_chat::{
    AgentChatSection, ChatLifecycle, GuiAgentChat, LifecycleKind, LifecycleRemedy, StopTarget,
};
use minga_wire::hand::gui_theme::GuiTheme;
use minga_wire::outbound::{ApprovalDecision, GuiAction, Outbound, StartRemedy};

const CHILD: &str = "MINGA_AGENT_CONV_CHILD";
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
        "agent_conversation test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test agent_conversation ... ok");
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

fn run(text: &str, fg: u32, flags: u8, url: Option<&str>) -> StyledRun {
    StyledRun {
        text: text.as_bytes().to_vec(),
        fg,
        bg: 0,
        flags,
        url: url.map(|u| u.as_bytes().to_vec()),
    }
}

fn line(runs: Vec<StyledRun>) -> StyledLine {
    StyledLine { runs }
}

fn tool_call(
    id: u32,
    name: &str,
    step: &str,
    status: ToolStatus,
    duration_ms: u32,
    result: &str,
    preview_lines: Vec<&str>,
) -> TranscriptMessage {
    let is_error = status == ToolStatus::Error;
    let state = if is_error { 5 } else { 6 };
    let collapsed = !is_error;
    TranscriptMessage {
        id,
        body: MessageBody::ToolCall(ToolCall {
            header: ToolCallHeader {
                status,
                error: is_error,
                collapsed,
                duration_ms,
                name: name.as_bytes().to_vec(),
                summary: Vec::new(),
                state,
                step: step.as_bytes().to_vec(),
            },
            result: result.as_bytes().to_vec(),
            footer: ToolCallFooter {
                auto_approved: AutoApproval::No,
                preview_kind: PreviewKind::Diff,
                preview_lines: preview_lines
                    .into_iter()
                    .map(|l| l.as_bytes().to_vec())
                    .collect(),
            },
        }),
    }
}

fn theme_cmd(roles: &RoleColors) -> Command {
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

fn publish_frame(
    model: &mut Model,
    chrome: &mut Chrome,
    seq: u32,
    roles: &RoleColors,
    commands: Vec<Command>,
) {
    let mut all = vec![theme_cmd(roles)];
    all.extend(commands);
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
    assert!(
        matches!(status, Some(minga_model::Status::Applied(_))),
        "frame {seq} was not applied: {status:?}"
    );
    *chrome = staged.expect("frame staged").chrome;
}

fn conversation_exchange_messages() -> Vec<TranscriptMessage> {
    vec![
        TranscriptMessage {
            id: 1,
            body: MessageBody::User {
                text: b"Make the retry delay back off exponentially and cap it.".to_vec(),
            },
        },
        TranscriptMessage {
            id: 2,
            body: MessageBody::Thinking {
                collapsed: true,
                text: b"Checking retry.ex for linear backoff calculation.".to_vec(),
                duration_ms: 0,
            },
        },
        TranscriptMessage {
            id: 3,
            body: MessageBody::AssistantMarkdown {
                blocks: vec![
                    MarkdownBlock {
                        block_id: 1,
                        flags: 1,
                        content: MarkdownContent::Heading {
                            level: 2,
                            lines: vec![line(vec![run(
                                "Exponential backoff",
                                0x8CAAEE,
                                0x01,
                                None,
                            )])],
                        },
                    },
                    MarkdownBlock {
                        block_id: 2,
                        flags: 1,
                        content: MarkdownContent::Paragraph {
                            lines: vec![line(vec![
                                run("I'll update ", 0, 0, None),
                                run(
                                    "retry.ex",
                                    0x8CAAEE,
                                    0x04 | 0x08,
                                    Some("file:///home/user/retry.ex"),
                                ),
                                run(" and link the ", 0, 0, None),
                                run(
                                    "OTP docs",
                                    0x8CAAEE,
                                    0x04 | 0x08,
                                    Some("https://hexdocs.pm"),
                                ),
                                run(".", 0, 0, None),
                            ])],
                        },
                    },
                    MarkdownBlock {
                        block_id: 3,
                        flags: 1,
                        content: MarkdownContent::ListItem {
                            indent: 0,
                            ordered: false,
                            ordinal: 1,
                            lines: vec![line(vec![run("• Doubles each attempt", 0, 0, None)])],
                        },
                    },
                    MarkdownBlock {
                        block_id: 4,
                        flags: 1,
                        content: MarkdownContent::Blockquote {
                            lines: vec![line(vec![run(
                                "Capped at 30_000 ms",
                                0x949CBB,
                                0x02,
                                None,
                            )])],
                        },
                    },
                    MarkdownBlock {
                        block_id: 5,
                        flags: 1,
                        content: MarkdownContent::CodeBlock {
                            language: b"elixir".to_vec(),
                            label: b"Elixir".to_vec(),
                            target_path: b"lib/retry.ex".to_vec(),
                            capability_flags: 1,
                            lines: vec![line(vec![run(
                                "min(100 * Integer.pow(2, attempt), 30_000)",
                                0xA6D189,
                                0x10,
                                None,
                            )])],
                        },
                    },
                ],
            },
        },
        TranscriptMessage {
            id: 4,
            body: MessageBody::ToolCallWithSource {
                source: SourceLink {
                    offer: [7u8; 16],
                    label: b"retry.ex".to_vec(),
                    retained_output_offer: Some([9u8; 16]),
                },
                call: ToolCall {
                    header: ToolCallHeader {
                        status: ToolStatus::Complete,
                        error: false,
                        collapsed: true,
                        duration_ms: 140,
                        name: b"edit_file".to_vec(),
                        summary: b"lib/retry.ex".to_vec(),
                        state: 6,
                        step: b"Edited".to_vec(),
                    },
                    result: b"Updated lib/retry.ex".to_vec(),
                    footer: ToolCallFooter {
                        auto_approved: AutoApproval::No,
                        preview_kind: PreviewKind::Diff,
                        preview_lines: vec![
                            b"- attempt * 100".to_vec(),
                            b"+ min(100 * Integer.pow(2, attempt), 30_000)".to_vec(),
                        ],
                    },
                },
            },
        },
        TranscriptMessage {
            id: 5,
            body: MessageBody::Usage(Usage {
                input: 1240,
                output: 310,
                cache_read: 0,
                cache_write: 0,
                cost_micros: 45_000,
            }),
        },
    ]
}

fn streaming_and_tool_messages() -> Vec<TranscriptMessage> {
    vec![
        TranscriptMessage {
            id: 10,
            body: MessageBody::User {
                text: b"Check why tests fail and add jitter.".to_vec(),
            },
        },
        tool_call(
            11,
            "read_file",
            "Read retry.ex",
            ToolStatus::Complete,
            40,
            "ok",
            vec![],
        ),
        tool_call(
            12,
            "read_file",
            "Read retry_test.exs",
            ToolStatus::Complete,
            60,
            "ok",
            vec![],
        ),
        tool_call(
            13,
            "grep",
            "Searched for retry_delay",
            ToolStatus::Complete,
            90,
            "ok",
            vec![],
        ),
        tool_call(
            14,
            "bash",
            "Test run failed · 1 failure",
            ToolStatus::Error,
            3400,
            "1) test backs off (RetryTest)\n   expected: 200\n   got: 100",
            vec!["- expected: 200", "+ got: 100"],
        ),
        TranscriptMessage {
            id: 15,
            body: MessageBody::UserSentNow {
                text: b"Use :rand for the jitter too.".to_vec(),
            },
        },
        TranscriptMessage {
            id: 16,
            body: MessageBody::ToolCallWithFolderRecovery {
                folder_recovery_offer: [3u8; 16],
                action_label: "New conversation in folder\u{2026}".as_bytes().to_vec(),
                key_hint: b"SPC a S f".to_vec(),
                call: ToolCall {
                    header: ToolCallHeader {
                        status: ToolStatus::Denied,
                        error: false,
                        collapsed: true,
                        duration_ms: 0,
                        name: b"list_directory".to_vec(),
                        summary: Vec::new(),
                        state: 4,
                        step: b"File listing stopped. This conversation has no working folder."
                            .to_vec(),
                    },
                    result: Vec::new(),
                    footer: ToolCallFooter {
                        auto_approved: AutoApproval::No,
                        preview_kind: PreviewKind::Args,
                        preview_lines: Vec::new(),
                    },
                },
            },
        },
        TranscriptMessage {
            id: 17,
            body: MessageBody::ApprovalToolCall(ApprovalCard {
                status: 0,
                name: b"edit_file".to_vec(),
                summary: b"Allow this edit to retry.ex?".to_vec(),
                tool_call_id: b"tc-1".to_vec(),
                session_id: b"sess-1".to_vec(),
                request_id: b"req-1".to_vec(),
                preview_kind: PreviewKind::Diff,
                preview_lines: vec![b"+ base + :rand.uniform(div(base, 4))".to_vec()],
                access_lines: vec![],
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
            }),
        },
        TranscriptMessage {
            id: 18,
            body: MessageBody::Thinking {
                collapsed: false,
                text: b"Line one\nLine two\nLine three\nChecking final jitter bounds.".to_vec(),
                duration_ms: 0,
            },
        },
    ]
}

fn child() {
    gtk::init().expect("GTK starts");
    let display = gdk::Display::default().expect("default display");
    let settings = gtk::Settings::default().expect("settings");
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

    let capture_dir = std::env::var_os(CAPTURE_ENV).map(PathBuf::from);
    let sent = Rc::new(RefCell::new(Vec::<Outbound>::new()));
    let log = Rc::clone(&sent);
    let sink = IntentSink::new(move |m| {
        log.borrow_mut().push(m.clone());
        true
    });

    let agent_surface = AgentSurface::new(SurfaceKind::AgentChat, sink.clone());
    assert_eq!(agent_surface.kind(), SurfaceKind::AgentChat);
    let chat_impl = agent_surface.as_chat().expect("AgentChat has chat surface");

    // Verify parallel mount slots exist.
    assert!(!chat_impl.queue_slot().is_visible());
    assert!(!chat_impl.question_slot().is_visible());
    assert!(!chat_impl.composer_slot().is_visible());

    let container = gtk::Overlay::new();
    container.add_css_class("minga-surface");
    let bg = gtk::Box::builder().hexpand(true).vexpand(true).build();
    container.set_child(Some(&bg));

    let widget = agent_surface.widget();
    widget.set_halign(gtk::Align::Fill);
    widget.set_valign(gtk::Align::Fill);
    container.add_overlay(&widget);

    let window = gtk::Window::new();
    window.set_decorated(false);
    window.set_default_size(900, 720);
    window.set_child(Some(&container));
    window.present();
    settle(&window);

    let mut model = Model::new();
    let mut chrome = Chrome::default();

    // ── 1. Split placement + focused pane label + full conversation exchange ────────────────
    let split_layout = GuiSurfaceLayout {
        placements: Some(vec![SurfacePlacement {
            surface_id: SURFACE_ID_AGENT_CHAT_CONTENT,
            rect: Rect {
                row: 1,
                col: 45,
                width: 75,
                height: 34,
            },
            z: 2,
            hit_kind: 1,
        }]),
    };
    publish_frame(
        &mut model,
        &mut chrome,
        1,
        &frappe.roles,
        vec![
            Command::GuiSurfaceLayout(split_layout),
            Command::GuiAgentChat(GuiAgentChat {
                sections: vec![
                    AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 9,
                    }),
                    AgentChatSection::ConversationTitle(GuiAgentChatConversationTitle {
                        title: b"Make the retry delay back off exponentially".to_vec(),
                    }),
                    AgentChatSection::PaneLabel(GuiAgentChatPaneLabel { focused: 1 }),
                    AgentChatSection::StopTarget(StopTarget {
                        session_id: b"sess-1".to_vec(),
                        request_id: b"req-1".to_vec(),
                    }),
                    AgentChatSection::ContinueTarget(GuiAgentChatContinueTarget {
                        session_id: b"sess-1".to_vec(),
                        request_id: b"req-0".to_vec(),
                    }),
                ],
            }),
            Command::GuiAgentTranscript(Transcript {
                epoch: 1,
                truncated: true,
                update: TranscriptUpdate::FullReplace,
                messages: conversation_exchange_messages(),
            }),
        ],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    assert!(chat_impl.is_open());
    assert!(chat_impl.pane_label().is_shown());

    // Local markdown URL (`file:///home/user/retry.ex`) must NOT generate an anchor, while https does.
    let mut labels = Vec::new();
    collect_descendants::<gtk::Label>(&widget, &mut labels);
    assert!(
        labels
            .iter()
            .all(|l| !l.current_uri().is_some_and(|u| u.starts_with("file:"))),
        "local file URL must not be an active URI"
    );

    let frappe_split_png = render_png(&window, container.upcast_ref(), 900, 720);
    maybe_save(
        capture_dir.as_deref(),
        "agent-conv-split-focused-frappe.png",
        &frappe_split_png,
    );

    // Hit-test: editor half (left) and pane label row must pass through `contains`, body must hit.
    assert!(
        !widget.contains(10.0, 100.0),
        "left editor half must pass through"
    );
    assert!(
        !widget.contains(500.0, 5.0),
        "pane label click must fall through"
    );
    let body_bounds = chat_impl
        .body_box()
        .compute_bounds(&widget)
        .expect("body bounds");
    assert!(
        widget.contains(
            f64::from(body_bounds.x() + 20.0),
            f64::from(body_bounds.y() + 20.0)
        ),
        "body box must intercept pointer events"
    );

    // Completed successful edit rail starts collapsed; expand it to access source link and retained output.
    assert!(
        find_descendant(&widget, |b: &gtk::Button| {
            b.css_classes()
                .iter()
                .any(|c| c == "minga-agent-source-link")
        })
        .is_none(),
        "completed edit rail must start collapsed"
    );
    let edit_rail_toggle: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
        b.css_classes()
            .iter()
            .any(|c| c == "minga-agent-rail-toggle-btn")
            && find_descendant(b.upcast_ref(), |l: &gtk::Label| l.text() == "Edited 1 file")
                .is_some()
    })
    .expect("completed edit rail toggle button exists");
    assert!(
        edit_rail_toggle.is_focusable(),
        "activity rail disclosure button must be keyboard-focusable"
    );
    edit_rail_toggle.emit_clicked();
    settle(&window);

    // Test source link, retained output, earlier messages, stop/continue turn actions.
    let src_btn: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
        b.css_classes()
            .iter()
            .any(|c| c == "minga-agent-source-link")
    })
    .expect("source link button exists");
    src_btn.emit_clicked();

    let ret_btn: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
        b.css_classes()
            .iter()
            .any(|c| c == "minga-agent-tool-icon-btn")
            && b.tooltip_text().as_deref() == Some("Read retained output")
    })
    .expect("retained output button exists");
    ret_btn.emit_clicked();

    let earlier_btn: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
        b.css_classes()
            .iter()
            .any(|c| c == "minga-agent-earlier-btn")
    })
    .expect("browse earlier button exists");
    earlier_btn.emit_clicked();

    assert!(chat_impl.stop_turn());
    assert!(chat_impl.continue_turn());

    assert_eq!(
        sent.borrow().as_slice(),
        &[
            Outbound::GuiAction(GuiAction::AgentOpenTranscriptSource {
                message_id: 4,
                source_offer: [7u8; 16],
            }),
            Outbound::GuiAction(GuiAction::AgentReadRetainedOutput {
                message_id: 4,
                retained_output_offer: [9u8; 16],
            }),
            Outbound::GuiAction(GuiAction::ExecuteCommand {
                name: b"agent_retained_history".to_vec(),
            }),
            Outbound::GuiAction(GuiAction::AgentStopTurn {
                session_id: b"sess-1".to_vec(),
                request_id: b"req-1".to_vec(),
            }),
            Outbound::GuiAction(GuiAction::AgentContinueTurn {
                session_id: b"sess-1".to_vec(),
                request_id: b"req-0".to_vec(),
            }),
        ]
    );
    sent.borrow_mut().clear();

    // Unfocused pane label changes pixels.
    publish_frame(
        &mut model,
        &mut chrome,
        2,
        &frappe.roles,
        vec![Command::GuiAgentChat(GuiAgentChat {
            sections: vec![
                AgentChatSection::Header(GuiAgentChatHeader {
                    visible: 1,
                    status: 9,
                }),
                AgentChatSection::ConversationTitle(GuiAgentChatConversationTitle {
                    title: b"Make the retry delay back off exponentially".to_vec(),
                }),
                AgentChatSection::PaneLabel(GuiAgentChatPaneLabel { focused: 0 }),
            ],
        })],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    let unfocused_png = render_png(&window, container.upcast_ref(), 900, 720);
    assert_ne!(frappe_split_png, unfocused_png);
    maybe_save(
        capture_dir.as_deref(),
        "agent-conv-split-unfocused-frappe.png",
        &unfocused_png,
    );

    // ── 2. Full-window streaming + ungrouped tool rows + failed expanded + UserSentNow + Latte/Astrodark ──
    publish_frame(
        &mut model,
        &mut chrome,
        3,
        &frappe.roles,
        vec![
            Command::GuiSurfaceLayout(GuiSurfaceLayout {
                placements: Some(vec![]),
            }),
            Command::GuiAgentChat(GuiAgentChat {
                sections: vec![AgentChatSection::Header(GuiAgentChatHeader {
                    visible: 1,
                    status: 1,
                })],
            }),
            Command::GuiAgentTranscript(Transcript {
                epoch: 2,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: streaming_and_tool_messages(),
            }),
        ],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    assert!(
        !chat_impl.pane_label().is_shown(),
        "full window hides pane label"
    );

    // Verify active rail failure summary + split verb/target rows inside expanded rail,
    // verify live thinking starts collapsed and expands on click without Show all, and verify UserSentNow.
    let mut all_labels = Vec::new();
    collect_descendants::<gtk::Label>(&widget, &mut all_labels);
    assert!(
        all_labels
            .iter()
            .any(|l| l.text() == "Read 2 files, searched 1 time, 1 failed"),
        "expected activity rail failure summary"
    );
    assert!(
        all_labels.iter().any(|l| l.text() == "retry.ex"),
        "failed activity rail must default-open showing target retry.ex"
    );
    assert!(
        !all_labels.iter().any(|l| l.text().starts_with("Show all")),
        "activity rail must not show a Show all pill"
    );
    assert!(
        all_labels.iter().any(|l| l.text() == "Thinking\u{2026}"),
        "live thinking rail must start collapsed to Thinking…"
    );
    assert!(
        !all_labels
            .iter()
            .any(|l| l.text() == "Line two\nLine three\nChecking final jitter bounds."),
        "live thinking body must stay hidden while its working rail is collapsed"
    );
    let live_thinking_toggle: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
        b.css_classes()
            .iter()
            .any(|c| c == "minga-agent-rail-toggle-btn")
            && find_descendant(b.upcast_ref(), |l: &gtk::Label| {
                l.text() == "Thinking\u{2026}"
            })
            .is_some()
    })
    .expect("collapsed live thinking rail toggle button exists");
    assert!(
        live_thinking_toggle.is_focusable(),
        "active working rail disclosure button must be keyboard-focusable"
    );
    live_thinking_toggle.emit_clicked();
    settle(&window);
    let mut expanded_thinking_labels = Vec::new();
    collect_descendants::<gtk::Label>(&widget, &mut expanded_thinking_labels);
    assert!(
        expanded_thinking_labels
            .iter()
            .any(|l| l.text() == "Line two\nLine three\nChecking final jitter bounds."),
        "expanding live thinking rail must display newest 3 lines"
    );
    assert!(
        expanded_thinking_labels
            .iter()
            .any(|l| l.text() == "Working\u{2026}"),
        "expanded live thinking rail header must stay a quiet Working… summary"
    );
    assert!(
        all_labels.iter().any(|l| l.text() == "\u{2191} sent now"),
        "UserSentNow header must render"
    );

    let streaming_frappe_png = render_png(&window, container.upcast_ref(), 900, 720);
    maybe_save(
        capture_dir.as_deref(),
        "agent-conv-streaming-frappe.png",
        &streaming_frappe_png,
    );

    // Re-fold the live thinking rail before the incremental append converts it to Thought.
    let expanded_thinking_toggle: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
        b.css_classes()
            .iter()
            .any(|c| c == "minga-agent-rail-toggle-btn")
            && find_descendant(b.upcast_ref(), |l: &gtk::Label| {
                l.text() == "Working\u{2026}"
            })
            .is_some()
    })
    .expect("expanded live thinking rail toggle button exists");
    expanded_thinking_toggle.emit_clicked();
    settle(&window);

    // Collapse the failed activity rail via its header toggle, then re-expand it so the
    // remaining recovery/approval interactions below stay in their expected layout.
    let rail_toggle_btn: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
        b.css_classes()
            .iter()
            .any(|c| c == "minga-agent-rail-toggle-btn")
            && find_descendant(b.upcast_ref(), |l: &gtk::Label| {
                l.text() == "Read 2 files, searched 1 time, 1 failed"
            })
            .is_some()
    })
    .expect("activity rail toggle button exists");
    rail_toggle_btn.emit_clicked();
    settle(&window);
    let mut collapsed_labels = Vec::new();
    collect_descendants::<gtk::Label>(&widget, &mut collapsed_labels);
    assert!(
        !collapsed_labels.iter().any(|l| l.text() == "retry.ex"),
        "collapsing activity rail must hide its tool rows"
    );
    let rail_toggle_btn: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
        b.css_classes()
            .iter()
            .any(|c| c == "minga-agent-rail-toggle-btn")
            && find_descendant(b.upcast_ref(), |l: &gtk::Label| {
                l.text() == "Read 2 files, searched 1 time, 1 failed"
            })
            .is_some()
    })
    .expect("collapsed activity rail toggle button exists");
    rail_toggle_btn.emit_clicked();
    settle(&window);
    let mut reopened_labels = Vec::new();
    collect_descendants::<gtk::Label>(&widget, &mut reopened_labels);
    assert!(
        reopened_labels.iter().any(|l| l.text() == "retry.ex"),
        "re-expanding activity rail must restore retry.ex row"
    );

    // Test folder recovery & inline approval card buttons.
    let rec_btn: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
        b.css_classes()
            .iter()
            .any(|c| c == "minga-agent-recovery-btn")
    })
    .expect("folder recovery button exists");
    rec_btn.emit_clicked();

    let approve_btn: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
        b.css_classes()
            .iter()
            .any(|c| c == "minga-approval-btn-primary")
    })
    .expect("approval primary button exists");
    approve_btn.emit_clicked();

    assert_eq!(
        sent.borrow().as_slice(),
        &[
            Outbound::GuiAction(GuiAction::AgentFolderRecovery {
                message_id: 16,
                folder_recovery_offer: [3u8; 16],
            }),
            Outbound::GuiAction(GuiAction::AgentToolApproval {
                session_id: b"sess-1".to_vec(),
                request_id: b"req-1".to_vec(),
                tool_call_id: b"tc-1".to_vec(),
                decision: ApprovalDecision::Approve,
            }),
        ]
    );
    sent.borrow_mut().clear();

    // Incremental append patch: fold thinking and append answer without rebuilding turn 0 or its
    // inner item widgets even when `present_model` re-runs `set_theme` with unchanged roles.
    let turn0_ptr_before = chat_impl
        .transcript_view()
        .list_box()
        .first_child()
        .and_then(|c| c.next_sibling())
        .expect("turn 0 widget");
    let user0_lbl_before = find_descendant::<gtk::Label>(&turn0_ptr_before, |l| {
        l.has_css_class("minga-agent-user-text")
    })
    .expect("turn 0 user item label before");
    publish_frame(
        &mut model,
        &mut chrome,
        4,
        &frappe.roles,
        vec![Command::GuiAgentTranscript(Transcript {
            epoch: 2,
            truncated: false,
            update: TranscriptUpdate::Append {
                trim_front: 0,
                base_count: 8,
            },
            messages: vec![
                TranscriptMessage {
                    id: 18,
                    body: MessageBody::Thinking {
                        collapsed: true,
                        text: b"Line one\nLine two\nLine three\nChecking final jitter bounds."
                            .to_vec(),
                        duration_ms: 0,
                    },
                },
                TranscriptMessage {
                    id: 19,
                    body: MessageBody::Assistant {
                        text: b"Done. Added exponential backoff with random jitter.".to_vec(),
                    },
                },
            ],
        })],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    let turn0_ptr_after = chat_impl
        .transcript_view()
        .list_box()
        .first_child()
        .and_then(|c| c.next_sibling())
        .expect("turn 0 widget after append");
    let user0_lbl_after = find_descendant::<gtk::Label>(&turn0_ptr_after, |l| {
        l.has_css_class("minga-agent-user-text")
    })
    .expect("turn 0 user item label after");
    assert_eq!(
        turn0_ptr_before, turn0_ptr_after,
        "incremental append must reuse unchanged leading turn widgets"
    );
    assert_eq!(
        user0_lbl_before, user0_lbl_after,
        "re-presenting with unchanged roles must preserve inner transcript item widgets"
    );

    // Click folded Thought rail -> expands inline thought text locally without RPC roundtrip.
    let thought_rail_btn: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
        b.css_classes()
            .iter()
            .any(|c| c == "minga-agent-rail-toggle-btn")
            && find_descendant(b.upcast_ref(), |l: &gtk::Label| l.text() == "Thought").is_some()
    })
    .expect("folded thought rail toggle button exists");
    thought_rail_btn.emit_clicked();
    settle(&window);
    assert!(
        sent.borrow().is_empty(),
        "toggling an activity rail fold stays local without emitting AgentToolToggle"
    );
    let mut thought_labels = Vec::new();
    collect_descendants::<gtk::Label>(&widget, &mut thought_labels);
    assert!(
        thought_labels
            .iter()
            .any(|l| l.text().starts_with("Thought: Line one")),
        "expanding folded Thought rail must reveal inline thought summary"
    );

    // Theme captures: catppuccin_latte and astrodark.
    sheet.set_roles(&latte.roles);
    agent_surface.set_theme(latte.roles.clone(), EditorTheme::from_roles(&latte.roles));
    let streaming_latte_png = render_png(&window, container.upcast_ref(), 900, 720);
    assert_ne!(streaming_frappe_png, streaming_latte_png);
    maybe_save(
        capture_dir.as_deref(),
        "agent-conv-streaming-latte.png",
        &streaming_latte_png,
    );

    sheet.set_roles(&astrodark.roles);
    agent_surface.set_theme(
        astrodark.roles.clone(),
        EditorTheme::from_roles(&astrodark.roles),
    );
    let streaming_astro_png = render_png(&window, container.upcast_ref(), 900, 720);
    assert_ne!(streaming_frappe_png, streaming_astro_png);
    maybe_save(
        capture_dir.as_deref(),
        "agent-conv-streaming-astrodark.png",
        &streaming_astro_png,
    );

    // Backdrop capture on frappe.
    sheet.set_roles(&frappe.roles);
    agent_surface.set_theme(frappe.roles.clone(), EditorTheme::from_roles(&frappe.roles));
    let focused_png = render_png(&window, container.upcast_ref(), 900, 720);
    container.set_state_flags(gtk::StateFlags::BACKDROP, false);
    let backdrop_png = render_png(&window, container.upcast_ref(), 900, 720);
    assert_ne!(focused_png, backdrop_png, ":backdrop must change pixels");
    maybe_save(
        capture_dir.as_deref(),
        "agent-conv-backdrop-frappe.png",
        &backdrop_png,
    );
    container.unset_state_flags(gtk::StateFlags::BACKDROP);

    // Narrow width capture.
    window.set_default_size(380, 640);
    let narrow_png = render_png(&window, container.upcast_ref(), 380, 640);
    maybe_save(
        capture_dir.as_deref(),
        "agent-conv-narrow-frappe.png",
        &narrow_png,
    );
    window.set_default_size(900, 720);

    // ── 3. Follow-output pill + Reduce Motion transitions ─────────────────────────────────
    window.set_default_size(900, 460);
    settle(&window);
    let tv = chat_impl.transcript_view();
    assert!(tv.is_following());
    assert!(!tv.follow_pill_visible());
    // Scroll the real GtkScrolledWindow upward from the bottom so distance_from_bottom > BOTTOM_SLACK.
    let vadj = tv.scroll_adjustment();
    assert!(
        vadj.upper() > vadj.page_size() + 60.0,
        "transcript at 460px height must overflow to test real scroll: upper={} page={}",
        vadj.upper(),
        vadj.page_size()
    );
    // Scroll to the bottom first so the active prompt sits above the viewport and the sticky
    // prompt anchor bar appears, then jump back to the prompt.
    vadj.set_value((vadj.upper() - vadj.page_size()).max(0.0));
    settle(&window);
    assert!(
        tv.sticky_bar_visible(),
        "sticky prompt bar must appear when active prompt scrolls above viewport"
    );
    let sticky_btn: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
        b.css_classes()
            .iter()
            .any(|c| c == "minga-agent-sticky-bar")
    })
    .expect("sticky prompt bar button exists");
    sticky_btn.emit_clicked();
    settle(&window);
    assert!(
        !tv.sticky_bar_visible(),
        "clicking sticky prompt bar scrolls active prompt back into view and hides bar"
    );
    vadj.set_value(0.0);
    assert!(!tv.is_following());
    assert!(tv.follow_pill_visible());
    assert_eq!(
        sent.borrow().as_slice(),
        &[
            Outbound::GuiAction(GuiAction::ChatScrolledAwayFromBottom),
            Outbound::GuiAction(GuiAction::ChatVisibleAnchor {
                epoch: 2,
                entry_id: 16,
                block_index: -1,
            }),
        ]
    );
    sent.borrow_mut().clear();

    let pill_btn: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
        b.css_classes()
            .iter()
            .any(|c| c == "minga-agent-follow-pill")
    })
    .expect("follow output pill exists");
    assert!(
        pill_btn
            .css_classes()
            .iter()
            .any(|c| c == "minga-agent-follow-instant"),
        "reduce motion must mark pill instant"
    );
    let pill_png = render_png(&window, container.upcast_ref(), 900, 460);
    assert!(
        pill_btn.is_visible() && pill_btn.width() > 0 && pill_btn.height() > 0,
        "follow pill must have non-zero allocation, got {}x{} opacity={}",
        pill_btn.width(),
        pill_btn.height(),
        pill_btn.opacity(),
    );
    maybe_save(
        capture_dir.as_deref(),
        "agent-conv-follow-pill-frappe.png",
        &pill_png,
    );
    pill_btn.emit_clicked();
    settle(&window);
    assert!(tv.is_following());
    assert!(!tv.follow_pill_visible());
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::ChatReturnedToBottom)]
    );
    sent.borrow_mut().clear();

    window.set_default_size(900, 720);
    settle(&window);

    // Verify normal motion drops `.minga-agent-follow-instant`.
    settings.set_gtk_enable_animations(true);
    tv.apply_geometry_for_test(ScrollGeometry {
        offset_y: 500.0,
        visible_height: 400.0,
        content_height: 900.0,
        row_count: 10,
    });
    tv.apply_geometry_for_test(ScrollGeometry {
        offset_y: 300.0,
        visible_height: 400.0,
        content_height: 900.0,
        row_count: 10,
    });
    assert!(
        !pill_btn
            .css_classes()
            .iter()
            .any(|c| c == "minga-agent-follow-instant"),
        "normal motion must allow 200ms ease-out fade"
    );
    settings.set_gtk_enable_animations(false);
    pill_btn.emit_clicked();
    settle(&window);
    sent.borrow_mut().clear();

    // ── 4. Lifecycle error state + clickable remedy ───────────────────────────────────────
    publish_frame(
        &mut model,
        &mut chrome,
        5,
        &frappe.roles,
        vec![Command::GuiAgentChat(GuiAgentChat {
            sections: vec![
                AgentChatSection::Header(GuiAgentChatHeader {
                    visible: 1,
                    status: 3,
                }),
                AgentChatSection::Lifecycle(ChatLifecycle {
                    kind: LifecycleKind::Failed,
                    reason: b"API key missing for Anthropic provider.".to_vec(),
                    remedy: LifecycleRemedy::SetUpProvider,
                    action_label: b"Set up provider".to_vec(),
                    key_hint: b"r".to_vec(),
                    headline: b"Could not start Agent".to_vec(),
                    note: b"Your draft is saved. SPC a n starts a new session.".to_vec(),
                }),
            ],
        })],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    assert!(chat_impl.lifecycle_banner().is_shown());

    let remedy_btn: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
        b.css_classes()
            .iter()
            .any(|c| c == "minga-agent-remedy-btn")
    })
    .expect("remedy button exists");
    remedy_btn.emit_clicked();
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::AgentStartRemedy {
            remedy: StartRemedy::SetUpProvider,
        })]
    );

    let lifecycle_png = render_png(&window, container.upcast_ref(), 900, 720);
    maybe_save(
        capture_dir.as_deref(),
        "agent-conv-lifecycle-error-frappe.png",
        &lifecycle_png,
    );

    // ── 5. Consecutive ungrouped reads stay separate & minga_tool_group toggles via BEAM ──
    {
        // 5a. Three consecutive reads that the BEAM did NOT group must render as 3 separate rows.
        publish_frame(
            &mut model,
            &mut chrome,
            6,
            &frappe.roles,
            vec![
                Command::GuiAgentChat(GuiAgentChat {
                    sections: vec![AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 9,
                    })],
                }),
                Command::GuiAgentTranscript(Transcript {
                    epoch: 3,
                    truncated: false,
                    update: TranscriptUpdate::FullReplace,
                    messages: vec![
                        TranscriptMessage {
                            id: 200,
                            body: MessageBody::User {
                                text: b"Read the three modules separately.".to_vec(),
                            },
                        },
                        tool_call(
                            201,
                            "read_file",
                            "Read lib/alpha.ex",
                            ToolStatus::Complete,
                            30,
                            "alpha",
                            vec![],
                        ),
                        tool_call(
                            202,
                            "read_file",
                            "Read lib/beta.ex",
                            ToolStatus::Complete,
                            40,
                            "beta",
                            vec![],
                        ),
                        tool_call(
                            203,
                            "read_file",
                            "Read lib/gamma.ex",
                            ToolStatus::Complete,
                            50,
                            "gamma",
                            vec![],
                        ),
                    ],
                }),
            ],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        let rail_btn: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
            b.css_classes()
                .iter()
                .any(|c| c == "minga-agent-rail-toggle-btn")
        })
        .expect("activity rail toggle button exists for ungrouped reads");
        rail_btn.emit_clicked();
        settle(&window);

        let mut row_btns = Vec::new();
        collect_descendants::<gtk::Button>(&widget, &mut row_btns);
        let tool_row_btns: Vec<gtk::Button> = row_btns
            .into_iter()
            .filter(|b| {
                b.css_classes()
                    .iter()
                    .any(|c| c == "minga-agent-tool-row-btn")
            })
            .collect();
        assert_eq!(
            tool_row_btns.len(),
            3,
            "consecutive ungrouped reads must render as 3 separate tool rows"
        );
        let row_targets: Vec<String> = tool_row_btns
            .iter()
            .map(|b| {
                find_descendant::<gtk::Label>(b.upcast_ref(), |l| {
                    l.has_css_class("minga-agent-tool-target")
                })
                .expect("tool row has target label")
                .text()
                .to_string()
            })
            .collect();
        assert_eq!(
            row_targets,
            vec!["lib/alpha.ex", "lib/beta.ex", "lib/gamma.ex"]
        );

        // 5b. A BEAM-grouped `minga_tool_group` row renders its BEAM sentence, emits
        // `agent_tool_toggle` on click, and expands/collapses strictly from the BEAM's flag.
        let make_group_msg = |collapsed: bool| TranscriptMessage {
            id: 301,
            body: MessageBody::ToolCall(ToolCall {
                header: ToolCallHeader {
                    status: ToolStatus::Complete,
                    error: false,
                    collapsed,
                    duration_ms: 200,
                    name: b"minga_tool_group".to_vec(),
                    summary: Vec::new(),
                    state: 6,
                    step: b"Read 2 files and searched for 1 pattern".to_vec(),
                },
                result: b"Read lib/one.ex\nRead lib/two.ex\nSearched for retry".to_vec(),
                footer: ToolCallFooter {
                    auto_approved: AutoApproval::No,
                    preview_kind: PreviewKind::Args,
                    preview_lines: Vec::new(),
                },
            }),
        };

        publish_frame(
            &mut model,
            &mut chrome,
            7,
            &frappe.roles,
            vec![Command::GuiAgentTranscript(Transcript {
                epoch: 4,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: vec![
                    TranscriptMessage {
                        id: 300,
                        body: MessageBody::User {
                            text: b"Inspect the retry files.".to_vec(),
                        },
                    },
                    make_group_msg(true),
                ],
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        let mut group_labels = Vec::new();
        collect_descendants::<gtk::Label>(&widget, &mut group_labels);
        assert!(
            group_labels.iter().any(|l| l.text() == "Read 2 files"),
            "rail summary must classify minga_tool_group as reads"
        );

        // Unfold the rail so the `minga_tool_group` row is visible.
        let group_rail_btn: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
            b.css_classes()
                .iter()
                .any(|c| c == "minga-agent-rail-toggle-btn")
        })
        .expect("rail toggle button exists for minga_tool_group");
        group_rail_btn.emit_clicked();
        settle(&window);

        let mut labels_after_rail = Vec::new();
        collect_descendants::<gtk::Label>(&widget, &mut labels_after_rail);
        assert!(
            labels_after_rail
                .iter()
                .any(|l| l.text() == "2 files and searched for 1 pattern"),
            "minga_tool_group row must show the BEAM's sentence"
        );
        assert!(
            labels_after_rail.iter().any(|l| l.text() == "0.2 s"),
            "minga_tool_group row must show total duration"
        );
        assert!(
            !labels_after_rail
                .iter()
                .any(|l| l.has_css_class("minga-agent-tool-result")),
            "collapsed minga_tool_group must not show detail before BEAM expands it"
        );

        // Clicking the minga_tool_group row sends `agent_tool_toggle` and does NOT expand locally.
        sent.borrow_mut().clear();
        let group_row_btn: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
            b.css_classes()
                .iter()
                .any(|c| c == "minga-agent-tool-row-btn")
        })
        .expect("minga_tool_group row button exists");
        group_row_btn.emit_clicked();
        settle(&window);
        assert_eq!(
            sent.borrow().as_slice(),
            &[Outbound::GuiAction(GuiAction::AgentToolToggle {
                message_id: 301,
            })]
        );
        let mut labels_before_beam_reply = Vec::new();
        collect_descendants::<gtk::Label>(&widget, &mut labels_before_beam_reply);
        assert!(
            !labels_before_beam_reply
                .iter()
                .any(|l| l.has_css_class("minga-agent-tool-result")),
            "clicking minga_tool_group must wait for BEAM collapsed=false frame"
        );

        // BEAM sends back `collapsed: false`: detail box appears with each call's sentence.
        publish_frame(
            &mut model,
            &mut chrome,
            8,
            &frappe.roles,
            vec![Command::GuiAgentTranscript(Transcript {
                epoch: 4,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: vec![
                    TranscriptMessage {
                        id: 300,
                        body: MessageBody::User {
                            text: b"Inspect the retry files.".to_vec(),
                        },
                    },
                    make_group_msg(false),
                ],
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);
        let mut labels_expanded = Vec::new();
        collect_descendants::<gtk::Label>(&widget, &mut labels_expanded);
        assert!(
            labels_expanded.iter().any(|l| {
                l.has_css_class("minga-agent-tool-result")
                    && l.text() == "Read lib/one.ex\nRead lib/two.ex\nSearched for retry"
            }),
            "expanded minga_tool_group must display BEAM result lines"
        );

        // Click again to collapse -> emits agent_tool_toggle, collapses only when BEAM sends collapsed=true.
        sent.borrow_mut().clear();
        let group_row_btn_expanded: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
            b.css_classes()
                .iter()
                .any(|c| c == "minga-agent-tool-row-btn")
        })
        .expect("expanded minga_tool_group row button exists");
        group_row_btn_expanded.emit_clicked();
        settle(&window);
        assert_eq!(
            sent.borrow().as_slice(),
            &[Outbound::GuiAction(GuiAction::AgentToolToggle {
                message_id: 301,
            })]
        );

        publish_frame(
            &mut model,
            &mut chrome,
            9,
            &frappe.roles,
            vec![Command::GuiAgentTranscript(Transcript {
                epoch: 4,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: vec![
                    TranscriptMessage {
                        id: 300,
                        body: MessageBody::User {
                            text: b"Inspect the retry files.".to_vec(),
                        },
                    },
                    make_group_msg(true),
                ],
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);
        let mut labels_recollapsed = Vec::new();
        collect_descendants::<gtk::Label>(&widget, &mut labels_recollapsed);
        assert!(
            !labels_recollapsed
                .iter()
                .any(|l| l.has_css_class("minga-agent-tool-result")),
            "re-collapsed minga_tool_group must hide detail when BEAM sends collapsed=true"
        );
        sent.borrow_mut().clear();
    }

    // ── 5c. Active rail reopens on new unacknowledged failure after manual fold and preserves scroll ──
    {
        let make_rail_msgs = |extra: Vec<TranscriptMessage>| {
            let mut msgs = vec![TranscriptMessage {
                id: 400,
                body: MessageBody::User {
                    text: b"Run many steps.".to_vec(),
                },
            }];
            for i in 1..=14u32 {
                msgs.push(tool_call(
                    400 + i,
                    "read_file",
                    &format!("Read lib/step_{i}.ex"),
                    ToolStatus::Complete,
                    20,
                    "ok",
                    vec![],
                ));
            }
            msgs.extend(extra);
            msgs
        };

        publish_frame(
            &mut model,
            &mut chrome,
            10,
            &frappe.roles,
            vec![
                Command::GuiAgentChat(GuiAgentChat {
                    sections: vec![AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 1,
                    })],
                }),
                Command::GuiAgentTranscript(Transcript {
                    epoch: 5,
                    truncated: false,
                    update: TranscriptUpdate::FullReplace,
                    messages: make_rail_msgs(vec![]),
                }),
            ],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        // Open via keyboard focus, then verify focus stays on the replacement disclosure for consecutive activations.
        let open_btn: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
            b.css_classes()
                .iter()
                .any(|c| c == "minga-agent-rail-toggle-btn")
        })
        .expect("working rail toggle exists");
        assert!(open_btn.is_focusable());
        assert!(open_btn.grab_focus());
        settle(&window);
        assert!(open_btn.is_focus());
        open_btn.emit_clicked();
        settle(&window);

        let focused_after_open = GtkWindowExt::focus(&window)
            .and_then(|w| w.downcast::<gtk::Button>().ok())
            .expect("disclosure button must stay focused after opening rail");
        assert!(
            focused_after_open.has_css_class("minga-agent-rail-toggle-btn"),
            "focus must stay on the rail disclosure button after opening"
        );
        assert!(
            find_descendant(widget.upcast_ref(), |l: &gtk::Label| {
                l.text() == "lib/step_1.ex"
            })
            .is_some(),
            "activating focused disclosure button must open rail"
        );

        // Activate the currently focused disclosure button again without tabbing back -> closes and keeps focus.
        focused_after_open.emit_clicked();
        settle(&window);
        let focused_after_close = GtkWindowExt::focus(&window)
            .and_then(|w| w.downcast::<gtk::Button>().ok())
            .expect("disclosure button must stay focused after closing rail");
        assert!(
            focused_after_close.has_css_class("minga-agent-rail-toggle-btn"),
            "focus must stay on the rail disclosure button after closing"
        );
        assert!(
            find_descendant(widget.upcast_ref(), |l: &gtk::Label| {
                l.text() == "lib/step_1.ex"
            })
            .is_none(),
            "second consecutive activation on focused disclosure button must close rail"
        );

        // Reopen with the same focused disclosure button and verify scroll preservation across ordinary step updates.
        focused_after_close.emit_clicked();
        settle(&window);
        assert!(
            GtkWindowExt::focus(&window)
                .and_then(|w| w.downcast::<gtk::Button>().ok())
                .is_some_and(|b| b.has_css_class("minga-agent-rail-toggle-btn")),
            "focus must remain on disclosure button after reopening rail"
        );

        // Scroll up away from the tail inside the expanded rail scroller and verify ordinary updates keep it.
        let rail_root: gtk::Box = find_descendant(&widget, |b: &gtk::Box| {
            b.css_classes().iter().any(|c| c == "minga-agent-rail")
        })
        .expect("expanded rail root exists");
        let rail_scroller: gtk::ScrolledWindow =
            find_descendant(rail_root.upcast_ref(), |s: &gtk::ScrolledWindow| {
                s.max_content_height() == 240
            })
            .expect("expanded rail scroller exists");
        rail_scroller.vadjustment().set_value(0.0);
        settle(&window);

        publish_frame(
            &mut model,
            &mut chrome,
            11,
            &frappe.roles,
            vec![Command::GuiAgentTranscript(Transcript {
                epoch: 5,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: make_rail_msgs(vec![tool_call(
                    421,
                    "read_file",
                    "Reading lib/step_21.ex",
                    ToolStatus::Running,
                    0,
                    "",
                    vec![],
                )]),
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);
        let rail_root_after: gtk::Box = find_descendant(&widget, |b: &gtk::Box| {
            b.css_classes().iter().any(|c| c == "minga-agent-rail")
        })
        .expect("expanded rail root after ordinary step exists");
        let rail_scroller_after: gtk::ScrolledWindow =
            find_descendant(rail_root_after.upcast_ref(), |s: &gtk::ScrolledWindow| {
                s.max_content_height() == 240
            })
            .expect("expanded rail scroller after ordinary step exists");
        assert!(
            rail_scroller_after.vadjustment().value() < 1.0,
            "ordinary step update must preserve reader scroll offset near top, got {}",
            rail_scroller_after.vadjustment().value()
        );

        // Manually refold the healthy rail.
        let refold_btn: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
            b.css_classes()
                .iter()
                .any(|c| c == "minga-agent-rail-toggle-btn")
        })
        .expect("refold toggle exists");
        refold_btn.emit_clicked();
        settle(&window);
        assert!(
            find_descendant(widget.upcast_ref(), |l: &gtk::Label| {
                l.text() == "lib/step_1.ex"
            })
            .is_none(),
            "refolded healthy rail hides steps"
        );

        // A new unacknowledged failure arrives -> overrides manual fold and reopens immediately.
        publish_frame(
            &mut model,
            &mut chrome,
            12,
            &frappe.roles,
            vec![Command::GuiAgentTranscript(Transcript {
                epoch: 5,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: make_rail_msgs(vec![
                    tool_call(
                        421,
                        "read_file",
                        "Read lib/step_21.ex",
                        ToolStatus::Complete,
                        20,
                        "ok",
                        vec![],
                    ),
                    tool_call(
                        422,
                        "shell",
                        "Ran mix test",
                        ToolStatus::Error,
                        300,
                        "boom",
                        vec![],
                    ),
                ]),
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);
        assert!(
            find_descendant(widget.upcast_ref(), |l: &gtk::Label| {
                l.text() == "mix test"
            })
            .is_some(),
            "new unacknowledged failure must reopen a manually folded rail"
        );

        // Refolding acknowledges failure 412 so the rail stays closed until another attention entry arrives.
        let ack_fold_btn: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
            b.css_classes()
                .iter()
                .any(|c| c == "minga-agent-rail-toggle-btn")
        })
        .expect("ack fold toggle exists");
        ack_fold_btn.emit_clicked();
        settle(&window);
        assert!(
            find_descendant(widget.upcast_ref(), |l: &gtk::Label| {
                l.text() == "mix test"
            })
            .is_none(),
            "acknowledging failure 412 keeps rail folded"
        );
    }

    // ── 6. Live turn reuse & in-place hover metadata updates ──────────────────────────────
    {
        let t1: u64 = 1_766_260_800_000;
        let t2: u64 = t1 + 30_000;
        let detail_entry = |id: u32, occurred_at_unix_ms: u64| AgentTranscriptEntryDetails {
            id,
            occurred_at_unix_ms,
            ..AgentTranscriptEntryDetails::default()
        };
        publish_frame(
            &mut model,
            &mut chrome,
            13,
            &frappe.roles,
            vec![
                Command::GuiAgentTranscriptDetails(GuiAgentTranscriptDetails {
                    epoch: 6,
                    entries: vec![
                        detail_entry(501, t1),
                        detail_entry(502, t1 + 1_000),
                        detail_entry(503, t1 + 2_000),
                    ],
                }),
                Command::GuiAgentTranscript(Transcript {
                    epoch: 6,
                    truncated: false,
                    update: TranscriptUpdate::FullReplace,
                    messages: vec![
                        TranscriptMessage {
                            id: 501,
                            body: MessageBody::User {
                                text: b"Check live metadata updates".to_vec(),
                            },
                        },
                        TranscriptMessage {
                            id: 502,
                            body: MessageBody::Assistant {
                                text: b"First step".to_vec(),
                            },
                        },
                        TranscriptMessage {
                            id: 503,
                            body: MessageBody::Assistant {
                                text: b"Second step".to_vec(),
                            },
                        },
                    ],
                }),
            ],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        let you_turn: gtk::Box = find_descendant(&widget, |b: &gtk::Box| {
            b.css_classes().iter().any(|c| c == "minga-agent-turn-you")
        })
        .expect("you turn container exists");
        assert_eq!(
            you_turn.accessible_role(),
            gtk::AccessibleRole::Group,
            "you turn container must expose Group role"
        );
        let you_overlay = you_turn
            .parent()
            .expect("you turn is wrapped in hover overlay");
        let you_pill: gtk::Label = find_descendant(&you_overlay, |l: &gtk::Label| {
            l.css_classes()
                .iter()
                .any(|c| c == "minga-agent-hover-meta")
        })
        .expect("you hover metadata pill exists");
        assert_eq!(
            you_pill.accessible_role(),
            gtk::AccessibleRole::Presentation,
            "you hover metadata pill must use Presentation role"
        );
        assert!(!you_pill.is_visible());

        let minga_turn_before: gtk::Box = find_descendant(&widget, |b: &gtk::Box| {
            b.css_classes()
                .iter()
                .any(|c| c == "minga-agent-turn-minga")
        })
        .expect("minga turn container exists");
        assert_eq!(
            minga_turn_before.accessible_role(),
            gtk::AccessibleRole::Group,
            "minga turn container must expose Group role"
        );
        let first_item_before = minga_turn_before
            .first_child()
            .expect("first item widget exists inside minga turn");
        let minga_overlay = minga_turn_before
            .parent()
            .expect("minga turn is wrapped in hover overlay");
        let pill_before: gtk::Label = find_descendant(&minga_overlay, |l: &gtk::Label| {
            l.css_classes()
                .iter()
                .any(|c| c == "minga-agent-hover-meta")
        })
        .expect("minga hover metadata pill exists");
        assert_eq!(
            pill_before.accessible_role(),
            gtk::AccessibleRole::Presentation,
            "minga hover metadata pill must use Presentation role"
        );
        assert!(
            !pill_before.is_visible(),
            "hover metadata pill must stay hidden when unhovered"
        );
        let initial_meta =
            minga_gtk::surface::agent::transcript::format_hover_metadata(t1 + 2_000, None)
                .expect("initial metadata text");
        assert_eq!(pill_before.label().as_str(), initial_meta.as_str());

        let usage = Usage {
            input: 571_654,
            output: 2_458,
            cache_read: 0,
            cache_write: 0,
            cost_micros: 45_000,
        };
        publish_frame(
            &mut model,
            &mut chrome,
            14,
            &frappe.roles,
            vec![
                Command::GuiAgentTranscriptDetails(GuiAgentTranscriptDetails {
                    epoch: 6,
                    entries: vec![detail_entry(504, t2)],
                }),
                Command::GuiAgentTranscript(Transcript {
                    epoch: 6,
                    truncated: false,
                    update: TranscriptUpdate::Append {
                        trim_front: 0,
                        base_count: 3,
                    },
                    messages: vec![
                        TranscriptMessage {
                            id: 504,
                            body: MessageBody::Assistant {
                                text: b"Final step".to_vec(),
                            },
                        },
                        TranscriptMessage {
                            id: 505,
                            body: MessageBody::Usage(usage),
                        },
                    ],
                }),
            ],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        let minga_turn_after: gtk::Box = find_descendant(&widget, |b: &gtk::Box| {
            b.css_classes()
                .iter()
                .any(|c| c == "minga-agent-turn-minga")
        })
        .expect("minga turn container still exists");
        assert_eq!(
            minga_turn_before, minga_turn_after,
            "later-stamped step and usage must reuse the live minga turn container"
        );
        let first_item_after = minga_turn_after
            .first_child()
            .expect("first item widget still exists inside minga turn");
        assert_eq!(
            first_item_before, first_item_after,
            "later-stamped step and usage must preserve existing item widgets inside the live turn"
        );
        let expected_meta =
            minga_gtk::surface::agent::transcript::format_hover_metadata(t2, Some(usage))
                .expect("updated metadata text");
        assert_eq!(pill_before.label().as_str(), expected_meta.as_str());
        assert!(expected_meta.contains("\u{2191} 571,654 \u{2193} 2,458 \u{00b7} $0.045"));
        assert!(
            !pill_before.is_visible(),
            "updated hover metadata pill stays hidden when unhovered"
        );
    }

    // ── 6b. Transcript focus updates in place without rebuilding live turn widgets ────────
    {
        let you_turn_before: gtk::Box = find_descendant(&widget, |b: &gtk::Box| {
            b.css_classes().iter().any(|c| c == "minga-agent-turn-you")
        })
        .expect("you turn exists before focus");
        let minga_turn_before: gtk::Box = find_descendant(&widget, |b: &gtk::Box| {
            b.css_classes()
                .iter()
                .any(|c| c == "minga-agent-turn-minga")
        })
        .expect("minga turn exists before focus");
        let first_item_before = minga_turn_before
            .first_child()
            .expect("first item exists before focus");

        // Focus user prompt 501.
        publish_frame(
            &mut model,
            &mut chrome,
            15,
            &frappe.roles,
            vec![Command::GuiAgentChat(GuiAgentChat {
                sections: vec![
                    AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 0,
                    }),
                    AgentChatSection::TranscriptFocus(GuiAgentChatTranscriptFocus {
                        focused_entry_id: 501,
                        focused_block_index: u32::MAX,
                        rail_toggle_entry_id: 0,
                        rail_toggle_gen: 0,
                        scroll_cmd: 0,
                        scroll_gen: 0,
                    }),
                ],
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        let you_turn_after: gtk::Box = find_descendant(&widget, |b: &gtk::Box| {
            b.css_classes().iter().any(|c| c == "minga-agent-turn-you")
        })
        .expect("you turn still exists");
        assert_eq!(
            you_turn_before, you_turn_after,
            "focusing user prompt must reuse the live turn widget"
        );
        assert!(you_turn_after.has_css_class("minga-agent-item-focused"));
        let you_focus_meta: gtk::Box =
            find_descendant(you_turn_after.upcast_ref(), |b: &gtk::Box| {
                b.css_classes()
                    .iter()
                    .any(|c| c == "minga-agent-focus-meta")
            })
            .expect("you focus metadata strip exists");
        assert!(you_focus_meta.is_visible());
        assert_eq!(you_focus_meta.accessible_role(), gtk::AccessibleRole::Group);
        let you_copy_btn: gtk::Button =
            find_descendant(you_focus_meta.upcast_ref(), |b: &gtk::Button| {
                b.label().as_deref() == Some("Y copy")
            })
            .expect("you focus strip has clickable Y copy button");
        assert!(!you_copy_btn.gets_focus_on_click());
        let you_compose_btn: gtk::Button =
            find_descendant(you_focus_meta.upcast_ref(), |b: &gtk::Button| {
                b.label().as_deref() == Some("i compose")
            })
            .expect("you focus strip has clickable i compose button");
        assert!(!you_compose_btn.gets_focus_on_click());

        // Move focus to Minga reply 502.
        publish_frame(
            &mut model,
            &mut chrome,
            16,
            &frappe.roles,
            vec![Command::GuiAgentChat(GuiAgentChat {
                sections: vec![
                    AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 0,
                    }),
                    AgentChatSection::TranscriptFocus(GuiAgentChatTranscriptFocus {
                        focused_entry_id: 502,
                        focused_block_index: u32::MAX,
                        rail_toggle_entry_id: 0,
                        rail_toggle_gen: 0,
                        scroll_cmd: 0,
                        scroll_gen: 0,
                    }),
                ],
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        assert!(!you_turn_after.has_css_class("minga-agent-item-focused"));
        assert!(!you_focus_meta.is_visible());
        let minga_turn_after: gtk::Box = find_descendant(&widget, |b: &gtk::Box| {
            b.css_classes()
                .iter()
                .any(|c| c == "minga-agent-turn-minga")
        })
        .expect("minga turn still exists");
        assert_eq!(
            minga_turn_before, minga_turn_after,
            "focusing minga reply must reuse the live turn widget"
        );
        let first_item_after = minga_turn_after
            .first_child()
            .expect("first item still exists");
        assert_eq!(first_item_before, first_item_after);
        assert!(first_item_after.has_css_class("minga-agent-reply-focused"));
        let minga_focus_meta: gtk::Box =
            find_descendant(minga_turn_after.upcast_ref(), |b: &gtk::Box| {
                b.css_classes()
                    .iter()
                    .any(|c| c == "minga-agent-focus-meta")
            })
            .expect("minga focus metadata strip exists");
        assert!(minga_focus_meta.is_visible());
        let minga_meta_text: gtk::Label =
            find_descendant(minga_focus_meta.upcast_ref(), |l: &gtk::Label| {
                l.has_css_class("minga-agent-focus-meta-text")
            })
            .expect("minga focus metadata text label exists");
        assert!(
            minga_meta_text
                .label()
                .as_str()
                .contains("\u{2191} 571,654 \u{2193} 2,458 \u{00b7} $0.045")
        );
        assert!(
            find_descendant(minga_focus_meta.upcast_ref(), |b: &gtk::Button| {
                b.label().as_deref() == Some("Y copy")
            })
            .is_some()
        );

        // Clear focus (back to composer).
        publish_frame(
            &mut model,
            &mut chrome,
            17,
            &frappe.roles,
            vec![Command::GuiAgentChat(GuiAgentChat {
                sections: vec![AgentChatSection::Header(GuiAgentChatHeader {
                    visible: 1,
                    status: 0,
                })],
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        assert!(!first_item_after.has_css_class("minga-agent-reply-focused"));
        assert!(!minga_focus_meta.is_visible());
    }

    // ── 7. Expanded fetch_url preview URL stays scrollable and selectable at narrow width ──
    {
        let raw_url =
            "https://raw.githubusercontent.com/doomemacs/doomemacs/master/docs/keybindings.org";
        let url_line = format!("URL: {raw_url}");
        publish_frame(
            &mut model,
            &mut chrome,
            18,
            &frappe.roles,
            vec![Command::GuiAgentTranscript(Transcript {
                epoch: 5,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: vec![tool_call(
                    400,
                    "fetch_url",
                    "Couldn’t fetch raw.githubusercontent.com/doomemacs/doomemacs/master/docs/keybindings.org · 404 Not Found",
                    ToolStatus::Error,
                    120,
                    "fetch failed with HTTP 404: not found",
                    vec![&url_line, "Output limit: 1,000 bytes"],
                )],
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        window.set_default_size(360, 480);
        settle(&window);

        let mut labels = Vec::new();
        collect_descendants::<gtk::Label>(&widget, &mut labels);
        let url_lbl = labels
            .into_iter()
            .find(|l| l.text() == url_line.as_str())
            .expect("expanded fetch_url preview displays the full URL line");
        assert!(
            url_lbl.is_selectable(),
            "expanded URL line must be selectable"
        );
        assert_eq!(
            url_lbl.ellipsize(),
            gtk::pango::EllipsizeMode::None,
            "expanded URL line must not ellipsize"
        );

        let mut cursor = url_lbl.parent();
        let mut found_hscroll = false;
        while let Some(ancestor) = cursor {
            if let Some(scroller) = ancestor.downcast_ref::<gtk::ScrolledWindow>()
                && scroller.policy() == (gtk::PolicyType::Automatic, gtk::PolicyType::Never)
            {
                found_hscroll = true;
                break;
            }
            cursor = ancestor.parent();
        }
        assert!(
            found_hscroll,
            "expanded URL preview must sit inside a horizontally scrollable container"
        );
    }

    // ── 7b. Scratch folder notice Move to Project button is F6-focusable and activatable ──
    {
        publish_frame(
            &mut model,
            &mut chrome,
            19,
            &frappe.roles,
            vec![
                Command::GuiAgentChat(GuiAgentChat {
                    sections: vec![AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 0,
                    })],
                }),
                Command::GuiAgentTranscript(Transcript {
                    epoch: 6,
                    truncated: false,
                    update: TranscriptUpdate::FullReplace,
                    messages: vec![TranscriptMessage {
                        id: 900,
                        body: MessageBody::System {
                            level: minga_wire::hand::agent_conversation::SystemLevel::Info,
                            text: minga_gtk::surface::agent::transcript::SCRATCH_FOLDER_NOTICE
                                .as_bytes()
                                .to_vec(),
                        },
                    }],
                }),
            ],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        let btn = chat_impl
            .scratch_move_button()
            .expect("scratch notice exposes a live, visible, sensitive Move to Project button");
        let scratch_controls = [btn.clone().upcast::<gtk::Widget>()];
        let restored = std::cell::Cell::new(false);
        assert_eq!(
            minga_gtk::surface::panels::route_panel_key_press_with_extras(
                [None, None, None],
                &scratch_controls,
                || restored.set(true),
                gdk::Key::F6,
                gdk::ModifierType::empty(),
                true,
            ),
            Some(glib::Propagation::Stop),
            "F6 must cycle focus to the scratch Move to Project button"
        );
        settle(&window);
        assert!(
            btn.has_focus(),
            "scratch Move to Project button must hold GTK focus after F6"
        );
        assert_eq!(
            minga_gtk::surface::panels::route_panel_key_press_with_extras(
                [None, None, None],
                &scratch_controls,
                || restored.set(true),
                gdk::Key::Return,
                gdk::ModifierType::empty(),
                true,
            ),
            Some(glib::Propagation::Proceed),
            "Return must reach the focused scratch Move to Project button instead of the editor"
        );
        assert_eq!(
            minga_gtk::surface::panels::route_panel_key_press_with_extras(
                [None, None, None],
                &scratch_controls,
                || restored.set(true),
                gdk::Key::space,
                gdk::ModifierType::empty(),
                true,
            ),
            Some(glib::Propagation::Proceed),
            "Space must reach the focused scratch Move to Project button instead of the editor"
        );
        sent.borrow_mut().clear();
        btn.emit_clicked();
        settle(&window);
        assert_eq!(
            sent.borrow().as_slice(),
            &[Outbound::GuiAction(GuiAction::ExecuteCommand {
                name: b"agent_move_to_project".to_vec(),
            })]
        );
        assert!(
            !btn.has_focus(),
            "activating Move to Project from keyboard must release focus off the button"
        );
        assert!(
            chat_impl.composer().editor_view().has_focus(),
            "activating Move to Project in a whole-window chat must return focus to the composer"
        );
        let composer_restored = std::cell::Cell::new(false);
        assert_eq!(
            minga_gtk::surface::panels::route_panel_key_press_with_extras(
                [None, None, None],
                &scratch_controls,
                || {
                    composer_restored.set(true);
                    chat_impl.composer().editor_view().grab_focus();
                },
                gdk::Key::F6,
                gdk::ModifierType::empty(),
                true,
            ),
            Some(glib::Propagation::Stop),
            "F6 must re-focus the scratch Move to Project button"
        );
        settle(&window);
        assert!(btn.has_focus());
        assert_eq!(
            minga_gtk::surface::panels::route_panel_key_press_with_extras(
                [None, None, None],
                &scratch_controls,
                || {
                    composer_restored.set(true);
                    chat_impl.composer().editor_view().grab_focus();
                },
                gdk::Key::Escape,
                gdk::ModifierType::empty(),
                true,
            ),
            Some(glib::Propagation::Stop),
            "Escape from focused scratch button must restore chat composer focus"
        );
        settle(&window);
        assert!(
            composer_restored.get(),
            "Escape must call restore focus callback"
        );
        assert!(
            !btn.has_focus(),
            "Escape in a whole-window chat must move focus off the scratch button"
        );
        assert!(
            chat_impl.composer().editor_view().has_focus(),
            "Escape in a whole-window chat must focus the chat composer"
        );
    }

    // The read-only conversation hosts the sidebar's switch action at the bottom of Chat.
    publish_frame(
        &mut model,
        &mut chrome,
        20,
        &frappe.roles,
        vec![
            Command::GuiAgentChat(GuiAgentChat {
                sections: vec![
                    AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 0,
                    }),
                    AgentChatSection::WorkingFolder(GuiAgentChatWorkingFolder {
                        kind: AgentWorkingFolderKind::Project,
                        label: "Project · dfiles".as_bytes().to_vec(),
                        path: b"/projects/dfiles".to_vec(),
                        ..Default::default()
                    }),
                ],
            }),
            Command::GuiStructuredList(GuiStructuredList {
                surface_id: StructuredListSurface::ExtensionSidebar,
                instance_id: 123,
                placement: StructuredListPlacement::Sidebar,
                offer: 42,
                focused: 1,
                banner: StructuredListBanner {
                    id: 1,
                    message: b"Read-only peek belongs to dfiles".to_vec(),
                    action_label: b"Switch to dfiles".to_vec(),
                    action_id: b"switch_project".to_vec(),
                    ..Default::default()
                },
                ..Default::default()
            }),
        ],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);
    let switch = chat_impl
        .peek_footer_button()
        .expect("read-only peek switch action");
    let pane = agent_surface.widget();
    let bounds = switch
        .compute_bounds(&pane)
        .expect("action inside the chat pane");
    assert!(bounds.y() >= (pane.height() - 70) as f32);
    assert!(!chat_impl.composer().editor_view().is_mapped());
    assert!(
        chat_impl.working_folder_button().is_none(),
        "F6 must skip the working-folder badge while the read-only footer replaces the composer"
    );
    sent.borrow_mut().clear();
    switch.emit_clicked();
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::SurfaceAction {
            surface_id: StructuredListSurface::ExtensionSidebar.to_wire(),
            offer: 42,
            action_id: b"switch_project".to_vec(),
            row_id: 0,
        })]
    );

    // ── 8. Hide surface cleanly ───────────────────────────────────────────────────────────
    publish_frame(
        &mut model,
        &mut chrome,
        21,
        &frappe.roles,
        vec![Command::GuiAgentChat(GuiAgentChat {
            sections: vec![AgentChatSection::Header(GuiAgentChatHeader {
                visible: 0,
                status: 0,
            })],
        })],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    assert!(!chat_impl.is_open());
    assert!(chat_impl.peek_footer_button().is_none());

    // ── 9. Local crash vs provider retry remedy labels (#4229) ────────────────────────────
    for (seq, headline, reason, expected_label) in [
        (
            22,
            b"Agent session stopped".as_slice(),
            b"The Agent session stopped unexpectedly.".as_slice(),
            "Start new session",
        ),
        (
            23,
            b"Agent could not start".as_slice(),
            b"The Agent provider could not start.".as_slice(),
            "Retry",
        ),
    ] {
        sent.borrow_mut().clear();
        publish_frame(
            &mut model,
            &mut chrome,
            seq,
            &frappe.roles,
            vec![Command::GuiAgentChat(GuiAgentChat {
                sections: vec![
                    AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 6,
                    }),
                    AgentChatSection::Lifecycle(ChatLifecycle {
                        kind: LifecycleKind::Failed,
                        reason: reason.to_vec(),
                        remedy: LifecycleRemedy::Retry,
                        action_label: expected_label.as_bytes().to_vec(),
                        key_hint: b"r".to_vec(),
                        headline: headline.to_vec(),
                        note: b"Your draft is saved. SPC a n starts a new session.".to_vec(),
                    }),
                ],
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        assert!(chat_impl.lifecycle_banner().is_shown());

        let remedy_lbl: gtk::Label = find_descendant(&widget, |l: &gtk::Label| {
            l.css_classes()
                .iter()
                .any(|c| c == "minga-agent-remedy-label")
        })
        .expect("remedy label exists");
        assert_eq!(remedy_lbl.text(), expected_label);

        let remedy_btn: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
            b.css_classes()
                .iter()
                .any(|c| c == "minga-agent-remedy-btn")
        })
        .expect("remedy button exists");
        remedy_btn.emit_clicked();
        assert_eq!(
            sent.borrow().as_slice(),
            &[Outbound::GuiAction(GuiAction::AgentStartRemedy {
                remedy: StartRemedy::Retry,
            })]
        );
    }

    // ── 10. Streaming stability: trim_front, in-place streaming selection, and user-expanded rails (#3451) ──
    {
        use minga_wire::hand::agent_conversation::{
            MarkdownBlock, MarkdownContent, StyledLine, StyledRun,
        };

        let make_md_para = |block_id: u32, text: &str| MarkdownBlock {
            block_id,
            flags: 0x01,
            content: MarkdownContent::Paragraph {
                lines: vec![StyledLine {
                    runs: vec![StyledRun {
                        text: text.as_bytes().to_vec(),
                        fg: 0,
                        bg: 0,
                        flags: 0,
                        url: None,
                    }],
                }],
            },
        };

        // 10a. User-expanded working rail stays expanded when its turn completes cleanly.
        publish_frame(
            &mut model,
            &mut chrome,
            24,
            &frappe.roles,
            vec![
                Command::GuiAgentChat(GuiAgentChat {
                    sections: vec![AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 1,
                    })],
                }),
                Command::GuiAgentTranscript(Transcript {
                    epoch: 7,
                    truncated: false,
                    update: TranscriptUpdate::FullReplace,
                    messages: vec![
                        TranscriptMessage {
                            id: 601,
                            body: MessageBody::User {
                                text: b"Check streaming stability".to_vec(),
                            },
                        },
                        tool_call(
                            602,
                            "read_file",
                            "Reading lib/stable.ex",
                            ToolStatus::Running,
                            0,
                            "",
                            vec![],
                        ),
                    ],
                }),
            ],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        let working_toggle: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
            b.css_classes()
                .iter()
                .any(|c| c == "minga-agent-rail-toggle-btn")
        })
        .expect("working rail toggle exists");
        working_toggle.emit_clicked();
        settle(&window);
        assert!(
            find_descendant(widget.upcast_ref(), |l: &gtk::Label| {
                l.text() == "lib/stable.ex"
            })
            .is_some(),
            "explicitly expanded rail shows step while working"
        );

        // Turn finishes cleanly with completed tool call + prose + markdown reply.
        publish_frame(
            &mut model,
            &mut chrome,
            25,
            &frappe.roles,
            vec![
                Command::GuiAgentChat(GuiAgentChat {
                    sections: vec![AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 1,
                    })],
                }),
                Command::GuiAgentTranscript(Transcript {
                    epoch: 7,
                    truncated: false,
                    update: TranscriptUpdate::Append {
                        trim_front: 0,
                        base_count: 1,
                    },
                    messages: vec![
                        tool_call(
                            602,
                            "read_file",
                            "Read lib/stable.ex",
                            ToolStatus::Complete,
                            40,
                            "ok",
                            vec![],
                        ),
                        TranscriptMessage {
                            id: 603,
                            body: MessageBody::Assistant {
                                text: b"Plain reply text for selection".to_vec(),
                            },
                        },
                        TranscriptMessage {
                            id: 604,
                            body: MessageBody::AssistantMarkdown {
                                blocks: vec![
                                    make_md_para(1, "First paragraph stays untouched."),
                                    make_md_para(2, "Second paragraph streams"),
                                ],
                            },
                        },
                    ],
                }),
            ],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        assert!(
            find_descendant(widget.upcast_ref(), |l: &gtk::Label| {
                l.text() == "lib/stable.ex"
            })
            .is_some(),
            "user-expanded rail must remain expanded after turn completes cleanly"
        );

        // 10b. Select text inside streaming paragraph 2 of AssistantMarkdown 604, stream an append onto 604, and verify both paragraphs' widgets and the active selection survive.
        let plain_lbl_before: gtk::Label = find_descendant(&widget, |l: &gtk::Label| {
            l.has_css_class("minga-agent-prose") && l.text() == "Plain reply text for selection"
        })
        .expect("plain assistant label exists");

        let md_p0_before: gtk::Label = find_descendant(&widget, |l: &gtk::Label| {
            l.has_css_class("minga-agent-prose-line")
                && l.text() == "First paragraph stays untouched."
        })
        .expect("markdown paragraph 0 label exists");

        let md_p1_before: gtk::Label = find_descendant(&widget, |l: &gtk::Label| {
            l.has_css_class("minga-agent-prose-line") && l.text() == "Second paragraph streams"
        })
        .expect("markdown paragraph 1 label exists");
        md_p1_before.select_region(0, 6);
        assert_eq!(md_p1_before.selection_bounds(), Some((0, 6)));

        publish_frame(
            &mut model,
            &mut chrome,
            26,
            &frappe.roles,
            vec![Command::GuiAgentTranscript(Transcript {
                epoch: 7,
                truncated: false,
                update: TranscriptUpdate::Append {
                    trim_front: 0,
                    base_count: 3,
                },
                messages: vec![TranscriptMessage {
                    id: 604,
                    body: MessageBody::AssistantMarkdown {
                        blocks: vec![
                            make_md_para(1, "First paragraph stays untouched."),
                            make_md_para(2, "Second paragraph streams more tokens cleanly."),
                        ],
                    },
                }],
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        let md_p0_after: gtk::Label = find_descendant(&widget, |l: &gtk::Label| {
            l.has_css_class("minga-agent-prose-line")
                && l.text() == "First paragraph stays untouched."
        })
        .expect("markdown paragraph 0 label after stream");
        assert_eq!(
            md_p0_before, md_p0_after,
            "unchanged markdown paragraph widget must be reused in place"
        );

        let md_p1_after: gtk::Label = find_descendant(&widget, |l: &gtk::Label| {
            l.has_css_class("minga-agent-prose-line")
                && l.text() == "Second paragraph streams more tokens cleanly."
        })
        .expect("markdown paragraph 1 label after stream");
        assert_eq!(
            md_p1_before, md_p1_after,
            "streaming markdown paragraph label must update in place without replacement"
        );
        assert_eq!(md_p1_after.selection_bounds(), Some((0, 6)));

        // Also verify in-place streaming update on plain Assistant 603 preserves selection, and resident-cap trim_front > 0 evicts only leading turn 601 without rebuilding surviving Minga turn (602, 603, 604) or wiping active selection on 603.
        plain_lbl_before.select_region(2, 10);
        assert_eq!(plain_lbl_before.selection_bounds(), Some((2, 10)));
        let minga_turn_before = plain_lbl_before
            .parent()
            .expect("plain label has turn container");
        publish_frame(
            &mut model,
            &mut chrome,
            27,
            &frappe.roles,
            vec![Command::GuiAgentTranscript(Transcript {
                epoch: 7,
                truncated: true,
                update: TranscriptUpdate::Append {
                    trim_front: 1,
                    base_count: 2,
                },
                messages: vec![
                    TranscriptMessage {
                        id: 604,
                        body: MessageBody::AssistantMarkdown {
                            blocks: vec![
                                make_md_para(1, "First paragraph stays untouched."),
                                make_md_para(
                                    2,
                                    "Second paragraph streams more tokens cleanly after trim.",
                                ),
                            ],
                        },
                    },
                    TranscriptMessage {
                        id: 605,
                        body: MessageBody::User {
                            text: b"Next prompt after trim".to_vec(),
                        },
                    },
                ],
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        assert!(
            find_descendant(widget.upcast_ref(), |l: &gtk::Label| {
                l.text() == "Check streaming stability"
            })
            .is_none(),
            "evicted leading turn 601 must be removed"
        );
        let minga_turn_after = plain_lbl_before
            .parent()
            .expect("surviving plain label still mounted in turn container");
        assert_eq!(
            minga_turn_before, minga_turn_after,
            "trim_front > 0 must keep surviving turn container intact"
        );
        assert_eq!(
            plain_lbl_before.selection_bounds(),
            Some((2, 10)),
            "trim_front > 0 must preserve active selection in surviving turn"
        );
        assert_eq!(
            md_p1_after.text(),
            "Second paragraph streams more tokens cleanly after trim."
        );
        assert!(
            find_descendant(widget.upcast_ref(), |l: &gtk::Label| {
                l.text() == "Next prompt after trim"
            })
            .is_some(),
            "new trailing turn 605 must render after trim_front"
        );

        // 10c. Scrolled-up reading position (!is_following) stays anchored across streaming deltas and trim_front > 0 prefix eviction (including earlier_btn toggling).
        window.set_default_size(900, 320);
        let long_msgs: Vec<TranscriptMessage> = (701u32..=710u32)
            .map(|id| {
                if id % 2 == 1 {
                    TranscriptMessage {
                        id,
                        body: MessageBody::User {
                            text: format!("Prompt turn #{id} with enough vertical height\nline 2\nline 3").into_bytes(),
                        },
                    }
                } else {
                    TranscriptMessage {
                        id,
                        body: MessageBody::Assistant {
                            text: format!("Reply turn #{id} line one\nline two\nline three\nline four\nline five").into_bytes(),
                        },
                    }
                }
            })
            .collect();

        publish_frame(
            &mut model,
            &mut chrome,
            28,
            &frappe.roles,
            vec![Command::GuiAgentTranscript(Transcript {
                epoch: 8,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: long_msgs,
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        let tv = chat_impl.transcript_view();
        let vadj = tv.scroll_adjustment();
        assert!(tv.is_following());
        assert!(
            vadj.upper() > vadj.page_size() + 200.0,
            "10c transcript must overflow 320px window: upper={} page={}",
            vadj.upper(),
            vadj.page_size()
        );

        let anchor_lbl: gtk::Label = find_descendant(&widget, |l: &gtk::Label| {
            l.has_css_class("minga-agent-prose") && l.text().starts_with("Reply turn #706 line one")
        })
        .expect("anchor reply #706 label exists");

        // Find the list_box ancestor holding all turn wrappers so compute_bounds tracks absolute Y in content coordinates.
        let mut list_box_opt = anchor_lbl.parent();
        while let Some(ref p) = list_box_opt {
            if p.parent().is_some_and(|gp| gp.is::<gtk::Viewport>()) {
                break;
            }
            list_box_opt = p.parent();
        }
        let list_box = list_box_opt.expect("turn list_box ancestor exists");

        // Ensure we start settled at the bottom before scrolling upward to the mid-transcript anchor.
        vadj.set_value((vadj.upper() - vadj.page_size()).max(0.0));
        settle(&window);
        assert!(tv.is_following());

        let anchor_y_initial = f64::from(
            anchor_lbl
                .compute_bounds(&list_box)
                .expect("anchor bounds")
                .y(),
        );
        let max_scroll = (vadj.upper() - vadj.page_size()).max(0.0);
        let scroll_target = (anchor_y_initial - 40.0).clamp(40.0, (max_scroll - 90.0).max(40.0));
        assert!(
            max_scroll - scroll_target > 60.0,
            "scroll_target must be well above bottom: max={max_scroll} target={scroll_target}"
        );
        vadj.set_value(scroll_target);
        settle(&window);
        assert!(
            !tv.is_following(),
            "scrolling up to mid-transcript must pause auto-follow"
        );

        let scroll_before = vadj.value();
        let screen_y_before = f64::from(
            anchor_lbl
                .compute_bounds(&list_box)
                .expect("anchor bounds before updates")
                .y(),
        ) - scroll_before;

        // Streaming delta on trailing turn 710 below the viewport keeps reading position and !is_following intact.
        publish_frame(
            &mut model,
            &mut chrome,
            29,
            &frappe.roles,
            vec![Command::GuiAgentTranscript(Transcript {
                epoch: 8,
                truncated: false,
                update: TranscriptUpdate::Append {
                    trim_front: 0,
                    base_count: 9,
                },
                messages: vec![TranscriptMessage {
                    id: 710,
                    body: MessageBody::Assistant {
                        text: b"Reply turn #710 line one\nline two\nline three\nline four\nline five\nstreamed line six\nstreamed line seven".to_vec(),
                    },
                }],
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        assert!(
            !tv.is_following(),
            "streaming delta below viewport must not re-engage auto-follow"
        );
        assert!(
            (vadj.value() - scroll_before).abs() < 1.0,
            "streaming below viewport must not move scroll offset: before={scroll_before} after={}",
            vadj.value()
        );
        let screen_y_after_stream = f64::from(
            anchor_lbl
                .compute_bounds(&list_box)
                .expect("anchor bounds after stream")
                .y(),
        ) - vadj.value();
        assert!(
            (screen_y_after_stream - screen_y_before).abs() <= 1.0,
            "anchor screen Y changed across streaming delta: before={screen_y_before} after={screen_y_after_stream}"
        );

        // Resident-cap trim_front > 0 evicts turns 701..=703 and turns earlier_btn on while appending 711; reading position on 706 must stay anchored and !is_following must hold.
        publish_frame(
            &mut model,
            &mut chrome,
            30,
            &frappe.roles,
            vec![Command::GuiAgentTranscript(Transcript {
                epoch: 8,
                truncated: true,
                update: TranscriptUpdate::Append {
                    trim_front: 3,
                    base_count: 6,
                },
                messages: vec![
                    TranscriptMessage {
                        id: 710,
                        body: MessageBody::Assistant {
                            text: b"Reply turn #710 line one\nline two\nline three\nline four\nline five\nstreamed line six\nstreamed line seven\nstreamed line eight".to_vec(),
                        },
                    },
                    TranscriptMessage {
                        id: 711,
                        body: MessageBody::User {
                            text: b"Follow-up turn #711".to_vec(),
                        },
                    },
                ],
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        assert!(
            !tv.is_following(),
            "trim_front > 0 prefix eviction must keep auto-follow paused"
        );
        assert!(
            vadj.value() < scroll_before - 50.0,
            "vadjustment must compensate downward for evicted leading turns: before={scroll_before} after={}",
            vadj.value()
        );
        let anchor_y_after_trim = f64::from(
            anchor_lbl
                .compute_bounds(&list_box)
                .expect("anchor bounds after trim_front")
                .y(),
        );
        let screen_y_after_trim = anchor_y_after_trim - vadj.value();
        assert!(
            (screen_y_after_trim - screen_y_before).abs() <= 1.5,
            "anchor reading position must stay pinned on screen across trim_front eviction: before={screen_y_before} after={screen_y_after_trim} (anchor_y_initial={anchor_y_initial} scroll_before={scroll_before} anchor_y_after_trim={anchor_y_after_trim} scroll_after={} upper={} page={})",
            vadj.value(),
            vadj.upper(),
            vadj.page_size()
        );

        // 10d. Selecting code inside a streaming fenced CodeBlock preserves selection and label identity while streaming lines and closing the fence (flags 0 -> 0x01).
        let make_code_line = |text: &str| StyledLine {
            runs: vec![StyledRun {
                text: text.as_bytes().to_vec(),
                fg: 0,
                bg: 0,
                flags: 0,
                url: None,
            }],
        };
        let make_code_block = |flags: u8, lines: Vec<&str>| MarkdownBlock {
            block_id: 99,
            flags,
            content: MarkdownContent::CodeBlock {
                language: b"elixir".to_vec(),
                label: Vec::new(),
                target_path: Vec::new(),
                capability_flags: 0,
                lines: lines.into_iter().map(make_code_line).collect(),
            },
        };

        publish_frame(
            &mut model,
            &mut chrome,
            31,
            &frappe.roles,
            vec![Command::GuiAgentTranscript(Transcript {
                epoch: 9,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: vec![TranscriptMessage {
                    id: 801,
                    body: MessageBody::AssistantMarkdown {
                        blocks: vec![make_code_block(
                            0,
                            vec!["defmodule Demo do", "  def ok, do: :ok"],
                        )],
                    },
                }],
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        let code_line_before: gtk::Label = find_descendant(&widget, |l: &gtk::Label| {
            l.has_css_class("minga-agent-code-body")
                && l.text() == "defmodule Demo do\n  def ok, do: :ok"
        })
        .expect("streaming code block renders as a single selectable multi-line label");
        code_line_before.select_region(0, 9);
        assert_eq!(code_line_before.selection_bounds(), Some((0, 9)));
        let streaming_badge: gtk::Label = find_descendant(&widget, |l: &gtk::Label| {
            l.has_css_class("minga-agent-code-streaming")
        })
        .expect("streaming code badge exists");
        assert!(streaming_badge.is_visible());

        // Append a line while the fence is still open (flags = 0).
        publish_frame(
            &mut model,
            &mut chrome,
            32,
            &frappe.roles,
            vec![Command::GuiAgentTranscript(Transcript {
                epoch: 9,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: vec![TranscriptMessage {
                    id: 801,
                    body: MessageBody::AssistantMarkdown {
                        blocks: vec![make_code_block(
                            0,
                            vec!["defmodule Demo do", "  def ok, do: :ok", "end"],
                        )],
                    },
                }],
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        let code_line_mid: gtk::Label = find_descendant(&widget, |l: &gtk::Label| {
            l.has_css_class("minga-agent-code-body")
                && l.text() == "defmodule Demo do\n  def ok, do: :ok\nend"
        })
        .expect("streaming code block updated in place with appended line");
        assert_eq!(code_line_before, code_line_mid);
        assert_eq!(code_line_mid.selection_bounds(), Some((0, 9)));
        assert!(streaming_badge.is_visible());

        // Close the fence (flags = 0x01); selection, widget identity, and hidden streaming badge must update in place.
        publish_frame(
            &mut model,
            &mut chrome,
            33,
            &frappe.roles,
            vec![Command::GuiAgentTranscript(Transcript {
                epoch: 9,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: vec![TranscriptMessage {
                    id: 801,
                    body: MessageBody::AssistantMarkdown {
                        blocks: vec![make_code_block(
                            0x01,
                            vec!["defmodule Demo do", "  def ok, do: :ok", "end"],
                        )],
                    },
                }],
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        let code_line_after: gtk::Label = find_descendant(&widget, |l: &gtk::Label| {
            l.has_css_class("minga-agent-code-body")
                && l.text() == "defmodule Demo do\n  def ok, do: :ok\nend"
        })
        .expect("completed code block label exists");
        assert_eq!(code_line_before, code_line_after);
        assert_eq!(code_line_after.selection_bounds(), Some((0, 9)));
        assert!(!streaming_badge.is_visible());

        // 10e. Splitting a multi-item Minga turn with trim_front > 0 keeps reading position pinned on a surviving visible item inside that same turn.
        let multi_item_msgs: Vec<TranscriptMessage> = (901u32..=906u32)
            .map(|id| TranscriptMessage {
                id,
                body: MessageBody::Assistant {
                    text: format!("Assistant item #{id}\nline 2\nline 3\nline 4\nline 5\nline 6")
                        .into_bytes(),
                },
            })
            .collect();

        publish_frame(
            &mut model,
            &mut chrome,
            34,
            &frappe.roles,
            vec![Command::GuiAgentTranscript(Transcript {
                epoch: 10,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: multi_item_msgs,
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        vadj.set_value((vadj.upper() - vadj.page_size()).max(0.0));
        settle(&window);
        assert!(tv.is_following());

        let item_904_lbl: gtk::Label = find_descendant(&widget, |l: &gtk::Label| {
            l.has_css_class("minga-agent-prose") && l.text().starts_with("Assistant item #904")
        })
        .expect("multi-item anchor #904 exists");

        let mut split_list_box_opt = item_904_lbl.parent();
        while let Some(ref p) = split_list_box_opt {
            if p.parent().is_some_and(|gp| gp.is::<gtk::Viewport>()) {
                break;
            }
            split_list_box_opt = p.parent();
        }
        let split_list_box = split_list_box_opt.expect("list_box ancestor exists for 10e");

        let item_904_initial_y = f64::from(
            item_904_lbl
                .compute_bounds(&split_list_box)
                .expect("904 initial bounds")
                .y(),
        );
        let split_max_scroll = (vadj.upper() - vadj.page_size()).max(0.0);
        let split_scroll_target =
            (item_904_initial_y - 30.0).clamp(30.0, (split_max_scroll - 70.0).max(30.0));
        assert!(split_max_scroll - split_scroll_target > 50.0);
        vadj.set_value(split_scroll_target);
        settle(&window);
        assert!(!tv.is_following());

        let split_scroll_before = vadj.value();
        let item_904_screen_before = f64::from(
            item_904_lbl
                .compute_bounds(&split_list_box)
                .expect("904 bounds before split trim")
                .y(),
        ) - split_scroll_before;

        // Evict leading items 901..=902 inside the single Minga turn while appending 907.
        publish_frame(
            &mut model,
            &mut chrome,
            35,
            &frappe.roles,
            vec![Command::GuiAgentTranscript(Transcript {
                epoch: 10,
                truncated: true,
                update: TranscriptUpdate::Append {
                    trim_front: 2,
                    base_count: 4,
                },
                messages: vec![TranscriptMessage {
                    id: 907,
                    body: MessageBody::Assistant {
                        text: b"Assistant item #907\nline 2\nline 3".to_vec(),
                    },
                }],
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        assert!(!tv.is_following());
        assert!(vadj.value() < split_scroll_before - 40.0);
        let item_904_screen_after = f64::from(
            item_904_lbl
                .compute_bounds(&split_list_box)
                .expect("904 bounds after split trim")
                .y(),
        ) - vadj.value();
        assert!(
            (item_904_screen_after - item_904_screen_before).abs() <= 1.5,
            "surviving item #904 inside split multi-item turn must stay pinned on screen: before={item_904_screen_before} after={item_904_screen_after}"
        );

        // 10f. User-expanded activity rail keeps its fold override, rail root, and surviving step widgets intact when trim_front evicts its first step and reassigns the leading rail ID.
        publish_frame(
            &mut model,
            &mut chrome,
            36,
            &frappe.roles,
            vec![Command::GuiAgentTranscript(Transcript {
                epoch: 11,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: vec![
                    tool_call(
                        1001,
                        "read_file",
                        "Reading lib/first.ex",
                        ToolStatus::Complete,
                        0,
                        "",
                        vec![],
                    ),
                    tool_call(
                        1002,
                        "read_file",
                        "Reading lib/second.ex",
                        ToolStatus::Complete,
                        0,
                        "",
                        vec![],
                    ),
                    tool_call(
                        1003,
                        "grep",
                        "Searching retained_output",
                        ToolStatus::Complete,
                        0,
                        "",
                        vec![],
                    ),
                ],
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        let rail_toggle: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
            b.has_css_class("minga-agent-rail-toggle-btn")
        })
        .expect("activity rail toggle button exists");
        rail_toggle.emit_clicked();
        settle(&window);

        let step_1002_before: gtk::Label =
            find_descendant(&widget, |l: &gtk::Label| l.text() == "lib/second.ex")
                .expect("surviving step 1002 visible when expanded");
        let step_1003_before: gtk::Label =
            find_descendant(&widget, |l: &gtk::Label| l.text() == "retained_output")
                .expect("surviving step 1003 visible when expanded");
        let rail_root_before = {
            let mut cur = step_1002_before.parent();
            while let Some(ref p) = cur {
                if p.has_css_class("minga-agent-rail") {
                    break;
                }
                cur = p.parent();
            }
            cur.expect("rail root exists")
        };

        // Trim step 1001 (the rail's first step, shifting rail ID 1001 -> 1002) and append step 1004.
        publish_frame(
            &mut model,
            &mut chrome,
            37,
            &frappe.roles,
            vec![Command::GuiAgentTranscript(Transcript {
                epoch: 11,
                truncated: true,
                update: TranscriptUpdate::Append {
                    trim_front: 1,
                    base_count: 2,
                },
                messages: vec![tool_call(
                    1004,
                    "read_file",
                    "Reading lib/fourth.ex",
                    ToolStatus::Complete,
                    0,
                    "",
                    vec![],
                )],
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        assert!(
            find_descendant(widget.upcast_ref(), |l: &gtk::Label| l.text()
                == "lib/first.ex")
            .is_none(),
            "trimmed leading step 1001 must be removed from the rail"
        );
        let step_1002_after: gtk::Label =
            find_descendant(&widget, |l: &gtk::Label| l.text() == "lib/second.ex")
                .expect("expanded rail must keep user fold override and show surviving step 1002");
        let step_1003_after: gtk::Label =
            find_descendant(&widget, |l: &gtk::Label| l.text() == "retained_output")
                .expect("surviving step 1003 must remain visible");
        assert!(
            find_descendant(widget.upcast_ref(), |l: &gtk::Label| l.text()
                == "lib/fourth.ex")
            .is_some(),
            "appended step 1004 must appear in the expanded rail"
        );
        assert_eq!(
            step_1002_before, step_1002_after,
            "surviving step 1002 widget must be reused in place"
        );
        assert_eq!(
            step_1003_before, step_1003_after,
            "surviving step 1003 widget must be reused in place"
        );
        let rail_root_after = {
            let mut cur = step_1002_after.parent();
            while let Some(ref p) = cur {
                if p.has_css_class("minga-agent-rail") {
                    break;
                }
                cur = p.parent();
            }
            cur.expect("rail root still exists")
        };
        assert_eq!(
            rail_root_before, rail_root_after,
            "rail container must be updated in place across leading-step trim"
        );

        // Clicking toggle after rail ID shifted (1001 -> 1002) must still fold cleanly.
        let rail_toggle_after: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
            b.has_css_class("minga-agent-rail-toggle-btn")
        })
        .expect("rail toggle button still exists after trim");
        rail_toggle_after.emit_clicked();
        settle(&window);
        assert!(
            find_descendant(widget.upcast_ref(), |l: &gtk::Label| l.text()
                == "lib/second.ex")
            .is_none(),
            "clicking toggle after leading-step trim must fold the migrated rail"
        );
    }

    window.destroy();

    running_activity_rail_shows_cua_stop_hint_only_while_advertised(&frappe.roles);
    transcript_search_focus_highlights_code_block_and_system_notice_and_scrolls_into_view(
        &themes,
        &sheet,
        capture_dir.as_deref(),
    );
    expanded_live_thinking_keeps_last_three_lines_on_append(&frappe.roles);
    expanded_rail_leading_trim_preserves_inner_reading_position(&frappe.roles);
    streaming_bullet_list_item_preserves_selection(&frappe.roles);
    verify_multiline_selection_and_code_actions(&display);
    verify_transcript_details_footer_diffs_timers_and_header(
        &themes,
        &sheet,
        capture_dir.as_deref(),
    );
}

fn streaming_bullet_list_item_preserves_selection(frappe_roles: &RoleColors) {
    use minga_wire::hand::agent_conversation::{
        MarkdownBlock, MarkdownContent, StyledLine, StyledRun,
    };

    let sink = IntentSink::new(|_| true);
    let agent_surface = AgentSurface::new(SurfaceKind::AgentChat, sink);

    let window = gtk::Window::new();
    window.set_decorated(false);
    window.set_default_size(900, 720);
    window.set_child(Some(&agent_surface.widget()));
    window.present();
    settle(&window);

    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let widget = agent_surface.widget();

    let make_bullet = |block_id: u32, text: &str| MarkdownBlock {
        block_id,
        flags: 0x01,
        content: MarkdownContent::ListItem {
            indent: 0,
            ordered: false,
            ordinal: 0,
            lines: vec![StyledLine {
                runs: vec![StyledRun {
                    text: text.as_bytes().to_vec(),
                    fg: 0,
                    bg: 0,
                    flags: 0,
                    url: None,
                }],
            }],
        },
    };

    publish_frame(
        &mut model,
        &mut chrome,
        1,
        frappe_roles,
        vec![
            Command::GuiAgentChat(GuiAgentChat {
                sections: vec![AgentChatSection::Header(GuiAgentChatHeader {
                    visible: 1,
                    status: 2,
                })],
            }),
            Command::GuiAgentTranscript(Transcript {
                epoch: 22,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: vec![TranscriptMessage {
                    id: 4001,
                    body: MessageBody::AssistantMarkdown {
                        blocks: vec![make_bullet(1, "- Bullet item streams")],
                    },
                }],
            }),
        ],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);

    let bullet_before: gtk::Label = find_descendant(&widget, |l: &gtk::Label| {
        l.has_css_class("minga-agent-prose-line") && l.text() == "Bullet item streams"
    })
    .expect("bullet body label exists");
    bullet_before.select_region(0, 6);
    assert_eq!(bullet_before.selection_bounds(), Some((0, 6)));
    settle(&window);

    publish_frame(
        &mut model,
        &mut chrome,
        2,
        frappe_roles,
        vec![Command::GuiAgentTranscript(Transcript {
            epoch: 22,
            truncated: false,
            update: TranscriptUpdate::FullReplace,
            messages: vec![TranscriptMessage {
                id: 4001,
                body: MessageBody::AssistantMarkdown {
                    blocks: vec![make_bullet(1, "- Bullet item streams more words cleanly.")],
                },
            }],
        })],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);

    let bullet_after: gtk::Label = find_descendant(&widget, |l: &gtk::Label| {
        l.has_css_class("minga-agent-prose-line")
            && l.text() == "Bullet item streams more words cleanly."
    })
    .expect("streaming bullet label updated in place");
    assert_eq!(
        bullet_before, bullet_after,
        "streaming markdown list item must update its body label in place without replacing the widget"
    );
    assert_eq!(
        bullet_after.selection_bounds(),
        Some((0, 6)),
        "active selection on a streaming markdown bullet must survive appended text"
    );

    window.destroy();
}

fn expanded_live_thinking_keeps_last_three_lines_on_append(frappe_roles: &RoleColors) {
    let sink = IntentSink::new(|_| true);
    let agent_surface = AgentSurface::new(SurfaceKind::AgentChat, sink);

    let window = gtk::Window::new();
    window.set_decorated(false);
    window.set_default_size(900, 720);
    window.set_child(Some(&agent_surface.widget()));
    window.present();
    settle(&window);

    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let widget = agent_surface.widget();

    let think_msg = |text: &str| TranscriptMessage {
        id: 2001,
        body: MessageBody::Thinking {
            collapsed: false,
            text: text.as_bytes().to_vec(),
            duration_ms: 0,
        },
    };

    publish_frame(
        &mut model,
        &mut chrome,
        1,
        frappe_roles,
        vec![
            Command::GuiAgentChat(GuiAgentChat {
                sections: vec![AgentChatSection::Header(GuiAgentChatHeader {
                    visible: 1,
                    status: 2,
                })],
            }),
            Command::GuiAgentTranscript(Transcript {
                epoch: 20,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: vec![think_msg("One\nTwo\nThree\nFour")],
            }),
        ],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);

    let toggle: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
        b.has_css_class("minga-agent-rail-toggle-btn")
    })
    .expect("live thinking rail toggle exists");
    toggle.emit_clicked();
    settle(&window);

    let live_label_before: gtk::Label = find_descendant(&widget, |l: &gtk::Label| {
        l.has_css_class("minga-agent-thinking-live")
    })
    .expect("expanded live thinking label exists");
    assert_eq!(live_label_before.text().as_str(), "Two\nThree\nFour");

    // Select "Three" (char offsets 4..9 in "Two\nThree\nFour") before "Five" scrolls "Two\n" off.
    live_label_before.select_region(4, 9);
    assert_eq!(live_label_before.selection_bounds(), Some((4, 9)));
    settle(&window);

    publish_frame(
        &mut model,
        &mut chrome,
        2,
        frappe_roles,
        vec![Command::GuiAgentTranscript(Transcript {
            epoch: 20,
            truncated: false,
            update: TranscriptUpdate::FullReplace,
            messages: vec![think_msg("One\nTwo\nThree\nFour\nFive")],
        })],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);

    let live_label_after: gtk::Label = find_descendant(&widget, |l: &gtk::Label| {
        l.has_css_class("minga-agent-thinking-live")
    })
    .expect("live thinking label still exists after streaming append");
    assert_eq!(
        live_label_before, live_label_after,
        "live thinking label must be updated in place"
    );
    assert_eq!(
        live_label_after.text().as_str(),
        "Three\nFour\nFive",
        "expanded live thinking preview must keep showing only its last three lines"
    );
    let (sel_start, sel_end) = live_label_after
        .selection_bounds()
        .expect("selection on still-visible 'Three' must survive line roll-off");
    let selected_text: String = live_label_after
        .text()
        .chars()
        .skip(sel_start as usize)
        .take((sel_end - sel_start) as usize)
        .collect();
    assert_eq!(
        selected_text, "Three",
        "selection must shift past trimmed 'Two\\n' so the user still copies 'Three'"
    );

    // Now select "Three" right before "Six" scrolls "Three\n" off -> selection must clear instead of shifting onto unrelated text.
    live_label_after.select_region(0, 5);
    settle(&window);
    publish_frame(
        &mut model,
        &mut chrome,
        3,
        frappe_roles,
        vec![Command::GuiAgentTranscript(Transcript {
            epoch: 20,
            truncated: false,
            update: TranscriptUpdate::FullReplace,
            messages: vec![think_msg("One\nTwo\nThree\nFour\nFive\nSix")],
        })],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);

    assert_eq!(live_label_after.text().as_str(), "Four\nFive\nSix");
    assert_eq!(
        live_label_after.selection_bounds(),
        None,
        "selection on scrolled-off line must clear instead of highlighting unrelated text"
    );

    window.destroy();
}

fn expanded_rail_leading_trim_preserves_inner_reading_position(frappe_roles: &RoleColors) {
    let sink = IntentSink::new(|_| true);
    let agent_surface = AgentSurface::new(SurfaceKind::AgentChat, sink);

    let window = gtk::Window::new();
    window.set_decorated(false);
    window.set_default_size(900, 720);
    window.set_child(Some(&agent_surface.widget()));
    window.present();
    settle(&window);

    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let widget = agent_surface.widget();

    let mut messages = Vec::new();
    for i in 1..=16u32 {
        messages.push(tool_call(
            3000 + i,
            "read_file",
            &format!("Read lib/rail_step_{i}.ex"),
            ToolStatus::Complete,
            10,
            "ok",
            vec![],
        ));
    }

    publish_frame(
        &mut model,
        &mut chrome,
        1,
        frappe_roles,
        vec![
            Command::GuiAgentChat(GuiAgentChat {
                sections: vec![AgentChatSection::Header(GuiAgentChatHeader {
                    visible: 1,
                    status: 2,
                })],
            }),
            Command::GuiAgentTranscript(Transcript {
                epoch: 21,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages,
            }),
        ],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);

    let toggle: gtk::Button = find_descendant(&widget, |b: &gtk::Button| {
        b.has_css_class("minga-agent-rail-toggle-btn")
    })
    .expect("long rail toggle exists");
    toggle.emit_clicked();
    settle(&window);

    let rail_scroller: gtk::ScrolledWindow = find_descendant(&widget, |s: &gtk::ScrolledWindow| {
        s.max_content_height() == 240
    })
    .expect("expanded rail scroller exists");
    let vadj = rail_scroller.vadjustment();
    assert!(
        vadj.upper() > vadj.page_size() + 60.0,
        "expanded rail must overflow its 240px cap so scrolling is testable (upper={}, page={})",
        vadj.upper(),
        vadj.page_size()
    );

    // Pick step 5 and scroll so it sits ~26px below the inner viewport top.
    let target_before: gtk::Label =
        find_descendant(&widget, |l: &gtk::Label| l.text() == "lib/rail_step_5.ex")
            .expect("step 5 label exists");
    let vbox = rail_scroller
        .child()
        .and_then(|c| c.downcast::<gtk::Viewport>().ok())
        .and_then(|vp| vp.child())
        .expect("rail inner vbox exists");
    let step5_in_vbox = target_before
        .compute_bounds(&vbox)
        .expect("step 5 bounds in vbox");
    let desired_offset = (f64::from(step5_in_vbox.y()) - 26.0)
        .clamp(0.0, (vadj.upper() - vadj.page_size()).max(0.0));
    vadj.set_value(desired_offset);
    settle(&window);

    let rel_before = target_before
        .compute_bounds(&rail_scroller)
        .expect("step 5 bounds relative to scroller")
        .y();

    // Trim leading step 3001 and append step 3017.
    publish_frame(
        &mut model,
        &mut chrome,
        2,
        frappe_roles,
        vec![Command::GuiAgentTranscript(Transcript {
            epoch: 21,
            truncated: true,
            update: TranscriptUpdate::Append {
                trim_front: 1,
                base_count: 15,
            },
            messages: vec![tool_call(
                3017,
                "read_file",
                "Reading lib/rail_step_17.ex",
                ToolStatus::Running,
                0,
                "",
                vec![],
            )],
        })],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);

    assert!(
        find_descendant(widget.upcast_ref(), |l: &gtk::Label| {
            l.text() == "lib/rail_step_1.ex"
        })
        .is_none(),
        "trimmed leading step 3001 must be removed"
    );
    let target_after: gtk::Label =
        find_descendant(&widget, |l: &gtk::Label| l.text() == "lib/rail_step_5.ex")
            .expect("surviving step 5 label must remain");
    assert_eq!(
        target_before, target_after,
        "surviving step 5 widget must be reused in place"
    );
    let rel_after = target_after
        .compute_bounds(&rail_scroller)
        .expect("step 5 bounds after trim")
        .y();
    assert!(
        (rel_after - rel_before).abs() <= 1.5,
        "surviving step 5 must stay anchored inside the rail scroller across leading trim (before={rel_before}, after={rel_after})"
    );

    window.destroy();
}

fn running_activity_rail_shows_cua_stop_hint_only_while_advertised(frappe_roles: &RoleColors) {
    let sink = IntentSink::new(|_| true);
    let agent_surface = AgentSurface::new(SurfaceKind::AgentChat, sink);

    let window = gtk::Window::new();
    window.set_decorated(false);
    window.set_default_size(900, 720);
    window.set_child(Some(&agent_surface.widget()));
    window.present();
    settle(&window);

    let mut model = Model::new();
    let mut chrome = Chrome::default();

    let running_msg = TranscriptMessage {
        id: 1,
        body: MessageBody::ToolCall(ToolCall {
            header: ToolCallHeader {
                status: ToolStatus::Running,
                error: false,
                collapsed: true,
                duration_ms: 0,
                name: b"shell".to_vec(),
                summary: b"mix test".to_vec(),
                state: 1,
                step: b"Running `mix test`".to_vec(),
            },
            result: Vec::new(),
            footer: ToolCallFooter {
                auto_approved: AutoApproval::No,
                preview_kind: PreviewKind::Command,
                preview_lines: Vec::new(),
            },
        }),
    };

    let details = Command::GuiAgentTranscriptDetails(GuiAgentTranscriptDetails {
        epoch: 1,
        entries: vec![AgentTranscriptEntryDetails {
            id: 1,
            stop_key: "\u{2325}.".as_bytes().to_vec(),
            ..Default::default()
        }],
    });

    publish_frame(
        &mut model,
        &mut chrome,
        1,
        frappe_roles,
        vec![
            Command::GuiAgentChat(GuiAgentChat {
                sections: vec![
                    AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 2,
                    }),
                    AgentChatSection::StopTarget(StopTarget {
                        session_id: b"sess-1".to_vec(),
                        request_id: b"req-1".to_vec(),
                    }),
                    AgentChatSection::StopKeyHint(GuiAgentChatStopKeyHint {
                        key: "\u{2325}.".as_bytes().to_vec(),
                    }),
                ],
            }),
            details.clone(),
            Command::GuiAgentTranscript(Transcript {
                epoch: 1,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: vec![running_msg.clone()],
            }),
        ],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);

    let has_stop_hint = |root: &gtk::Widget| -> bool {
        find_descendant(root, |b: &gtk::Box| {
            b.has_css_class("minga-agent-stop-hint")
                && find_descendant(b.upcast_ref(), |l: &gtk::Label| l.text() == "\u{2325}.")
                    .is_some()
                && find_descendant(b.upcast_ref(), |l: &gtk::Label| l.text() == "stop").is_some()
        })
        .is_some()
    };

    assert!(
        has_stop_hint(&agent_surface.widget()),
        "folded working rail must display ⌥. stop while stop_key_hint is advertised"
    );

    // Clearing stop_key_hint hides the stop shortcut badge on the rail.
    publish_frame(
        &mut model,
        &mut chrome,
        2,
        frappe_roles,
        vec![
            Command::GuiAgentChat(GuiAgentChat {
                sections: vec![
                    AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 2,
                    }),
                    AgentChatSection::StopTarget(StopTarget {
                        session_id: b"sess-1".to_vec(),
                        request_id: b"req-1".to_vec(),
                    }),
                ],
            }),
            details,
        ],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);

    assert!(
        !has_stop_hint(&agent_surface.widget()),
        "rail must hide stop shortcut when stop_key_hint is not advertised"
    );

    window.destroy();
}

fn transcript_search_focus_highlights_code_block_and_system_notice_and_scrolls_into_view(
    themes: &[BundledTheme],
    sheet: &Stylesheet,
    capture_dir: Option<&Path>,
) {
    let frappe = themes
        .iter()
        .find(|t| t.id == "catppuccin_frappe")
        .expect("Catppuccin Frappe theme present");
    let frappe_roles = &frappe.roles;
    sheet.set_roles(frappe_roles);

    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let sink = IntentSink::new(|_| true);
    let agent_surface = AgentSurface::new(SurfaceKind::AgentChat, sink);

    let window = gtk::Window::new();
    window.set_decorated(false);
    window.set_default_size(640, 260);
    window.set_child(Some(&agent_surface.widget()));
    window.present();
    settle(&window);

    let filler = (0..25)
        .map(|i| format!("Paragraph line {i} explaining context."))
        .collect::<Vec<_>>()
        .join("\n");

    let messages = vec![
        TranscriptMessage {
            id: 10,
            body: MessageBody::User {
                text: b"First prompt with needle".to_vec(),
            },
        },
        TranscriptMessage {
            id: 11,
            body: MessageBody::Assistant {
                text: filler.into_bytes(),
            },
        },
        TranscriptMessage {
            id: 12,
            body: MessageBody::System {
                level: minga_wire::hand::agent_conversation::SystemLevel::Info,
                text: b"First notice".to_vec(),
            },
        },
        TranscriptMessage {
            id: 120,
            body: MessageBody::System {
                level: minga_wire::hand::agent_conversation::SystemLevel::Info,
                text: b"Second notice: needle matched".to_vec(),
            },
        },
        TranscriptMessage {
            id: 13,
            body: MessageBody::AssistantMarkdown {
                blocks: vec![
                    MarkdownBlock {
                        block_id: 100,
                        flags: 1,
                        content: MarkdownContent::Paragraph {
                            lines: vec![line(vec![run("Code match below:", 0, 0, None)])],
                        },
                    },
                    MarkdownBlock {
                        block_id: 101,
                        flags: 1,
                        content: MarkdownContent::CodeBlock {
                            language: b"elixir".to_vec(),
                            label: b"Elixir".to_vec(),
                            target_path: Vec::new(),
                            capability_flags: 0,
                            lines: vec![line(vec![run("def needle, do: :ok", 0, 0, None)])],
                        },
                    },
                ],
            },
        },
        TranscriptMessage {
            id: 14,
            body: MessageBody::User {
                text: b"Latest prompt at bottom".to_vec(),
            },
        },
    ];

    let chat_with_focus = |entry_id: u32, block_index: i32| {
        Command::GuiAgentChat(GuiAgentChat {
            sections: vec![
                AgentChatSection::Header(GuiAgentChatHeader {
                    visible: 1,
                    status: 0,
                }),
                AgentChatSection::TranscriptFocus(GuiAgentChatTranscriptFocus {
                    focused_entry_id: entry_id,
                    focused_block_index: block_index as u32,
                    rail_toggle_entry_id: 0,
                    rail_toggle_gen: 0,
                    scroll_cmd: 0,
                    scroll_gen: 0,
                }),
            ],
        })
    };

    publish_frame(
        &mut model,
        &mut chrome,
        1,
        frappe_roles,
        vec![
            chat_with_focus(0, -1),
            Command::GuiAgentTranscript(Transcript {
                epoch: 1,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages,
            }),
        ],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);

    let tv = agent_surface
        .as_chat()
        .expect("AgentChat has chat surface")
        .transcript_view();
    let vadj = tv.scroll_adjustment();
    assert!(
        vadj.upper() > vadj.page_size() + 60.0,
        "transcript must overflow to verify search scroll (upper={}, page={})",
        vadj.upper(),
        vadj.page_size()
    );
    vadj.set_value((vadj.upper() - vadj.page_size()).max(0.0));
    settle(&window);
    let bottom_offset = vadj.value();
    assert!(bottom_offset > 30.0);

    // 1. Focus first search match (user prompt 10): highlights and scrolls up from bottom.
    publish_frame(
        &mut model,
        &mut chrome,
        2,
        frappe_roles,
        vec![chat_with_focus(10, -1)],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);

    let you_turn: gtk::Box = find_descendant(&agent_surface.widget(), |b: &gtk::Box| {
        b.css_classes().iter().any(|c| c == "minga-agent-turn-you")
    })
    .expect("you turn present");
    assert!(you_turn.has_css_class("minga-agent-item-focused"));
    assert!(
        vadj.value() < bottom_offset,
        "focusing earlier search match must scroll up from bottom ({} vs {bottom_offset})",
        vadj.value()
    );

    // 2. Advance n to non-first milestone member 120 inside the merged MilestoneGroup:
    // highlights that group widget and clears prior focus.
    publish_frame(
        &mut model,
        &mut chrome,
        3,
        frappe_roles,
        vec![chat_with_focus(120, -1)],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);

    assert!(!you_turn.has_css_class("minga-agent-item-focused"));
    let focused_sys: gtk::Box = find_descendant(&agent_surface.widget(), |b: &gtk::Box| {
        b.has_css_class("minga-agent-reply-focused")
    })
    .expect("milestone group gains focus highlight for non-first member");
    assert!(focused_sys.has_css_class("minga-agent-reply-focused"));

    // 3. Advance n to code block 0 inside assistant reply 13: focuses code card and capture 3 themes.
    let mut seq = 4u32;
    for slug in ["astrodark", "catppuccin_frappe", "catppuccin_latte"] {
        let theme = themes
            .iter()
            .find(|t| t.id == slug)
            .expect("bundled theme present");
        sheet.set_roles(&theme.roles);
        publish_frame(
            &mut model,
            &mut chrome,
            seq,
            &theme.roles,
            vec![chat_with_focus(13, 0)],
        );
        seq += 1;
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        let png = render_png(&window, &agent_surface.widget(), 640, 260);
        maybe_save(capture_dir, &format!("search_focus_code_{slug}.png"), &png);
    }

    assert!(!focused_sys.has_css_class("minga-agent-reply-focused"));
    let code_card: gtk::Box = find_descendant(&agent_surface.widget(), |b: &gtk::Box| {
        b.has_css_class("minga-agent-code-card")
    })
    .expect("code card present");
    assert!(code_card.has_css_class("minga-agent-item-focused"));

    // 4. Clear focus cleanly on Esc / composer focus.
    // First test cancelling back to a manually scrolled anchor (0 -> 10 -> 0 with input_focused = false):
    // scroll manually to a middle offset, focus item 10 (scrolls away), then clear focus (restores manual offset).
    publish_frame(
        &mut model,
        &mut chrome,
        seq,
        frappe_roles,
        vec![chat_with_focus(0, -1)],
    );
    seq += 1;
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);

    let manual_offset = (bottom_offset * 0.65).round();
    vadj.set_value(manual_offset);
    settle(&window);
    assert!((vadj.value() - manual_offset).abs() <= 2.0);

    publish_frame(
        &mut model,
        &mut chrome,
        seq,
        frappe_roles,
        vec![chat_with_focus(10, -1)],
    );
    seq += 1;
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);
    assert!(
        (vadj.value() - manual_offset).abs() > 10.0,
        "search focus should move away from manual scroll ({} vs {manual_offset})",
        vadj.value()
    );

    publish_frame(
        &mut model,
        &mut chrome,
        seq,
        frappe_roles,
        vec![chat_with_focus(0, -1)],
    );
    seq += 1;
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);

    assert!(!code_card.has_css_class("minga-agent-item-focused"));
    assert!(
        (vadj.value() - manual_offset).abs() <= 2.0,
        "cancelling search without prior focus must restore manual scroll offset ({} vs {manual_offset})",
        vadj.value()
    );

    // 5. Same manual scroll restore when the match lands on the latest item (entry 14, which temporarily jumps to bottom):
    // clearing focus (14 -> 0) must still restore manual_offset instead of staying pinned at the bottom.
    publish_frame(
        &mut model,
        &mut chrome,
        seq,
        frappe_roles,
        vec![chat_with_focus(14, -1)],
    );
    seq += 1;
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);
    assert!(
        vadj.value() > manual_offset + 10.0,
        "focusing latest item 14 should scroll down from manual_offset ({} vs {manual_offset})",
        vadj.value()
    );

    publish_frame(
        &mut model,
        &mut chrome,
        seq,
        frappe_roles,
        vec![chat_with_focus(0, -1)],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);
    assert!(
        (vadj.value() - manual_offset).abs() <= 2.0,
        "cancelling search after landing on latest item must restore manual scroll offset ({} vs {manual_offset})",
        vadj.value()
    );

    window.destroy();

    // 6. Focusing a code card inside the latest assistant reply must scroll the card into view
    // even when several screens of explanation follow it.
    let long_explanation = (0..60)
        .map(|i| {
            format!("Trailing explanation line {i} pushing the bottom far below the code card.")
        })
        .collect::<Vec<_>>()
        .join("\n");

    let latest_code_window = gtk::Window::new();
    latest_code_window.set_decorated(false);
    latest_code_window.set_default_size(640, 240);
    let latest_code_surface = AgentSurface::new(SurfaceKind::AgentChat, IntentSink::new(|_| true));
    latest_code_window.set_child(Some(&latest_code_surface.widget()));
    latest_code_window.present();
    settle(&latest_code_window);

    let mut lc_model = Model::new();
    let mut lc_chrome = Chrome::default();
    publish_frame(
        &mut lc_model,
        &mut lc_chrome,
        1,
        frappe_roles,
        vec![
            chat_with_focus(0, -1),
            Command::GuiAgentTranscript(Transcript {
                epoch: 1,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: vec![
                    TranscriptMessage {
                        id: 1,
                        body: MessageBody::User {
                            text: b"Show example".to_vec(),
                        },
                    },
                    TranscriptMessage {
                        id: 2,
                        body: MessageBody::AssistantMarkdown {
                            blocks: vec![
                                MarkdownBlock {
                                    block_id: 200,
                                    flags: 1,
                                    content: MarkdownContent::CodeBlock {
                                        language: b"elixir".to_vec(),
                                        label: b"Elixir".to_vec(),
                                        target_path: Vec::new(),
                                        capability_flags: 0,
                                        lines: vec![line(vec![run(
                                            "def latest_needle, do: :ok",
                                            0,
                                            0,
                                            None,
                                        )])],
                                    },
                                },
                                MarkdownBlock {
                                    block_id: 201,
                                    flags: 1,
                                    content: MarkdownContent::Paragraph {
                                        lines: long_explanation
                                            .lines()
                                            .map(|l| line(vec![run(l, 0, 0, None)]))
                                            .collect(),
                                    },
                                },
                            ],
                        },
                    },
                ],
            }),
        ],
    );
    latest_code_surface.present(Presented {
        committed: lc_model.committed(),
        chrome: &lc_chrome,
    });
    settle(&latest_code_window);

    let lc_tv = latest_code_surface
        .as_chat()
        .expect("AgentChat has chat surface")
        .transcript_view();
    let lc_vadj = lc_tv.scroll_adjustment();
    lc_vadj.set_value((lc_vadj.upper() - lc_vadj.page_size()).max(0.0));
    settle(&latest_code_window);
    let lc_bottom = lc_vadj.value();
    assert!(
        lc_bottom > lc_vadj.page_size() * 2.0,
        "trailing explanation must push code card far above bottom ({lc_bottom} vs {})",
        lc_vadj.page_size()
    );

    publish_frame(
        &mut lc_model,
        &mut lc_chrome,
        2,
        frappe_roles,
        vec![chat_with_focus(2, 0)],
    );
    latest_code_surface.present(Presented {
        committed: lc_model.committed(),
        chrome: &lc_chrome,
    });
    settle(&latest_code_window);

    let lc_card: gtk::Box = find_descendant(&latest_code_surface.widget(), |b: &gtk::Box| {
        b.has_css_class("minga-agent-code-card")
    })
    .expect("latest reply code card present");
    assert!(lc_card.has_css_class("minga-agent-item-focused"));

    let lc_scroller: gtk::ScrolledWindow =
        find_descendant(&latest_code_surface.widget(), |s: &gtk::ScrolledWindow| {
            s.vadjustment() == lc_vadj
        })
        .expect("transcript scroller present");
    let card_bounds = lc_card
        .compute_bounds(&lc_scroller)
        .expect("code card bounds in scroller");
    assert!(
        card_bounds.y() >= -1.0
            && card_bounds.y() + card_bounds.height() <= lc_scroller.height() as f32 + 1.0,
        "focused code card in latest reply must be visible inside scroller viewport (y={}, h={}, view_h={}, page={}, upper={}, scroll={}, bottom={lc_bottom})",
        card_bounds.y(),
        card_bounds.height(),
        lc_scroller.height(),
        lc_vadj.page_size(),
        lc_vadj.upper(),
        lc_vadj.value()
    );

    latest_code_window.destroy();
}

fn verify_multiline_selection_and_code_actions(display: &gdk::Display) {
    let themes = bundled_themes().expect("bundled themes");
    let widths = [780, 320];
    let run = |text: &str| StyledRun {
        text: text.as_bytes().to_vec(),
        fg: 0,
        bg: 0,
        flags: 0,
        url: None,
    };
    let line = |text: &str| StyledLine {
        runs: vec![run(text)],
    };

    for theme in &themes {
        let theme_name = &theme.id;
        let roles = &theme.roles;
        let _active_sheet = Stylesheet::install(display, roles);
        for width in widths {
            let recorded: Rc<RefCell<Vec<Outbound>>> = Rc::new(RefCell::new(Vec::new()));
            let recorded_cb = Rc::clone(&recorded);
            let sink = IntentSink::new(move |msg| {
                recorded_cb.borrow_mut().push(msg.clone());
                true
            });
            let window = gtk::Window::builder()
                .default_width(width)
                .default_height(520)
                .build();
            let surface = AgentSurface::new(SurfaceKind::AgentChat, sink);
            let widget = surface.widget();
            window.set_child(Some(&widget));
            window.present();

            let mut model = Model::new();
            let mut chrome = Chrome::default();
            let target_roles = roles;
            publish_frame(
                &mut model,
                &mut chrome,
                1,
                target_roles,
                vec![
                    Command::GuiAgentChat(GuiAgentChat {
                        sections: vec![
                            AgentChatSection::Header(GuiAgentChatHeader {
                                visible: 1,
                                status: 0,
                            }),
                            AgentChatSection::TranscriptFocus(GuiAgentChatTranscriptFocus {
                                focused_entry_id: 42,
                                focused_block_index: 1,
                                rail_toggle_entry_id: 0,
                                rail_toggle_gen: 0,
                                scroll_cmd: 0,
                                scroll_gen: 0,
                            }),
                        ],
                    }),
                    Command::GuiAgentTranscript(Transcript {
                        epoch: 7,
                        truncated: false,
                        update: TranscriptUpdate::FullReplace,
                        messages: vec![TranscriptMessage {
                            id: 42,
                            body: MessageBody::AssistantMarkdown {
                                blocks: vec![
                                    MarkdownBlock {
                                        block_id: 1,
                                        flags: 1,
                                        content: MarkdownContent::Paragraph {
                                            lines: vec![
                                                line("First prose line"),
                                                line("Second prose line"),
                                            ],
                                        },
                                    },
                                    MarkdownBlock {
                                        block_id: 2,
                                        flags: 1,
                                        content: MarkdownContent::CodeBlock {
                                            language: b"elixir".to_vec(),
                                            label: b"Elixir".to_vec(),
                                            target_path: Vec::new(),
                                            capability_flags: 1,
                                            lines: vec![
                                                line("IO.puts(:one)"),
                                                line("IO.puts(:two)"),
                                            ],
                                        },
                                    },
                                    MarkdownBlock {
                                        block_id: 3,
                                        flags: 1,
                                        content: MarkdownContent::CodeBlock {
                                            language: b"elixir".to_vec(),
                                            label: b"Elixir".to_vec(),
                                            target_path: b"lib/demo.ex".to_vec(),
                                            capability_flags: 1,
                                            lines: vec![
                                                line("defmodule Demo do"),
                                                line("  def run, do: :ok"),
                                                line("end"),
                                            ],
                                        },
                                    },
                                ],
                            },
                        }],
                    }),
                ],
            );
            let _ = target_roles;
            surface.present(Presented {
                committed: model.committed(),
                chrome: &chrome,
            });
            settle(&window);

            // Multi-line prose is one selectable label spanning both lines.
            let prose_lbl: gtk::Label = find_descendant(&widget, |l: &gtk::Label| {
                l.text() == "First prose line\nSecond prose line"
            })
            .expect("multi-line prose renders as a single selectable label");
            assert!(prose_lbl.is_selectable());
            prose_lbl.select_region(0, 24);
            assert_eq!(prose_lbl.selection_bounds(), Some((0, 24)));

            // Collect both code cards.
            let mut cards = Vec::new();
            collect_descendants_of_class(&widget, "minga-agent-code-card", &mut cards);
            assert_eq!(cards.len(), 2);

            // Card 0 has no target_path: Copy button present, Apply button absent.
            let copy0: gtk::Button = find_descendant(cards[0].upcast_ref(), |b: &gtk::Button| {
                b.has_css_class("minga-agent-code-copy-btn")
            })
            .expect("card 0 has Copy button");
            assert!(!copy0.gets_focus_on_click());
            assert!(
                find_descendant(cards[0].upcast_ref(), |b: &gtk::Button| {
                    b.has_css_class("minga-agent-code-apply-btn")
                })
                .is_none(),
                "card without target_path must omit Apply button"
            );

            // Card 1 has target_path: single multi-line selectable code body + Copy + Apply buttons.
            let code1: gtk::Label = find_descendant(cards[1].upcast_ref(), |l: &gtk::Label| {
                l.has_css_class("minga-agent-code-body")
            })
            .expect("card 1 has single code body label");
            assert_eq!(code1.text(), "defmodule Demo do\n  def run, do: :ok\nend");
            assert!(code1.is_selectable());
            code1.select_region(0, code1.text().chars().count() as i32);
            assert!(code1.selection_bounds().is_some());

            let copy1: gtk::Button = find_descendant(cards[1].upcast_ref(), |b: &gtk::Button| {
                b.has_css_class("minga-agent-code-copy-btn")
            })
            .expect("card 1 has Copy button");
            let apply1: gtk::Button = find_descendant(cards[1].upcast_ref(), |b: &gtk::Button| {
                b.has_css_class("minga-agent-code-apply-btn")
            })
            .expect("card 1 has Apply button");
            assert!(!copy1.gets_focus_on_click());
            assert!(!apply1.gets_focus_on_click());

            let surface_w = widget.width() as f32;
            for (name, btn) in [("copy0", &copy0), ("copy1", &copy1), ("apply1", &apply1)] {
                let bounds = btn.compute_bounds(&widget).expect("button bounds");
                assert!(
                    bounds.x() + bounds.width() <= surface_w + 1.0,
                    "{name} overflows right edge at width {width} ({theme_name}): x={}, w={}, surface_w={surface_w}",
                    bounds.x(),
                    bounds.width()
                );
            }

            if let Some(dir) = std::env::var_os(CAPTURE_ENV) {
                let png = render_png(&window, &widget, width, 520);
                let out_dir = PathBuf::from(dir);
                std::fs::create_dir_all(&out_dir).expect("create capture dir");
                std::fs::write(
                    out_dir.join(format!("6754_code_actions_{theme_name}_{width}.png")),
                    &png,
                )
                .expect("write capture png");
            }

            copy0.emit_clicked();
            copy1.emit_clicked();
            assert_eq!(copy0.label().as_deref(), Some("Copy"));
            assert_eq!(copy1.label().as_deref(), Some("Copy"));
            assert!(!copy1.has_css_class("minga-agent-code-action-confirmed"));
            let tv = surface.as_chat().expect("agent chat").transcript_view();
            assert!(tv.confirm_pending_copy());
            assert!(!tv.confirm_pending_copy());
            assert_eq!(copy0.label().as_deref(), Some("Copy"));
            assert_eq!(copy1.label().as_deref(), Some("Copied"));
            assert!(copy1.has_css_class("minga-agent-code-action-confirmed"));
            apply1.emit_clicked();
            assert_eq!(apply1.label().as_deref(), Some("Sent"));
            assert!(apply1.has_css_class("minga-agent-code-action-confirmed"));

            // Focused metadata strip on card 1 exposes clickable action buttons.
            let strip: gtk::Box = find_descendant(cards[1].upcast_ref(), |b: &gtk::Box| {
                b.has_css_class("minga-agent-focus-meta")
            })
            .expect("card 1 focus metadata strip exists");
            assert!(strip.is_visible());
            let click_strip = |label: &str| {
                let btn: gtk::Button = find_descendant(strip.upcast_ref(), |b: &gtk::Button| {
                    b.label().as_deref() == Some(label)
                })
                .unwrap_or_else(|| panic!("strip button {label:?} exists"));
                assert!(!btn.gets_focus_on_click());
                btn.emit_clicked();
            };
            click_strip("y copy code");
            click_strip("ga apply");
            click_strip("Y copy reply");
            click_strip("i compose");

            let commands: Vec<String> = recorded
                .borrow()
                .iter()
                .filter_map(|out| match out {
                    Outbound::GuiAction(GuiAction::ExecuteCommand { name }) => {
                        Some(String::from_utf8_lossy(name).into_owned())
                    }
                    _ => None,
                })
                .collect();
            assert_eq!(
                commands,
                vec![
                    "agent_copy_code_block:7:42:0",
                    "agent_copy_code_block:7:42:1",
                    "agent_apply_code_block:7:42:1",
                    "agent_copy_code_block:7:42:1",
                    "agent_apply_code_block:7:42:1",
                    "agent_copy_message:7:42",
                    "agent_focus_input",
                ],
                "unexpected commands for {theme_name} at width {width}"
            );

            window.destroy();
        }
    }

    // Regression checks for #6754 review blockers:
    // 1. No button reference cycle (weak refs drop when surface + window are destroyed).
    // 2. Bumping `epoch` for the same `entry_id` refreshes header Copy/Apply closures.
    // 3. Changing an earlier CodeBlock into a Paragraph shifts the surviving card's code_idx to 0.
    let frappe_roles = &themes
        .iter()
        .find(|t| t.id == "catppuccin_frappe")
        .expect("catppuccin_frappe")
        .roles;
    let _sheet = Stylesheet::install(display, frappe_roles);
    let recorded: Rc<RefCell<Vec<Outbound>>> = Rc::new(RefCell::new(Vec::new()));
    let recorded_cb = Rc::clone(&recorded);
    let sink = IntentSink::new(move |msg| {
        recorded_cb.borrow_mut().push(msg.clone());
        true
    });
    let window = gtk::Window::builder()
        .default_width(640)
        .default_height(480)
        .build();
    let surface = AgentSurface::new(SurfaceKind::AgentChat, sink);
    let widget = surface.widget();
    window.set_child(Some(&widget));
    window.present();

    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let make_blocks = |first_is_code: bool| {
        let first = if first_is_code {
            MarkdownBlock {
                block_id: 10,
                flags: 1,
                content: MarkdownContent::CodeBlock {
                    language: b"elixir".to_vec(),
                    label: b"Elixir".to_vec(),
                    target_path: Vec::new(),
                    capability_flags: 1,
                    lines: vec![line("IO.puts(:first)")],
                },
            }
        } else {
            MarkdownBlock {
                block_id: 10,
                flags: 1,
                content: MarkdownContent::Paragraph {
                    lines: vec![line("Now prose")],
                },
            }
        };
        vec![
            first,
            MarkdownBlock {
                block_id: 11,
                flags: 1,
                content: MarkdownContent::Paragraph {
                    lines: vec![line("Middle prose")],
                },
            },
            MarkdownBlock {
                block_id: 12,
                flags: 1,
                content: MarkdownContent::CodeBlock {
                    language: b"elixir".to_vec(),
                    label: b"Elixir".to_vec(),
                    target_path: b"lib/demo.ex".to_vec(),
                    capability_flags: 1,
                    lines: vec![line("defmodule Demo do"), line("end")],
                },
            },
        ]
    };

    let present_epoch =
        |model: &mut Model, chrome: &mut Chrome, seq: u32, epoch: u32, first_is_code: bool| {
            publish_frame(
                model,
                chrome,
                seq,
                frappe_roles,
                vec![
                    Command::GuiAgentChat(GuiAgentChat {
                        sections: vec![AgentChatSection::Header(GuiAgentChatHeader {
                            visible: 1,
                            status: 0,
                        })],
                    }),
                    Command::GuiAgentTranscript(Transcript {
                        epoch,
                        truncated: false,
                        update: TranscriptUpdate::FullReplace,
                        messages: vec![TranscriptMessage {
                            id: 42,
                            body: MessageBody::AssistantMarkdown {
                                blocks: make_blocks(first_is_code),
                            },
                        }],
                    }),
                ],
            );
            surface.present(Presented {
                committed: model.committed(),
                chrome,
            });
            settle(&window);
        };
    let collect_cmds = |recorded: &Rc<RefCell<Vec<Outbound>>>| -> Vec<String> {
        recorded
            .borrow_mut()
            .drain(..)
            .filter_map(|out| match out {
                Outbound::GuiAction(GuiAction::ExecuteCommand { name }) => {
                    Some(String::from_utf8_lossy(&name).into_owned())
                }
                _ => None,
            })
            .collect()
    };

    // Initial render: epoch 7, [CodeBlock(0), Paragraph, CodeBlock(1)].
    present_epoch(&mut model, &mut chrome, 1, 7, true);
    let mut cards = Vec::new();
    collect_descendants_of_class(&widget, "minga-agent-code-card", &mut cards);
    assert_eq!(cards.len(), 2);
    let copy_btn_e7: gtk::Button = find_descendant(cards[1].upcast_ref(), |b: &gtk::Button| {
        b.has_css_class("minga-agent-code-copy-btn")
    })
    .expect("card 1 copy button");
    let apply_btn_e7: gtk::Button = find_descendant(cards[1].upcast_ref(), |b: &gtk::Button| {
        b.has_css_class("minga-agent-code-apply-btn")
    })
    .expect("card 1 apply button");
    let copy_weak = copy_btn_e7.downgrade();
    let apply_weak = apply_btn_e7.downgrade();
    copy_btn_e7.emit_clicked();
    apply_btn_e7.emit_clicked();
    assert_eq!(
        collect_cmds(&recorded),
        vec![
            "agent_copy_code_block:7:42:1",
            "agent_apply_code_block:7:42:1"
        ]
    );
    drop(copy_btn_e7);
    drop(apply_btn_e7);
    drop(cards);

    // Bump epoch to 8 with the exact same entry_id and block layout; buttons must emit epoch 8.
    present_epoch(&mut model, &mut chrome, 2, 8, true);
    let mut cards = Vec::new();
    collect_descendants_of_class(&widget, "minga-agent-code-card", &mut cards);
    assert_eq!(cards.len(), 2);
    let copy_btn_e8: gtk::Button = find_descendant(cards[1].upcast_ref(), |b: &gtk::Button| {
        b.has_css_class("minga-agent-code-copy-btn")
    })
    .expect("epoch 8 card 1 copy button");
    let apply_btn_e8: gtk::Button = find_descendant(cards[1].upcast_ref(), |b: &gtk::Button| {
        b.has_css_class("minga-agent-code-apply-btn")
    })
    .expect("epoch 8 card 1 apply button");
    copy_btn_e8.emit_clicked();
    apply_btn_e8.emit_clicked();
    assert_eq!(
        collect_cmds(&recorded),
        vec![
            "agent_copy_code_block:8:42:1",
            "agent_apply_code_block:8:42:1"
        ]
    );
    // Destroyed epoch-7 buttons must not be leaked by signal closure self-cycles.
    let ctx = glib::MainContext::default();
    while ctx.iteration(false) {}
    assert!(
        copy_weak.upgrade().is_none(),
        "copy button leaked via strong closure cycle"
    );
    assert!(
        apply_weak.upgrade().is_none(),
        "apply button leaked via strong closure cycle"
    );
    drop(copy_btn_e8);
    drop(apply_btn_e8);
    drop(cards);

    // Replace [CodeBlock(0), Paragraph, CodeBlock(1)] with [Paragraph, Paragraph, CodeBlock(0)].
    present_epoch(&mut model, &mut chrome, 3, 8, false);
    let mut cards = Vec::new();
    collect_descendants_of_class(&widget, "minga-agent-code-card", &mut cards);
    assert_eq!(cards.len(), 1);
    let copy_shifted: gtk::Button = find_descendant(cards[0].upcast_ref(), |b: &gtk::Button| {
        b.has_css_class("minga-agent-code-copy-btn")
    })
    .expect("shifted card 0 copy button");
    let apply_shifted: gtk::Button = find_descendant(cards[0].upcast_ref(), |b: &gtk::Button| {
        b.has_css_class("minga-agent-code-apply-btn")
    })
    .expect("shifted card 0 apply button");
    copy_shifted.emit_clicked();
    apply_shifted.emit_clicked();
    assert_eq!(
        collect_cmds(&recorded),
        vec![
            "agent_copy_code_block:8:42:0",
            "agent_apply_code_block:8:42:0"
        ]
    );

    // Regression check for PR #6823 review: Ctrl+Shift+C (KeyRoute::Copy) copies highlighted
    // multi-line transcript text to the clipboard natively instead of routing CmdCopy to BEAM,
    // while leaving non-transcript focus on the BEAM CmdCopy path.
    let code_lbl: gtk::Label = find_descendant(cards[0].upcast_ref(), |l: &gtk::Label| {
        l.has_css_class("minga-agent-code-body")
    })
    .expect("shifted card 0 code body label");
    assert!(code_lbl.grab_focus());
    let expected_code = "defmodule Demo do\nend";
    assert_eq!(code_lbl.text(), expected_code);
    code_lbl.select_region(0, expected_code.chars().count() as i32);
    assert_eq!(
        minga_gtk::shell::keys::route(
            gdk::Key::C,
            Some(gdk::Key::c),
            gdk::ModifierType::CONTROL_MASK | gdk::ModifierType::SHIFT_MASK,
        ),
        minga_gtk::shell::keys::KeyRoute::Copy
    );
    let chat_tv = surface
        .as_chat()
        .expect("AgentChat has chat surface")
        .transcript_view();
    let clipboard = window.clipboard();
    clipboard.set_text("STALE-CLIPBOARD-SEED");
    assert!(
        minga_gtk::surface::agent::transcript::copy_selected_transcript_text(
            &[chat_tv],
            GtkWindowExt::focus(&window).as_ref(),
            &clipboard,
        )
    );
    let copied_text: Rc<RefCell<Option<String>>> = Rc::new(RefCell::new(None));
    let copied_slot = Rc::clone(&copied_text);
    clipboard.read_text_async(None::<&gtk::gio::Cancellable>, move |res| {
        *copied_slot.borrow_mut() = res.ok().flatten().map(|s| s.to_string());
    });
    let deadline = Instant::now() + Duration::from_secs(5);
    while copied_text.borrow().is_none() && Instant::now() < deadline {
        ctx.iteration(true);
    }
    assert_eq!(
        copied_text.borrow().as_deref(),
        Some(expected_code),
        "Ctrl+Shift+C must place the exact multi-line transcript selection on the clipboard"
    );

    // Focusing a non-transcript control (or clearing selection) yields back to BEAM CmdCopy.
    assert!(copy_shifted.grab_focus());
    assert!(
        !minga_gtk::surface::agent::transcript::copy_selected_transcript_text(
            &[chat_tv],
            GtkWindowExt::focus(&window).as_ref(),
            &clipboard,
        )
    );
    assert!(code_lbl.grab_focus());
    code_lbl.select_region(0, 0);
    assert!(
        !minga_gtk::surface::agent::transcript::copy_selected_transcript_text(
            &[chat_tv],
            GtkWindowExt::focus(&window).as_ref(),
            &clipboard,
        )
    );

    drop(code_lbl);
    drop(copy_shifted);
    drop(apply_shifted);
    drop(cards);

    // Regression check for PR #6823 review #3: read-only previews suppress Apply buttons
    // (both card header Apply and focused strip "ga apply") while keeping Copy available.
    chat_tv.set_apply_enabled(false);
    let ro_transcript = model.committed().conversation().transcript().clone();
    chat_tv.update(&ro_transcript, false, false, true);
    chat_tv.apply_transcript_focus(42, 0, 0, 0, 0, 0);
    let mut ro_cards = Vec::new();
    collect_descendants_of_class(&widget, "minga-agent-code-card", &mut ro_cards);
    assert_eq!(ro_cards.len(), 1);
    assert!(
        find_descendant(ro_cards[0].upcast_ref(), |b: &gtk::Button| {
            b.has_css_class("minga-agent-code-apply-btn")
        })
        .is_none(),
        "read-only preview must hide code-card header Apply button"
    );
    let ro_copy: gtk::Button = find_descendant(ro_cards[0].upcast_ref(), |b: &gtk::Button| {
        b.has_css_class("minga-agent-code-copy-btn")
    })
    .expect("read-only preview keeps Copy button");
    assert!(ro_copy.is_sensitive());
    let ro_strip: gtk::Box = find_descendant(ro_cards[0].upcast_ref(), |b: &gtk::Box| {
        b.has_css_class("minga-agent-focus-meta")
    })
    .expect("read-only preview focused card has meta strip");
    assert!(
        find_descendant(ro_strip.upcast_ref(), |b: &gtk::Button| {
            b.label().as_deref() == Some("ga apply")
        })
        .is_none(),
        "read-only preview must suppress 'ga apply' strip button"
    );
    assert!(
        find_descendant(ro_strip.upcast_ref(), |b: &gtk::Button| {
            b.label().as_deref() == Some("y copy code")
        })
        .is_some(),
        "read-only preview must keep 'y copy code' strip button"
    );
    chat_tv.set_apply_enabled(true);
    chat_tv.update(&ro_transcript, false, false, true);
    chat_tv.apply_transcript_focus(42, 0, 0, 0, 0, 0);
    let mut rw_cards = Vec::new();
    collect_descendants_of_class(&widget, "minga-agent-code-card", &mut rw_cards);
    assert!(
        find_descendant(rw_cards[0].upcast_ref(), |b: &gtk::Button| {
            b.has_css_class("minga-agent-code-apply-btn")
        })
        .is_some(),
        "writable conversation restores code-card header Apply button"
    );
    let rw_strip: gtk::Box = find_descendant(rw_cards[0].upcast_ref(), |b: &gtk::Box| {
        b.has_css_class("minga-agent-focus-meta")
    })
    .expect("writable preview focused card has meta strip");
    assert!(
        find_descendant(rw_strip.upcast_ref(), |b: &gtk::Button| {
            b.label().as_deref() == Some("ga apply")
        })
        .is_some(),
        "writable conversation restores 'ga apply' strip button"
    );
    drop(ro_copy);
    drop(ro_strip);
    drop(ro_cards);
    drop(rw_strip);
    drop(rw_cards);

    window.destroy();
    drop(widget);
    drop(surface);
    while ctx.iteration(false) {}
}

fn collect_descendants_of_class(root: &gtk::Widget, class_name: &str, out: &mut Vec<gtk::Widget>) {
    if root.has_css_class(class_name) {
        out.push(root.clone());
    }
    let mut child = root.first_child();
    while let Some(c) = child {
        child = c.next_sibling();
        collect_descendants_of_class(&c, class_name, out);
    }
}

fn verify_transcript_details_footer_diffs_timers_and_header(
    themes: &[BundledTheme],
    sheet: &Stylesheet,
    capture_dir: Option<&Path>,
) {
    use minga_wire::generated::messages::{GuiAgentChatPaneTarget, GuiAgentChatReplyChrome};

    let pane_target = GuiAgentChatPaneTarget {
        window_id: 258,
        generation: 72_623_859_790_382_856,
    };
    let expected_review_cmd = format!(
        "task_review_open:{}:{}",
        pane_target.window_id, pane_target.generation
    )
    .into_bytes();

    let settings = gtk::Settings::default().expect("settings");
    let prev_anim = settings.is_gtk_enable_animations();
    settings.set_gtk_enable_animations(false);

    let sent = Rc::new(RefCell::new(Vec::<Outbound>::new()));
    let log = Rc::clone(&sent);
    let sink = IntentSink::new(move |m| {
        log.borrow_mut().push(m.clone());
        true
    });

    let now_ms: u64 = 1_760_000_000_000;
    let session_started_ms = now_ms - 12 * 60_000;
    let tool_started_ms = now_ms - 4_000;

    let agent_surface = AgentSurface::new(SurfaceKind::AgentChat, sink.clone());
    let chat_impl = agent_surface.as_chat().expect("AgentChat has chat surface");
    chat_impl.set_reference_now_unix_ms(Some(now_ms));
    let widget = agent_surface.widget();

    let container = gtk::Overlay::new();
    container.add_css_class("minga-surface");
    let bg = gtk::Box::builder().hexpand(true).vexpand(true).build();
    container.set_child(Some(&bg));
    container.add_overlay(&widget);

    let window = gtk::Window::new();
    window.set_decorated(false);
    window.set_default_size(760, 680);
    window.set_child(Some(&container));
    window.present();
    settle(&window);

    let messages = vec![
        TranscriptMessage {
            id: 1,
            body: MessageBody::User {
                text: b"Add reply review chip and diff counts to the transcript.".to_vec(),
            },
        },
        TranscriptMessage {
            id: 2,
            body: MessageBody::ToolCall(ToolCall {
                header: ToolCallHeader {
                    status: ToolStatus::Complete,
                    error: false,
                    collapsed: true,
                    duration_ms: 1_200,
                    name: b"edit_file".to_vec(),
                    summary: b"rust/minga-gtk/src/surface/agent/transcript.rs".to_vec(),
                    state: 6,
                    step: b"Edited rust/minga-gtk/src/surface/agent/transcript.rs".to_vec(),
                },
                result: Vec::new(),
                footer: ToolCallFooter {
                    auto_approved: AutoApproval::No,
                    preview_kind: PreviewKind::Args,
                    preview_lines: Vec::new(),
                },
            }),
        },
        TranscriptMessage {
            id: 3,
            body: MessageBody::ToolCall(ToolCall {
                header: ToolCallHeader {
                    status: ToolStatus::Running,
                    error: false,
                    collapsed: true,
                    duration_ms: 0,
                    name: b"shell".to_vec(),
                    summary: b"cargo test -p minga-gtk".to_vec(),
                    state: 1,
                    step: b"Running `cargo test -p minga-gtk`".to_vec(),
                },
                result: Vec::new(),
                footer: ToolCallFooter {
                    auto_approved: AutoApproval::No,
                    preview_kind: PreviewKind::Command,
                    preview_lines: Vec::new(),
                },
            }),
        },
        TranscriptMessage {
            id: 4,
            body: MessageBody::Assistant {
                text: b"Updated the transcript footer chip, diff count badges, and running timer."
                    .to_vec(),
            },
        },
        TranscriptMessage {
            id: 5,
            body: MessageBody::ApprovalToolCall(ApprovalCard {
                status: 0,
                name: b"edit_file".to_vec(),
                summary: b"Edit transcript.rs?".to_vec(),
                tool_call_id: b"tc-edit-1".to_vec(),
                session_id: b"sess-1".to_vec(),
                request_id: b"req-1".to_vec(),
                preview_kind: PreviewKind::Diff,
                preview_lines: vec![
                    b"@@ -10,2 +10,3 @@".to_vec(),
                    b"-old line".to_vec(),
                    b"+new line".to_vec(),
                    b"+second line".to_vec(),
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
            }),
        },
    ];

    let details = Command::GuiAgentTranscriptDetails(GuiAgentTranscriptDetails {
        epoch: 10,
        entries: vec![
            AgentTranscriptEntryDetails {
                id: 1,
                occurred_at_unix_ms: now_ms - 60_000,
                ..Default::default()
            },
            AgentTranscriptEntryDetails {
                id: 2,
                has_diff: 1,
                lines_added: 14,
                lines_removed: 3,
                ..Default::default()
            },
            AgentTranscriptEntryDetails {
                id: 3,
                started_at_unix_ms: tool_started_ms,
                stop_key: "\u{2325}.".as_bytes().to_vec(),
                ..Default::default()
            },
            AgentTranscriptEntryDetails {
                id: 4,
                footer_kind: 2,
                footer_label: b"1 file changed".to_vec(),
                footer_duration: b"12 s".to_vec(),
                occurred_at_unix_ms: now_ms - 10_000,
                ..Default::default()
            },
            AgentTranscriptEntryDetails {
                id: 5,
                has_diff: 1,
                lines_added: 2,
                lines_removed: 1,
                edit_filename: b"rust/minga-gtk/src/surface/agent/transcript.rs".to_vec(),
                ..Default::default()
            },
        ],
    });

    let frappe = themes
        .iter()
        .find(|t| t.id == "catppuccin_frappe")
        .expect("catppuccin_frappe");
    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let split_layout = GuiSurfaceLayout {
        placements: Some(vec![SurfacePlacement {
            surface_id: SURFACE_ID_AGENT_CHAT_CONTENT,
            rect: Rect {
                row: 0,
                col: 0,
                width: 95,
                height: 34,
            },
            z: 2,
            hit_kind: 1,
        }]),
    };

    publish_frame(
        &mut model,
        &mut chrome,
        1,
        &frappe.roles,
        vec![
            Command::GuiSurfaceLayout(split_layout),
            Command::GuiAgentChat(GuiAgentChat {
                sections: vec![
                    AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 2,
                    }),
                    AgentChatSection::ConversationTitle(GuiAgentChatConversationTitle {
                        title: b"Transcript details check".to_vec(),
                    }),
                    AgentChatSection::PaneLabel(GuiAgentChatPaneLabel { focused: 1 }),
                    AgentChatSection::PaneTarget(pane_target.clone()),
                    AgentChatSection::ReplyChrome(GuiAgentChatReplyChrome {
                        session_started_at_unix_ms: session_started_ms,
                        review_key: b"SPC a r".to_vec(),
                    }),
                    AgentChatSection::StopTarget(StopTarget {
                        session_id: b"sess-1".to_vec(),
                        request_id: b"req-1".to_vec(),
                    }),
                    AgentChatSection::StopKeyHint(GuiAgentChatStopKeyHint {
                        key: "\u{2325}.".as_bytes().to_vec(),
                    }),
                ],
            }),
            details.clone(),
            Command::GuiAgentTranscript(Transcript {
                epoch: 10,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: messages.clone(),
            }),
        ],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);

    // AC4: Split pane header shows muted monospaced session elapsed label ("12 min").
    let header_elapsed: gtk::Label = find_descendant(&widget, |l: &gtk::Label| {
        l.has_css_class("minga-pane-header-elapsed")
    })
    .expect("split pane header elapsed label");
    assert!(header_elapsed.is_visible());
    assert_eq!(header_elapsed.text(), "12 min");

    // AC1: Clickable Review footer chip emits ExecuteCommand { name: "task_review" }.
    let footer_chip: gtk::Box = find_descendant(&widget, |b: &gtk::Box| {
        b.has_css_class("minga-agent-reply-footer")
    })
    .expect("reply footer chip");
    assert!(footer_chip.is_visible());
    assert!(
        find_descendant(footer_chip.upcast_ref(), |l: &gtk::Label| {
            l.text() == "1 file changed"
        })
        .is_some()
    );
    assert!(
        find_descendant(footer_chip.upcast_ref(), |l: &gtk::Label| {
            l.text() == "SPC a r"
        })
        .is_some()
    );
    assert!(
        find_descendant(footer_chip.upcast_ref(), |l: &gtk::Label| {
            l.text() == "12 s"
        })
        .is_some()
    );
    let review_btn: gtk::Button = find_descendant(footer_chip.upcast_ref(), |b: &gtk::Button| {
        b.has_css_class("minga-agent-reply-review-btn")
    })
    .expect("review button");
    assert!(review_btn.is_sensitive());
    sent.borrow_mut().clear();
    review_btn.emit_clicked();
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::ExecuteCommand {
            name: expected_review_cmd.clone(),
        })],
        "clicking reply footer review chip must emit task_review_open:<window>:<generation>"
    );

    // Expand the activity rail so completed edit diff pill and running timer are visible.
    if let Some(toggle_btn) = find_descendant(&widget, |b: &gtk::Button| {
        b.has_css_class("minga-agent-rail-toggle-btn")
    }) {
        toggle_btn.emit_clicked();
        settle(&window);
    }

    // AC2: Completed edit tool step renders green +14 and red −3 counts.
    let mut diff_boxes = Vec::new();
    collect_descendants_of_class(&widget, "minga-agent-diff-counts", &mut diff_boxes);
    assert!(
        diff_boxes.iter().any(|b| {
            find_descendant(b, |l: &gtk::Label| l.text() == "+14").is_some()
                && find_descendant(b, |l: &gtk::Label| l.text() == "\u{2212}3").is_some()
        }),
        "completed edit step must render +14 and −3 diff count pills"
    );

    // AC2: Approval card renders edit_filename and +2 / −1 beside the approval question.
    let approval_meta: gtk::Box = find_descendant(&widget, |b: &gtk::Box| {
        b.has_css_class("minga-approval-edit-meta")
    })
    .expect("approval card edit metadata");
    assert!(
        find_descendant(approval_meta.upcast_ref(), |l: &gtk::Label| {
            l.text() == "rust/minga-gtk/src/surface/agent/transcript.rs"
        })
        .is_some()
    );
    assert!(
        find_descendant(approval_meta.upcast_ref(), |l: &gtk::Label| {
            l.text() == "+2"
        })
        .is_some()
    );
    assert!(
        find_descendant(approval_meta.upcast_ref(), |l: &gtk::Label| {
            l.text() == "\u{2212}1"
        })
        .is_some()
    );

    // AC3: Running tool step renders live elapsed seconds ("4 s") and stop hint ("⌥. stop").
    let running_meta: gtk::Box = find_descendant(&widget, |b: &gtk::Box| {
        b.has_css_class("minga-agent-tool-running-meta")
    })
    .expect("running tool metadata");
    assert!(
        find_descendant(running_meta.upcast_ref(), |l: &gtk::Label| {
            l.text() == "4 s"
        })
        .is_some(),
        "running tool step must show derived elapsed seconds"
    );
    assert!(
        find_descendant(running_meta.upcast_ref(), |b: &gtk::Box| {
            b.has_css_class("minga-agent-stop-hint")
        })
        .is_some(),
        "running tool step must show active stop hint"
    );

    // Render visual captures across all 3 bundled themes at normal (760x680) and narrow (360x680) widths.
    for theme in themes {
        sheet.set_roles(&theme.roles);
        let mut t_model = Model::new();
        let mut t_chrome = Chrome::default();
        let narrow_layout = GuiSurfaceLayout {
            placements: Some(vec![SurfacePlacement {
                surface_id: SURFACE_ID_AGENT_CHAT_CONTENT,
                rect: Rect {
                    row: 0,
                    col: 0,
                    width: 45,
                    height: 34,
                },
                z: 2,
                hit_kind: 1,
            }]),
        };
        let wide_layout = GuiSurfaceLayout {
            placements: Some(vec![SurfacePlacement {
                surface_id: SURFACE_ID_AGENT_CHAT_CONTENT,
                rect: Rect {
                    row: 0,
                    col: 0,
                    width: 95,
                    height: 34,
                },
                z: 2,
                hit_kind: 1,
            }]),
        };

        for (frame_seq, label, w, layout) in [
            (1_u32, "wide", 760, wide_layout),
            (2_u32, "narrow", 360, narrow_layout),
        ] {
            window.set_default_size(w, 680);
            publish_frame(
                &mut t_model,
                &mut t_chrome,
                frame_seq,
                &theme.roles,
                vec![
                    Command::GuiSurfaceLayout(layout),
                    Command::GuiAgentChat(GuiAgentChat {
                        sections: vec![
                            AgentChatSection::Header(GuiAgentChatHeader {
                                visible: 1,
                                status: 2,
                            }),
                            AgentChatSection::ConversationTitle(GuiAgentChatConversationTitle {
                                title: b"Transcript details check".to_vec(),
                            }),
                            AgentChatSection::PaneLabel(GuiAgentChatPaneLabel { focused: 1 }),
                            AgentChatSection::ReplyChrome(GuiAgentChatReplyChrome {
                                session_started_at_unix_ms: session_started_ms,
                                review_key: b"SPC a r".to_vec(),
                            }),
                            AgentChatSection::StopTarget(StopTarget {
                                session_id: b"sess-1".to_vec(),
                                request_id: b"req-1".to_vec(),
                            }),
                            AgentChatSection::StopKeyHint(GuiAgentChatStopKeyHint {
                                key: "\u{2325}.".as_bytes().to_vec(),
                            }),
                        ],
                    }),
                    details.clone(),
                    Command::GuiAgentTranscript(Transcript {
                        epoch: 10,
                        truncated: false,
                        update: TranscriptUpdate::FullReplace,
                        messages: messages.clone(),
                    }),
                ],
            );
            agent_surface.present(Presented {
                committed: t_model.committed(),
                chrome: &t_chrome,
            });
            settle(&window);
            let png = render_png(&window, container.upcast_ref(), w, 680);
            maybe_save(
                capture_dir,
                &format!("transcript-details-{}-{label}.png", theme.id),
                &png,
            );
        }
    }

    // AC4: Full-window conversation omits the pane header and elapsed label completely.
    // Without a PaneTarget, the Review button must stay disabled (never fall back to generic task_review).
    publish_frame(
        &mut model,
        &mut chrome,
        2,
        &frappe.roles,
        vec![Command::GuiAgentChat(GuiAgentChat {
            sections: vec![
                AgentChatSection::Header(GuiAgentChatHeader {
                    visible: 1,
                    status: 0,
                }),
                AgentChatSection::ReplyChrome(GuiAgentChatReplyChrome {
                    session_started_at_unix_ms: session_started_ms,
                    review_key: Vec::new(),
                }),
            ],
        })],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);
    assert!(!chat_impl.pane_label().is_shown());

    let no_target_footer: gtk::Box = find_descendant(&widget, |b: &gtk::Box| {
        b.has_css_class("minga-agent-reply-footer")
    })
    .expect("footer chip without pane target");
    let no_target_btn: gtk::Button =
        find_descendant(no_target_footer.upcast_ref(), |b: &gtk::Button| {
            b.has_css_class("minga-agent-reply-review-btn")
        })
        .expect("review button without target");
    assert!(
        !no_target_btn.is_sensitive(),
        "review button must be disabled when no pane target is committed"
    );

    // AC1: Review chip remains clickable with a valid PaneTarget even when reply_review_key is empty,
    // and tool-only replies with the footer attached to a rail tool entry still render the chip.
    let tool_only_details = Command::GuiAgentTranscriptDetails(GuiAgentTranscriptDetails {
        epoch: 12,
        entries: vec![AgentTranscriptEntryDetails {
            id: 2,
            has_diff: 1,
            lines_added: 14,
            lines_removed: 3,
            footer_kind: 2,
            footer_label: b"1 file changed".to_vec(),
            footer_duration: b"4 s".to_vec(),
            ..Default::default()
        }],
    });
    publish_frame(
        &mut model,
        &mut chrome,
        3,
        &frappe.roles,
        vec![
            Command::GuiAgentChat(GuiAgentChat {
                sections: vec![
                    AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 0,
                    }),
                    AgentChatSection::PaneTarget(pane_target.clone()),
                    AgentChatSection::ReplyChrome(GuiAgentChatReplyChrome {
                        session_started_at_unix_ms: session_started_ms,
                        review_key: Vec::new(),
                    }),
                ],
            }),
            tool_only_details,
            Command::GuiAgentTranscript(Transcript {
                epoch: 12,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: vec![messages[0].clone(), messages[1].clone()],
            }),
        ],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);

    let no_key_footer: gtk::Box = find_descendant(&widget, |b: &gtk::Box| {
        b.has_css_class("minga-agent-reply-footer")
    })
    .expect("tool-only reply footer chip without review key");
    assert!(
        find_descendant(no_key_footer.upcast_ref(), |l: &gtk::Label| {
            l.text() == "4 s"
        })
        .is_some(),
        "tool-only reply footer must preserve duration from the rail entry"
    );
    assert!(
        find_descendant(no_key_footer.upcast_ref(), |l: &gtk::Label| {
            l.has_css_class("minga-agent-reply-review-key")
        })
        .is_none(),
        "empty reply_review_key must omit the shortcut label"
    );
    let no_key_btn: gtk::Button = find_descendant(no_key_footer.upcast_ref(), |b: &gtk::Button| {
        b.has_css_class("minga-agent-reply-review-btn")
    })
    .expect("review button remains clickable without shortcut key");
    assert!(no_key_btn.is_sensitive());
    sent.borrow_mut().clear();
    no_key_btn.emit_clicked();
    assert_eq!(
        sent.borrow().as_slice(),
        &[Outbound::GuiAction(GuiAction::ExecuteCommand {
            name: expected_review_cmd,
        })],
        "tool-only reply footer click must emit task_review_open:<window>:<generation>"
    );

    // AC3: Verify live 1-second timer actually ticks when animations are enabled and stops cleanly on teardown.
    settings.set_gtk_enable_animations(true);
    chat_impl.set_reference_now_unix_ms(None);
    let live_start = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .expect("wall clock")
        .as_millis() as u64
        - 2_000;
    let live_details = Command::GuiAgentTranscriptDetails(GuiAgentTranscriptDetails {
        epoch: 11,
        entries: vec![AgentTranscriptEntryDetails {
            id: 3,
            started_at_unix_ms: live_start,
            stop_key: "\u{2325}.".as_bytes().to_vec(),
            ..Default::default()
        }],
    });
    publish_frame(
        &mut model,
        &mut chrome,
        4,
        &frappe.roles,
        vec![
            Command::GuiAgentChat(GuiAgentChat {
                sections: vec![
                    AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 2,
                    }),
                    AgentChatSection::StopTarget(StopTarget {
                        session_id: b"sess-1".to_vec(),
                        request_id: b"req-1".to_vec(),
                    }),
                    AgentChatSection::StopKeyHint(GuiAgentChatStopKeyHint {
                        key: "\u{2325}.".as_bytes().to_vec(),
                    }),
                ],
            }),
            live_details,
            Command::GuiAgentTranscript(Transcript {
                epoch: 11,
                truncated: false,
                update: TranscriptUpdate::FullReplace,
                messages: vec![messages[2].clone()],
            }),
        ],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);
    let elapsed_lbl: gtk::Label = find_descendant(&widget, |l: &gtk::Label| {
        l.has_css_class("minga-agent-tool-elapsed")
    })
    .expect("live elapsed label on running tool");
    let before = elapsed_lbl.text().to_string();
    let ctx = glib::MainContext::default();
    let deadline = Instant::now() + Duration::from_secs(3);
    while elapsed_lbl.text() == before && Instant::now() < deadline {
        ctx.iteration(false);
        std::thread::sleep(Duration::from_millis(25));
    }
    assert_ne!(
        elapsed_lbl.text().to_string(),
        before,
        "live 1-second GLib timer must advance elapsed seconds while running"
    );

    // Turning the step Done removes the running widget and tears down its GLib timer cleanly.
    let done_msg = TranscriptMessage {
        id: 3,
        body: MessageBody::ToolCall(ToolCall {
            header: ToolCallHeader {
                status: ToolStatus::Complete,
                error: false,
                collapsed: true,
                duration_ms: 3_100,
                name: b"shell".to_vec(),
                summary: b"cargo test -p minga-gtk".to_vec(),
                state: 6,
                step: b"Ran `cargo test -p minga-gtk`".to_vec(),
            },
            result: Vec::new(),
            footer: ToolCallFooter {
                auto_approved: AutoApproval::No,
                preview_kind: PreviewKind::Command,
                preview_lines: Vec::new(),
            },
        }),
    };
    publish_frame(
        &mut model,
        &mut chrome,
        5,
        &frappe.roles,
        vec![Command::GuiAgentTranscript(Transcript {
            epoch: 11,
            truncated: false,
            update: TranscriptUpdate::FullReplace,
            messages: vec![done_msg],
        })],
    );
    agent_surface.present(Presented {
        committed: model.committed(),
        chrome: &chrome,
    });
    settle(&window);
    assert!(
        find_descendant(&widget, |l: &gtk::Label| {
            l.has_css_class("minga-agent-tool-elapsed")
        })
        .is_none(),
        "finished tool step must drop the live elapsed timer label"
    );

    // ── Turn number metadata stays hidden at rest and appears in hover/focus/a11y ──
    {
        let t1: u64 = 1_766_260_800_000;
        let t2: u64 = t1 + 120_000;
        publish_frame(
            &mut model,
            &mut chrome,
            6,
            &frappe.roles,
            vec![
                Command::GuiAgentTranscriptDetails(GuiAgentTranscriptDetails {
                    epoch: 12,
                    entries: vec![
                        AgentTranscriptEntryDetails {
                            id: 801,
                            occurred_at_unix_ms: t1,
                            turn_number: 1,
                            ..AgentTranscriptEntryDetails::default()
                        },
                        AgentTranscriptEntryDetails {
                            id: 802,
                            occurred_at_unix_ms: t1 + 2_000,
                            turn_number: 0,
                            ..AgentTranscriptEntryDetails::default()
                        },
                        AgentTranscriptEntryDetails {
                            id: 803,
                            occurred_at_unix_ms: t2,
                            turn_number: 2,
                            ..AgentTranscriptEntryDetails::default()
                        },
                    ],
                }),
                Command::GuiAgentTranscript(Transcript {
                    epoch: 12,
                    truncated: false,
                    update: TranscriptUpdate::FullReplace,
                    messages: vec![
                        TranscriptMessage {
                            id: 801,
                            body: MessageBody::User {
                                text: b"Refactor the retry loop".to_vec(),
                            },
                        },
                        TranscriptMessage {
                            id: 802,
                            body: MessageBody::Assistant {
                                text: b"Updated backoff in lib/retry.ex.".to_vec(),
                            },
                        },
                        TranscriptMessage {
                            id: 803,
                            body: MessageBody::User {
                                text: b"Add a focused test for timeouts".to_vec(),
                            },
                        },
                    ],
                }),
                Command::GuiAgentChat(GuiAgentChat {
                    sections: vec![
                        AgentChatSection::Header(GuiAgentChatHeader {
                            visible: 1,
                            status: 0,
                        }),
                        AgentChatSection::TranscriptFocus(GuiAgentChatTranscriptFocus {
                            focused_entry_id: 0,
                            focused_block_index: u32::MAX,
                            rail_toggle_entry_id: 0,
                            rail_toggle_gen: 0,
                            scroll_cmd: 0,
                            scroll_gen: 0,
                        }),
                    ],
                }),
            ],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        let mut all_boxes = Vec::new();
        collect_descendants::<gtk::Box>(widget.upcast_ref(), &mut all_boxes);
        let you_turns: Vec<gtk::Box> = all_boxes
            .into_iter()
            .filter(|b| b.css_classes().iter().any(|c| c == "minga-agent-turn-you"))
            .collect();
        assert_eq!(you_turns.len(), 2);
        let second_overlay = you_turns[1].parent().expect("second user overlay");
        let second_pill: gtk::Label = find_descendant(&second_overlay, |l: &gtk::Label| {
            l.css_classes()
                .iter()
                .any(|c| c == "minga-agent-hover-meta")
        })
        .expect("second user hover pill");
        assert!(
            !second_pill.is_visible(),
            "Turn 2 hover pill must remain hidden at rest"
        );
        assert!(
            second_pill.label().starts_with("Turn 2 \u{00b7} "),
            "expected Turn 2 metadata pill, got {:?}",
            second_pill.label()
        );

        // Keyboard-focus user prompt 803 so Turn 2 metadata appears in the focus strip.
        publish_frame(
            &mut model,
            &mut chrome,
            7,
            &frappe.roles,
            vec![Command::GuiAgentChat(GuiAgentChat {
                sections: vec![
                    AgentChatSection::Header(GuiAgentChatHeader {
                        visible: 1,
                        status: 0,
                    }),
                    AgentChatSection::TranscriptFocus(GuiAgentChatTranscriptFocus {
                        focused_entry_id: 803,
                        focused_block_index: u32::MAX,
                        rail_toggle_entry_id: 0,
                        rail_toggle_gen: 0,
                        scroll_cmd: 0,
                        scroll_gen: 0,
                    }),
                ],
            })],
        );
        agent_surface.present(Presented {
            committed: model.committed(),
            chrome: &chrome,
        });
        settle(&window);

        let focus_strip: gtk::Box = find_descendant(you_turns[1].upcast_ref(), |b: &gtk::Box| {
            b.css_classes()
                .iter()
                .any(|c| c == "minga-agent-focus-meta")
        })
        .expect("second user focus strip");
        assert!(focus_strip.is_visible());
        assert!(
            find_descendant(focus_strip.upcast_ref(), |l: &gtk::Label| {
                l.text().starts_with("Turn 2 \u{00b7} ")
            })
            .is_some(),
            "focused user prompt must show Turn 2 metadata"
        );

        if let Some(dir) = std::env::var_os(CAPTURE_ENV).map(PathBuf::from) {
            let themes = bundled_themes().expect("bundled themes load");
            let astrodark = themes.iter().find(|t| t.id == "astrodark").unwrap();
            let latte = themes.iter().find(|t| t.id == "catppuccin_latte").unwrap();
            for (theme_name, theme) in [
                ("astrodark", astrodark),
                ("catppuccin_frappe", frappe),
                ("catppuccin_latte", latte),
            ] {
                sheet.set_roles(&theme.roles);
                agent_surface.set_theme(theme.roles.clone(), EditorTheme::from_roles(&theme.roles));
                window.set_default_size(900, 520);
                settle(&window);
                let normal_png = render_png(&window, widget.upcast_ref(), 900, 520);
                maybe_save(
                    Some(dir.as_path()),
                    &format!("6757-turn-focus-{theme_name}-normal.png"),
                    &normal_png,
                );
                window.set_default_size(380, 520);
                settle(&window);
                let narrow_png = render_png(&window, widget.upcast_ref(), 380, 520);
                maybe_save(
                    Some(dir.as_path()),
                    &format!("6757-turn-focus-{theme_name}-narrow.png"),
                    &narrow_png,
                );
            }
            window.set_default_size(900, 720);
        }
    }

    settings.set_gtk_enable_animations(prev_anim);
    window.destroy();
    drop(elapsed_lbl);
    drop(widget);
    drop(agent_surface);
    while ctx.iteration(false) {}
}
