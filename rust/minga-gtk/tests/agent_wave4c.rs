//! Renders and exercises Wave 4C surfaces (`AgentQueue`, `AgentHelp`, `SubagentPeek`) inside
//! a real GTK4 window on a private Xvfb server with Cairo.
//!
//! Covers:
//! - Dashed Outbox Queue (`#5583`): collapsed capsule + stepped 5 px dashed peek layer, expanded
//!   draft cards (selected solid accent + 10% tint + `Send` pill vs unselected dashed), code-like
//!   previews, `more_lines`, attachment chips, header hints, removed strikethrough strips +
//!   `PutBackAfter`/`PutBackBefore`, and dashed empty-state card.
//! - Agent Help Sheet (`GuiAgentHelp`): binding groups, monospaced keys, scrollable body, close
//!   action (`agent_dismiss_help`), Orca labels, and `:backdrop` dimming.
//! - Subagent Peek (`GuiSubagentPeek` + `SubagentPeekTranscript`): split positioning via
//!   `peek_rect`, parent subagent activity progress + click (`Started`), sibling strip + counter,
//!   `StateMark` paused under Reduce Motion, `Brief`, embedded `TranscriptView`, `Result`, draft
//!   composer + `Compose`/`Submit`/`InsertText`/`Close`/`Inspect`, Orca labels, and `:backdrop`.
//! - All 3 bundled themes (`catppuccin_frappe`, `catppuccin_latte`, `astrodark`).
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
use minga_gtk::editor::{CellMetrics, EditorTheme, FontSpec, GridSize};
use minga_gtk::shell::chrome::Chrome;
use minga_gtk::shell::composition::Ime;
use minga_gtk::shell::intents::IntentSink;
use minga_gtk::shell::keys::Commit;
use minga_gtk::style::{self, RoleColors, Stylesheet, bundled_themes};
use minga_gtk::surface::agent::{self, AgentSurface, SURFACE_ID_AGENT_CHAT_CONTENT};
use minga_gtk::surface::{Presented, Surface, SurfaceKind};
use minga_model::design_tokens::ColorRole;
use minga_model::{Frame, FrameEnd, Model};
use minga_reference::build::theme_slots;
use minga_reference::frame::Frame as ReferenceFrame;
use minga_wire::Command;
use minga_wire::generated::enums::AgentQueueAction as WireQueueAction;
use minga_wire::generated::messages::{
    AgentQueueAttachment, AgentQueueHint, AgentQueueRow, EmptyList, EmptyListAction,
    GuiAgentChatConversationTitle, GuiAgentChatHeader, GuiAgentChatPaneLabel,
    GuiAgentChatPromptPresentation, GuiAgentQueue, GuiFocusOwner, GuiSubagentPeek,
    GuiSurfaceLayout, Rect, SubagentPeekPane, SubagentPeekSibling, SubagentPeekStep,
    SurfacePlacement,
};
use minga_wire::hand::agent_conversation::{
    AutoApproval, MarkdownBlock, MarkdownContent, MessageBody, PreviewKind, StyledLine, StyledRun,
    ToolCall, ToolCallFooter, ToolCallHeader, ToolStatus, Transcript, TranscriptMessage,
    TranscriptUpdate,
};
use minga_wire::hand::gui_agent_chat::{AgentChatSection, ChatPrompt, GuiAgentChat, StopTarget};
use minga_wire::hand::gui_agent_help::{GuiAgentHelp, HelpBinding, HelpGroup};
use minga_wire::hand::gui_theme::GuiTheme;
use minga_wire::outbound::{AgentQueueAction, GuiAction, Outbound, QueueRow, SubagentPeekAction};

const CHILD: &str = "MINGA_WAVE4C_CHILD";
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
        "agent_wave4c test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test agent_wave4c ... ok");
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

fn take_non_fit_actions(sent: &RefCell<Vec<Outbound>>) -> Vec<Outbound> {
    sent.borrow_mut()
        .drain(..)
        .filter(|m| !matches!(m, Outbound::GuiAction(GuiAction::AgentPromptFit { .. })))
        .collect()
}

fn has_css_class(widget: &impl IsA<gtk::Widget>, class: &str) -> bool {
    widget.css_classes().iter().any(|c| c == class)
}

fn theme_command(roles: &RoleColors) -> Command {
    let mut by_slot: std::collections::BTreeMap<u8, (u8, u8, u8)> = ColorRole::ALL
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
    for slot in theme_slots(1) {
        by_slot
            .entry(slot.slot_id)
            .or_insert((slot.r, slot.g, slot.b));
    }
    let slots = by_slot
        .into_iter()
        .map(|(slot_id, (r, g, b))| minga_wire::hand::gui_theme::ThemeSlot { slot_id, r, g, b })
        .collect();
    Command::GuiTheme(GuiTheme { slots })
}

fn apply_theme(sheet: &Stylesheet, chat: &AgentSurface, peek: &AgentSurface, roles: &RoleColors) {
    sheet.set_roles(roles);
    let slots = GuiTheme {
        slots: ColorRole::ALL
            .iter()
            .map(|r| {
                let rgb = roles.get(*r);
                minga_wire::hand::gui_theme::ThemeSlot {
                    slot_id: r.slot(),
                    r: rgb.0,
                    g: rgb.1,
                    b: rgb.2,
                }
            })
            .collect(),
    };
    let ed_theme = EditorTheme::from_gui_theme(roles, &slots);
    chat.set_theme(roles.clone(), ed_theme.clone());
    peek.set_theme(roles.clone(), ed_theme);
}

fn publish_frame(
    model: &mut Model,
    chrome: &mut Chrome,
    seq: u32,
    roles: &RoleColors,
    mut commands: Vec<Command>,
) {
    commands.insert(0, theme_command(roles));
    let rf = ReferenceFrame::committed(1, seq, if seq == 1 { 0 } else { seq - 1 }, commands);
    let minga_reference::FrameEnd::Commit(commit) = rf.end() else {
        unreachable!()
    };
    let frame = Frame {
        begin: rf.begin(),
        commands: rf.commands(),
        end: FrameEnd::Commit(commit),
    };
    let (_, staged) = model.apply_staged(&frame, |next, frame| chrome.stage(next, frame));
    *chrome = staged.expect("frame staged").chrome;
}

fn active_chat_cmd(focused: bool) -> Command {
    Command::GuiAgentChat(GuiAgentChat {
        sections: vec![
            AgentChatSection::Header(GuiAgentChatHeader {
                visible: 1,
                status: 1, // thinking (active turn)
            }),
            AgentChatSection::ConversationTitle(GuiAgentChatConversationTitle {
                title: b"Review the marketing site for unfair claims".to_vec(),
            }),
            AgentChatSection::InputFocused(focused),
            AgentChatSection::Prompt(ChatPrompt {
                prompt: Vec::new(),
                line_count: 1,
                cursor_line: 0,
                cursor_col: 0,
                vim_mode: u8::from(focused),
                visible_rows: 1,
            }),
            AgentChatSection::PromptPresentation(GuiAgentChatPromptPresentation { generation: 1 }),
            AgentChatSection::StopTarget(StopTarget {
                session_id: b"sess-1".to_vec(),
                request_id: b"req-1".to_vec(),
            }),
        ],
    })
}

fn parent_transcript_cmd(with_started_step: bool) -> Command {
    let mut messages = vec![
        TranscriptMessage {
            id: 1,
            body: MessageBody::User {
                text: b"Read the five site pages as a skeptical senior engineer coming from Hacker News.".to_vec(),
            },
        },
        TranscriptMessage {
            id: 2,
            body: MessageBody::Assistant {
                text: b"I will split this four ways: facts, fairness, jargon, and how skeptics react to change.".to_vec(),
            },
        },
    ];
    if with_started_step {
        messages.push(TranscriptMessage {
            id: 42,
            body: MessageBody::ToolCall(ToolCall {
                header: ToolCallHeader {
                    status: ToolStatus::Complete,
                    error: false,
                    collapsed: true,
                    duration_ms: 30,
                    name: b"task".to_vec(),
                    summary: Vec::new(),
                    state: 6,
                    step: b"Delegated 4 subagents".to_vec(),
                },
                result: Vec::new(),
                footer: ToolCallFooter {
                    auto_approved: AutoApproval::No,
                    preview_kind: PreviewKind::Args,
                    preview_lines: Vec::new(),
                },
            }),
        });
    }
    Command::GuiAgentTranscript(Transcript {
        epoch: 1,
        truncated: false,
        update: TranscriptUpdate::FullReplace,
        messages,
    })
}

struct QueueRowSpec<'a> {
    id: u64,
    revision: u64,
    label: &'a str,
    preview: &'a str,
    attachment_count: u16,
    more_lines: u16,
    send_now: u8,
    attachments: &'a [&'a str],
}

fn queue_row(spec: QueueRowSpec<'_>) -> AgentQueueRow {
    AgentQueueRow {
        id: spec.id,
        revision: spec.revision,
        kind: 0,
        label: spec.label.as_bytes().to_vec(),
        preview: spec.preview.as_bytes().to_vec(),
        attachment_count: spec.attachment_count,
        more_lines: spec.more_lines,
        send_now: spec.send_now,
        attachments: spec
            .attachments
            .iter()
            .map(|a| AgentQueueAttachment {
                label: a.as_bytes().to_vec(),
            })
            .collect(),
    }
}

fn collapsed_queue_cmd() -> Command {
    Command::GuiAgentQueue(GuiAgentQueue {
        visible: 1,
        focused: 0,
        workspace_id: 7,
        record_id: b"conv-main".to_vec(),
        title: b"Queued".to_vec(),
        summary: b"3 waiting".to_vec(),
        removed_note: Vec::new(),
        selected_id: 0,
        hints: Vec::new(),
        pending: vec![
            queue_row(QueueRowSpec {
                id: 101,
                revision: 1,
                label: "#1",
                preview: "Check the retry backoff\n  and update tests",
                attachment_count: 2,
                more_lines: 0,
                send_now: 1,
                attachments: &["retry.ex", "retry_test.exs"],
            }),
            queue_row(QueueRowSpec {
                id: 102,
                revision: 2,
                label: "#2",
                preview: "Verify light theme contrast",
                attachment_count: 0,
                more_lines: 0,
                send_now: 1,
                attachments: &[],
            }),
            queue_row(QueueRowSpec {
                id: 103,
                revision: 3,
                label: "#3",
                preview: "Summarize changes",
                attachment_count: 0,
                more_lines: 0,
                send_now: 0,
                attachments: &[],
            }),
        ],
        removed: Vec::new(),
        empty: EmptyList::default(),
    })
}

fn expanded_queue_cmd() -> Command {
    Command::GuiAgentQueue(GuiAgentQueue {
        visible: 1,
        focused: 1,
        workspace_id: 7,
        record_id: b"conv-main".to_vec(),
        title: b"Queued".to_vec(),
        summary: b"2 waiting".to_vec(),
        removed_note: b"Removed, not sent.".to_vec(),
        selected_id: 101,
        hints: vec![
            AgentQueueHint {
                action: WireQueueAction::SendNow,
                key: b"s".to_vec(),
                label: b"send now".to_vec(),
            },
            AgentQueueHint {
                action: WireQueueAction::Edit,
                key: b"\xe2\x86\xa9".to_vec(),
                label: b"edit".to_vec(),
            },
            AgentQueueHint {
                action: WireQueueAction::Remove,
                key: b"dd".to_vec(),
                label: b"remove".to_vec(),
            },
            AgentQueueHint {
                action: WireQueueAction::PasteAfter,
                key: b"p".to_vec(),
                label: b"put back after".to_vec(),
            },
            AgentQueueHint {
                action: WireQueueAction::PasteBefore,
                key: b"P".to_vec(),
                label: b"put back before".to_vec(),
            },
            AgentQueueHint {
                action: WireQueueAction::Close,
                key: b"q".to_vec(),
                label: b"close".to_vec(),
            },
        ],
        pending: vec![
            queue_row(QueueRowSpec {
                id: 101,
                revision: 11,
                label: "#1",
                preview: "Check the retry backoff and update docs",
                attachment_count: 2,
                more_lines: 3,
                send_now: 1,
                attachments: &["retry.ex", "retry_test.exs"],
            }),
            queue_row(QueueRowSpec {
                id: 102,
                revision: 12,
                label: "#2",
                preview: "  def delay(attempt) do\n    min(100 * Integer.pow(2, attempt), 30_000)\n  end",
                attachment_count: 0,
                more_lines: 0,
                send_now: 1,
                attachments: &[],
            }),
        ],
        removed: vec![queue_row(QueueRowSpec {
            id: 99,
            revision: 5,
            label: "#1",
            preview: "Old canceled draft that should show strikethrough",
            attachment_count: 0,
            more_lines: 0,
            send_now: 0,
            attachments: &[],
        })],
        empty: EmptyList::default(),
    })
}

fn empty_queue_cmd() -> Command {
    Command::GuiAgentQueue(GuiAgentQueue {
        visible: 1,
        focused: 1,
        workspace_id: 7,
        record_id: b"conv-main".to_vec(),
        title: b"Nothing queued".to_vec(),
        summary: b"0 waiting".to_vec(),
        removed_note: b"Removed, not sent.".to_vec(),
        selected_id: 0,
        hints: vec![
            AgentQueueHint {
                action: WireQueueAction::PasteAfter,
                key: b"p".to_vec(),
                label: b"put back".to_vec(),
            },
            AgentQueueHint {
                action: WireQueueAction::Close,
                key: b"q".to_vec(),
                label: b"close".to_vec(),
            },
        ],
        pending: Vec::new(),
        removed: vec![queue_row(QueueRowSpec {
            id: 99,
            revision: 5,
            label: "#1",
            preview: "Old canceled draft",
            attachment_count: 0,
            more_lines: 0,
            send_now: 0,
            attachments: &[],
        })],
        empty: EmptyList {
            glyph: "\u{25cb}".as_bytes().to_vec(),
            title: b"Nothing queued".to_vec(),
            why: b"Messages you queue while Minga works appear here.".to_vec(),
            selected: 0,
            actions: vec![EmptyListAction {
                id: b"queue_return_to_composer".to_vec(),
                key: b"q".to_vec(),
                label: b"Return to composer".to_vec(),
            }],
        },
    })
}

fn help_cmd() -> Command {
    Command::GuiAgentHelp(GuiAgentHelp::Visible(vec![
        HelpGroup {
            title: b"Conversation".to_vec(),
            bindings: vec![
                HelpBinding {
                    key: b"Return".to_vec(),
                    description: b"Send message or queue while Minga works".to_vec(),
                },
                HelpBinding {
                    key: b"C-Return".to_vec(),
                    description: b"Send draft now, interrupting after current step".to_vec(),
                },
                HelpBinding {
                    key: b"Tab".to_vec(),
                    description: b"Switch focus between transcript and composer".to_vec(),
                },
                HelpBinding {
                    key: b"?".to_vec(),
                    description: b"Show or hide Agent keyboard shortcuts".to_vec(),
                },
            ],
        },
        HelpGroup {
            title: b"Queue".to_vec(),
            bindings: vec![
                HelpBinding {
                    key: b"s".to_vec(),
                    description: b"Send selected queued draft now".to_vec(),
                },
                HelpBinding {
                    key: b"dd".to_vec(),
                    description: b"Remove selected draft without sending".to_vec(),
                },
                HelpBinding {
                    key: b"p / P".to_vec(),
                    description: b"Put newest removed draft back after or before selection"
                        .to_vec(),
                },
                HelpBinding {
                    key: b"q".to_vec(),
                    description: b"Return focus to composer".to_vec(),
                },
            ],
        },
        HelpGroup {
            title: b"Subagent Peek".to_vec(),
            bindings: vec![
                HelpBinding {
                    key: b"]] / [[".to_vec(),
                    description: b"Step to next or previous sibling subagent".to_vec(),
                },
                HelpBinding {
                    key: b"za".to_vec(),
                    description: b"Fold or unfold the parent task brief".to_vec(),
                },
                HelpBinding {
                    key: b"i".to_vec(),
                    description: b"Message the displayed subagent".to_vec(),
                },
                HelpBinding {
                    key: b"q".to_vec(),
                    description: b"Close subagent peek and return to parent".to_vec(),
                },
            ],
        },
    ]))
}

struct PeekSpec<'a> {
    focused: bool,
    editing: bool,
    brief_open: bool,
    has_result: bool,
    prompt: &'a str,
    cursor_row: u32,
    cursor_column: u32,
    notice: &'a str,
}

fn peek_cmd(spec: PeekSpec<'_>) -> Command {
    let flags = u8::from(spec.focused)
        | (u8::from(spec.editing) << 1)
        | (u8::from(spec.brief_open) << 2)
        | (u8::from(spec.has_result) << 4);
    Command::GuiSubagentPeek(GuiSubagentPeek {
        parent_window_id: 1,
        steps: vec![SubagentPeekStep {
            entry_id: 42,
            token: b"roaster-3".to_vec(),
            label: b"4 subagents".to_vec(),
            report: "Working · 1 of 4 reports in".as_bytes().to_vec(),
        }],
        panes: vec![SubagentPeekPane {
            window_id: 2,
            parent_rect: Rect {
                row: 1,
                col: 0,
                width: 75,
                height: 37,
            },
            peek_rect: Rect {
                row: 0,
                col: 75,
                width: 75,
                height: 38,
            },
            token: b"roaster-3".to_vec(),
            parent: b"Review the marketing site".to_vec(),
            title: b"Editorial and Jargon Roaster".to_vec(),
            state: 6, // Done
            elapsed: b"3m".to_vec(),
            index: 3,
            siblings: vec![
                SubagentPeekSibling {
                    token: b"fact-1".to_vec(),
                    title: b"Fact-Check Auditor".to_vec(),
                    state: 2, // Working
                },
                SubagentPeekSibling {
                    token: b"fair-2".to_vec(),
                    title: b"Competitive Fairness Critic".to_vec(),
                    state: 2, // Working
                },
                SubagentPeekSibling {
                    token: b"roaster-3".to_vec(),
                    title: b"Editorial and Jargon Roaster".to_vec(),
                    state: 6, // Done
                },
                SubagentPeekSibling {
                    token: b"skeptic-4".to_vec(),
                    title: b"Driving Technical Change Skeptics".to_vec(),
                    state: 2, // Working
                },
            ],
            brief: b"Original setup and shared context: Review all five site pages.".to_vec(),
            result: if spec.has_result {
                b"1. \"BEAM-powered\" appears six times before it is explained. Lead with what it does for the reader.\n2. \"Supervision tree\" on the home page is jargon for a Hacker News reader. Move it below the fold.\n3. The VS Code comparison calls it \"bloated\". Show startup numbers instead.".to_vec()
            } else {
                Vec::new()
            },
            prompt: spec.prompt.as_bytes().to_vec(),
            cursor_row: spec.cursor_row,
            cursor_column: spec.cursor_column,
            flags,
            notice: spec.notice.as_bytes().to_vec(),
        }],
    })
}

fn peek_transcript_cmd() -> Command {
    Command::GuiSubagentPeekTranscript(Transcript {
        epoch: 1,
        truncated: false,
        update: TranscriptUpdate::FullReplace,
        messages: vec![
            TranscriptMessage {
                id: 1,
                body: MessageBody::User {
                    text: b"Original setup and shared context: Review all five site pages.".to_vec(),
                },
            },
            TranscriptMessage {
                id: 2,
                body: MessageBody::ToolCall(ToolCall {
                    header: ToolCallHeader {
                        status: ToolStatus::Complete,
                        error: false,
                        collapsed: true,
                        duration_ms: 420,
                        name: b"read_file".to_vec(),
                        summary: b"index, guides, compare, pricing, about".to_vec(),
                        state: 6,
                        step: b"Read index, guides, compare, pricing and about".to_vec(),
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
                body: MessageBody::AssistantMarkdown {
                    blocks: vec![MarkdownBlock {
                        block_id: 1,
                        flags: 1,
                        content: MarkdownContent::Paragraph {
                            lines: vec![StyledLine {
                                runs: vec![StyledRun {
                                    text: b"Flagged 14 phrases that only make sense to Elixir insiders."
                                        .to_vec(),
                                    flags: 0,
                                    fg: 0,
                                    bg: 0,
                                    url: None,
                                }],
                            }],
                        },
                    }],
                },
            },
        ],
    })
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

    // Verify AgentHelp stacks above SubagentPeek and AgentChat in agent::KINDS.
    let chat_pos = agent::KINDS
        .iter()
        .position(|k| *k == SurfaceKind::AgentChat)
        .expect("AgentChat in KINDS");
    let peek_pos = agent::KINDS
        .iter()
        .position(|k| *k == SurfaceKind::SubagentPeek)
        .expect("SubagentPeek in KINDS");
    let help_pos = agent::KINDS
        .iter()
        .position(|k| *k == SurfaceKind::AgentHelp)
        .expect("AgentHelp in KINDS");
    assert!(chat_pos < peek_pos && peek_pos < help_pos);

    let cell_metrics =
        CellMetrics::measure(&gtk::Window::new().pango_context(), &FontSpec::default());
    let grid = GridSize {
        rows: 38,
        cols: 150,
    };

    let container = gtk::Overlay::new();
    container.add_css_class("minga-surface");
    let bg = gtk::Box::builder().hexpand(true).vexpand(true).build();
    container.set_child(Some(&bg));

    let mut surfaces: Vec<AgentSurface> = Vec::with_capacity(agent::KINDS.len());
    for kind in agent::KINDS {
        let surface = AgentSurface::new(kind, sink.clone());
        surface.set_pane_metrics(cell_metrics, Some(grid));
        let widget = surface.widget();
        widget.set_halign(gtk::Align::Fill);
        widget.set_valign(gtk::Align::Fill);
        container.add_overlay(&widget);
        surfaces.push(surface);
    }

    let chat_surface = surfaces[chat_pos].clone();
    let peek_surface = surfaces[peek_pos].clone();
    let help_surface = surfaces[help_pos].clone();
    assert_eq!(chat_surface.kind(), SurfaceKind::AgentChat);
    assert_eq!(help_surface.kind(), SurfaceKind::AgentHelp);
    assert_eq!(peek_surface.kind(), SurfaceKind::SubagentPeek);

    let chat_impl = chat_surface.as_chat().expect("chat surface");
    let help_impl = help_surface.as_help().expect("help surface");
    let peek_impl = peek_surface.as_subagent_peek().expect("peek surface");

    let win_w = 1200;
    let win_h = 760;
    let window = gtk::Window::new();
    window.set_decorated(false);
    window.set_default_size(win_w, win_h);
    window.set_child(Some(&container));
    window.present();
    settle(&window);

    let mut model = Model::new();
    let mut chrome = Chrome::default();
    let present_all = |model: &Model, chrome: &Chrome| {
        let presented = Presented {
            committed: model.committed(),
            chrome,
        };
        chat_surface.present(presented);
        peek_surface.present(presented);
        help_surface.present(presented);
    };

    // ── 1. Collapsed Dashed Outbox Queue + Stepped Peek Layer across all 3 themes ──────────
    publish_frame(
        &mut model,
        &mut chrome,
        1,
        &frappe.roles,
        vec![
            active_chat_cmd(true),
            parent_transcript_cmd(false),
            collapsed_queue_cmd(),
        ],
    );
    apply_theme(&sheet, &chat_surface, &peek_surface, &frappe.roles);
    present_all(&model, &chrome);

    assert!(chat_impl.queue_slot().is_visible());
    let q_widget = chat_impl.queue().widget();
    assert!(
        find_descendant::<gtk::Box>(&q_widget, |b| has_css_class(
            b,
            "minga-agent-queue-collapsed"
        ))
        .is_some(),
        "collapsed dashed capsule should render when unfocused"
    );
    let peek_edge =
        find_descendant::<gtk::Widget>(&q_widget, |w| has_css_class(w, "minga-agent-queue-peek"))
            .expect("stepped 7 px dashed peek layer should render for >1 queued items");
    assert_eq!(peek_edge.height_request(), 7);
    assert!(
        find_descendant::<gtk::Label>(&q_widget, |l| l.text() == "+2 queued").is_some(),
        "+2 queued pill should render"
    );
    assert!(
        find_descendant::<gtk::Label>(&q_widget, |l| l.text() == "2").is_some(),
        "attachment count pill should render"
    );

    // Click collapsed strip -> Select
    let strip_btn = find_descendant::<gtk::Button>(&q_widget, |b| {
        has_css_class(b, "minga-agent-queue-strip-btn")
    })
    .expect("collapsed strip button");
    assert_eq!(strip_btn.accessible_role(), gtk::AccessibleRole::Button);
    assert_eq!(
        strip_btn.tooltip_text().as_deref(),
        Some("Expands the queued drafts")
    );
    strip_btn.emit_clicked();

    let send_btn = find_descendant::<gtk::Button>(&q_widget, |b| {
        has_css_class(b, "minga-agent-queue-send-pill")
    })
    .expect("collapsed SendNow button");
    send_btn.emit_clicked();

    let edit_btn = find_descendant::<gtk::Button>(&q_widget, |b| {
        b.tooltip_text().as_deref() == Some("Edit in the composer")
    })
    .expect("collapsed Edit button");
    edit_btn.emit_clicked();

    let remove_btn = find_descendant::<gtk::Button>(&q_widget, |b| {
        b.tooltip_text().as_deref() == Some("Remove, not sent")
    })
    .expect("collapsed Remove button");
    remove_btn.emit_clicked();

    assert_eq!(
        take_non_fit_actions(&sent),
        vec![
            Outbound::GuiAction(GuiAction::AgentQueueAction(AgentQueueAction::Select {
                workspace_id: 7,
                record_id: b"conv-main".to_vec(),
                row: QueueRow {
                    id: 101,
                    revision: 1
                },
            })),
            Outbound::GuiAction(GuiAction::AgentQueueAction(AgentQueueAction::SendNow {
                workspace_id: 7,
                record_id: b"conv-main".to_vec(),
                row: QueueRow {
                    id: 101,
                    revision: 1
                },
            })),
            Outbound::GuiAction(GuiAction::AgentQueueAction(AgentQueueAction::Edit {
                workspace_id: 7,
                record_id: b"conv-main".to_vec(),
                row: QueueRow {
                    id: 101,
                    revision: 1
                },
            })),
            Outbound::GuiAction(GuiAction::AgentQueueAction(AgentQueueAction::Remove {
                workspace_id: 7,
                record_id: b"conv-main".to_vec(),
                row: QueueRow {
                    id: 101,
                    revision: 1
                },
            })),
        ]
    );

    let png = render_png(&window, container.upcast_ref(), win_w, win_h);
    maybe_save(
        capture_dir.as_deref(),
        "wave4c-queue-collapsed-frappe.png",
        &png,
    );

    for (name, theme) in [("latte", latte), ("astrodark", astrodark)] {
        publish_frame(
            &mut model,
            &mut chrome,
            if name == "latte" { 2 } else { 3 },
            &theme.roles,
            vec![],
        );
        apply_theme(&sheet, &chat_surface, &peek_surface, &theme.roles);
        present_all(&model, &chrome);
        let theme_png = render_png(&window, container.upcast_ref(), win_w, win_h);
        assert_ne!(theme_png, png, "{name} theme must recolour collapsed queue");
        maybe_save(
            capture_dir.as_deref(),
            &format!("wave4c-queue-collapsed-{name}.png"),
            &theme_png,
        );
    }

    // ── 2. Expanded Queue Cards + Send Pill + Code Preview + Removed + Empty Card ───────────
    publish_frame(
        &mut model,
        &mut chrome,
        4,
        &frappe.roles,
        vec![expanded_queue_cmd()],
    );
    apply_theme(&sheet, &chat_surface, &peek_surface, &frappe.roles);
    present_all(&model, &chrome);

    assert!(
        find_descendant::<gtk::Box>(&q_widget, |b| has_css_class(
            b,
            "minga-agent-queue-expanded"
        ))
        .is_some()
    );
    assert!(
        find_descendant::<gtk::Box>(&q_widget, |b| has_css_class(
            b,
            "minga-agent-queue-card-selected"
        ))
        .is_some()
    );
    assert!(
        find_descendant::<gtk::Label>(&q_widget, |l| l.text() == "+3 more lines").is_some(),
        "more_lines indicator should render"
    );
    assert!(
        find_descendant::<gtk::Label>(&q_widget, |l| l.text() == "retry.ex").is_some(),
        "attachment chip should render"
    );
    assert!(
        find_descendant::<gtk::Label>(&q_widget, |l| l.text() == "Removed, not sent.").is_some(),
        "removed note should render"
    );
    let scroller = find_descendant::<gtk::ScrolledWindow>(&q_widget, |_| true)
        .expect("expanded queue has bounded ScrolledWindow");
    assert_eq!(scroller.max_content_height(), 260);

    let send_pill = find_descendant::<gtk::Button>(&q_widget, |b| {
        has_css_class(b, "minga-agent-queue-send-pill")
    })
    .expect("selected row shows 24 px Send now pill");
    assert!(
        find_descendant::<gtk::Label>(send_pill.upcast_ref(), |l| l.text() == "Send now").is_some(),
        "selected expanded queue row pill must be labeled Send now"
    );
    send_pill.emit_clicked();

    let mut hint_btns = Vec::new();
    collect_descendants::<gtk::Button>(&q_widget, &mut hint_btns);
    let hint_btn_with_label = |target: &str| {
        hint_btns
            .iter()
            .find(|b| {
                has_css_class(*b, "minga-agent-queue-hint-btn")
                    && find_descendant::<gtk::Label>((*b).upcast_ref(), |l| l.text() == target)
                        .is_some()
            })
            .cloned()
    };
    let paste_after_btn =
        hint_btn_with_label("put back after").expect("put back after hint button");
    paste_after_btn.emit_clicked();
    let paste_before_btn =
        hint_btn_with_label("put back before").expect("put back before hint button");
    paste_before_btn.emit_clicked();
    let close_hint_btn = hint_btn_with_label("close").expect("close hint button");
    close_hint_btn.emit_clicked();

    assert_eq!(
        take_non_fit_actions(&sent),
        vec![
            Outbound::GuiAction(GuiAction::AgentQueueAction(AgentQueueAction::SendNow {
                workspace_id: 7,
                record_id: b"conv-main".to_vec(),
                row: QueueRow {
                    id: 101,
                    revision: 11
                },
            })),
            Outbound::GuiAction(GuiAction::AgentQueueAction(AgentQueueAction::PasteAfter {
                workspace_id: 7,
                record_id: b"conv-main".to_vec(),
                beside: Some(QueueRow {
                    id: 101,
                    revision: 11
                }),
                removed: QueueRow {
                    id: 99,
                    revision: 5
                },
            })),
            Outbound::GuiAction(GuiAction::AgentQueueAction(AgentQueueAction::PasteBefore {
                workspace_id: 7,
                record_id: b"conv-main".to_vec(),
                beside: Some(QueueRow {
                    id: 101,
                    revision: 11
                }),
                removed: QueueRow {
                    id: 99,
                    revision: 5
                },
            })),
            Outbound::GuiAction(GuiAction::AgentQueueAction(AgentQueueAction::Close {
                workspace_id: 7,
                record_id: b"conv-main".to_vec(),
            })),
        ]
    );

    let exp_frappe_png = render_png(&window, container.upcast_ref(), win_w, win_h);
    maybe_save(
        capture_dir.as_deref(),
        "wave4c-queue-expanded-frappe.png",
        &exp_frappe_png,
    );
    for (name, seq, theme) in [("latte", 5, latte), ("astrodark", 6, astrodark)] {
        publish_frame(&mut model, &mut chrome, seq, &theme.roles, vec![]);
        apply_theme(&sheet, &chat_surface, &peek_surface, &theme.roles);
        present_all(&model, &chrome);
        let theme_png = render_png(&window, container.upcast_ref(), win_w, win_h);
        maybe_save(
            capture_dir.as_deref(),
            &format!("wave4c-queue-expanded-{name}.png"),
            &theme_png,
        );
    }

    // Empty queue card + Return to composer action
    publish_frame(
        &mut model,
        &mut chrome,
        7,
        &frappe.roles,
        vec![empty_queue_cmd()],
    );
    apply_theme(&sheet, &chat_surface, &peek_surface, &frappe.roles);
    present_all(&model, &chrome);
    let return_btn = find_descendant::<gtk::Button>(&q_widget, |b| {
        has_css_class(b, "minga-agent-queue-empty-action")
    })
    .expect("empty queue action button");
    return_btn.emit_clicked();
    assert_eq!(
        take_non_fit_actions(&sent),
        vec![Outbound::GuiAction(GuiAction::AgentQueueAction(
            AgentQueueAction::Composer {
                workspace_id: 7,
                record_id: b"conv-main".to_vec(),
            }
        ))]
    );
    let empty_png = render_png(&window, container.upcast_ref(), win_w, win_h);
    maybe_save(
        capture_dir.as_deref(),
        "wave4c-queue-empty-frappe.png",
        &empty_png,
    );

    // Hide queue for subsequent Help and Peek captures.
    publish_frame(
        &mut model,
        &mut chrome,
        8,
        &frappe.roles,
        vec![Command::GuiAgentQueue(GuiAgentQueue {
            visible: 0,
            ..GuiAgentQueue::default()
        })],
    );
    present_all(&model, &chrome);
    assert!(!chat_impl.queue_slot().is_visible());

    // ── 3. Agent Help Sheet + Orca + Backdrop + 3 Themes ───────────────────────────────────
    publish_frame(&mut model, &mut chrome, 9, &frappe.roles, vec![help_cmd()]);
    present_all(&model, &chrome);
    assert!(help_impl.is_open());

    let h_widget = help_surface.widget();
    let help_title = find_descendant::<gtk::Label>(&h_widget, |l| l.text() == "Keyboard Shortcuts")
        .expect("help sheet title should render");
    assert_eq!(help_title.accessible_role(), gtk::AccessibleRole::Heading);
    let close_help_btn = find_descendant::<gtk::Button>(&h_widget, |b| {
        has_css_class(b, "minga-agent-help-close-btn")
    })
    .expect("help close button");
    assert_eq!(
        close_help_btn.accessible_role(),
        gtk::AccessibleRole::Button
    );
    assert_eq!(close_help_btn.tooltip_text().as_deref(), Some("Close Help"));
    close_help_btn.emit_clicked();
    assert_eq!(
        take_non_fit_actions(&sent),
        vec![Outbound::GuiAction(GuiAction::ExecuteCommand {
            name: b"agent_dismiss_help".to_vec(),
        })]
    );

    let help_frappe_png = render_png(&window, container.upcast_ref(), win_w, win_h);
    maybe_save(
        capture_dir.as_deref(),
        "wave4c-help-frappe.png",
        &help_frappe_png,
    );

    // Backdrop dimming check on Help Sheet
    window.set_state_flags(gtk::StateFlags::BACKDROP, false);
    let help_backdrop_png = render_png(&window, container.upcast_ref(), win_w, win_h);
    assert_ne!(
        help_frappe_png, help_backdrop_png,
        "backdrop state must dim AgentHelp"
    );
    window.unset_state_flags(gtk::StateFlags::BACKDROP);

    for (name, seq, theme) in [("latte", 10, latte), ("astrodark", 11, astrodark)] {
        publish_frame(&mut model, &mut chrome, seq, &theme.roles, vec![]);
        apply_theme(&sheet, &chat_surface, &peek_surface, &theme.roles);
        present_all(&model, &chrome);
        let theme_png = render_png(&window, container.upcast_ref(), win_w, win_h);
        assert_ne!(
            theme_png, help_frappe_png,
            "{name} theme must recolour AgentHelp"
        );
        maybe_save(
            capture_dir.as_deref(),
            &format!("wave4c-help-{name}.png"),
            &theme_png,
        );
    }

    // Dismiss Help Sheet
    publish_frame(
        &mut model,
        &mut chrome,
        12,
        &frappe.roles,
        vec![Command::GuiAgentHelp(GuiAgentHelp::Hidden)],
    );
    apply_theme(&sheet, &chat_surface, &peek_surface, &frappe.roles);
    present_all(&model, &chrome);
    assert!(!help_impl.is_open());

    // ── 4. Subagent Peek: Parent Started Step -> Open Split -> Siblings/Brief/Result/Composer
    let split_layout = GuiSurfaceLayout {
        placements: Some(vec![SurfacePlacement {
            surface_id: SURFACE_ID_AGENT_CHAT_CONTENT,
            rect: Rect {
                row: 1,
                col: 0,
                width: 75,
                height: 37,
            },
            z: 2,
            hit_kind: 1,
        }]),
    };
    let split_chat_cmd = Command::GuiAgentChat(GuiAgentChat {
        sections: vec![
            AgentChatSection::Header(GuiAgentChatHeader {
                visible: 1,
                status: 1,
            }),
            AgentChatSection::ConversationTitle(GuiAgentChatConversationTitle {
                title: b"Review the marketing site for unfair claims".to_vec(),
            }),
            AgentChatSection::PaneLabel(GuiAgentChatPaneLabel { focused: 0 }),
            AgentChatSection::Prompt(ChatPrompt {
                prompt: Vec::new(),
                line_count: 1,
                cursor_line: 0,
                cursor_col: 0,
                vim_mode: 0,
                visible_rows: 1,
            }),
            AgentChatSection::PromptPresentation(GuiAgentChatPromptPresentation { generation: 1 }),
        ],
    });
    // First: steps present in parent transcript, no pane open yet -> peek overlay stays hidden.
    publish_frame(
        &mut model,
        &mut chrome,
        13,
        &frappe.roles,
        vec![
            Command::GuiSurfaceLayout(split_layout),
            split_chat_cmd,
            parent_transcript_cmd(true),
            Command::GuiSubagentPeek(GuiSubagentPeek {
                parent_window_id: 1,
                steps: vec![SubagentPeekStep {
                    entry_id: 42,
                    token: b"roaster-3".to_vec(),
                    label: b"4 subagents".to_vec(),
                    report: "Working · 1 of 4 reports in · 1 failed · 1 stopped"
                        .as_bytes()
                        .to_vec(),
                }],
                panes: Vec::new(),
            }),
        ],
    );
    present_all(&model, &chrome);
    assert!(
        !peek_impl.is_open(),
        "SubagentPeek overlay must stay closed when only steps are present"
    );
    let chat_widget = chat_surface.widget();
    let started_btn = find_descendant::<gtk::Button>(&chat_widget, |b| {
        has_css_class(b, "minga-agent-started-btn")
    })
    .expect("parent transcript renders subagent activity button");
    assert!(
        find_descendant::<gtk::Label>(started_btn.upcast_ref(), |label| label.text() == "Working")
            .is_some(),
        "the child batch is Working even though the launch tool is Done"
    );
    assert!(
        find_descendant::<gtk::Label>(started_btn.upcast_ref(), |label| label.text()
            == "1 of 4 reports in")
        .is_some(),
        "the batch reports progress beside its state"
    );
    let exceptions = find_descendant::<gtk::Label>(started_btn.upcast_ref(), |label| {
        label.text() == "1 failed · 1 stopped"
    })
    .expect("mixed batch surfaces both outcomes");
    assert_eq!(exceptions.ellipsize(), gtk::pango::EllipsizeMode::None);
    let (min_width, _, _, _) = started_btn.measure(gtk::Orientation::Horizontal, -1);
    assert!(min_width <= 195, "activity row needs {min_width}px");
    started_btn.emit_clicked();
    assert_eq!(
        take_non_fit_actions(&sent),
        vec![Outbound::GuiAction(GuiAction::SubagentPeekAction(
            SubagentPeekAction::Started {
                window_id: 1,
                target: b"roaster-3".to_vec(),
            }
        ))]
    );

    // Now open Subagent Peek pane in inspecting mode with brief_open + has_result.
    publish_frame(
        &mut model,
        &mut chrome,
        14,
        &frappe.roles,
        vec![
            peek_cmd(PeekSpec {
                focused: true,
                editing: false,
                brief_open: true,
                has_result: true,
                prompt: "",
                cursor_row: 0,
                cursor_column: 0,
                notice: "",
            }),
            peek_transcript_cmd(),
        ],
    );
    present_all(&model, &chrome);
    settle(&window);
    assert!(peek_impl.is_open());
    assert!(peek_impl.is_focused());
    assert!(!peek_impl.is_editing());

    let p_widget = peek_surface.widget();
    // Hit testing: left side passes through, right split intercepts.
    assert!(
        !p_widget.contains(20.0, 200.0),
        "left parent pane must pass through SubagentPeek hit-testing"
    );
    let peek_bounds = peek_impl
        .body_box()
        .compute_bounds(&p_widget)
        .expect("peek body bounds");
    assert!(
        p_widget.contains(
            f64::from(peek_bounds.x() + 20.0),
            f64::from(peek_bounds.y() + 20.0),
        ),
        "right peek pane must intercept pointer events"
    );

    assert!(
        find_descendant::<gtk::Label>(&p_widget, |l| l.text() == "3 of 4").is_some(),
        "sibling counter 3 of 4 should render"
    );
    assert!(
        find_descendant::<gtk::Label>(&p_widget, |l| l.text() == "Done").is_some()
            && find_descendant::<gtk::Label>(&p_widget, |l| l.text() == "\u{00b7} 3m").is_some(),
        "state and elapsed time should render separately"
    );

    // Reused TranscriptView inside SubagentPeek renders the child transcript on the 16 px rail!
    assert_eq!(peek_impl.transcript_view().turn_count(), 1);
    let body = peek_impl.body_box();
    let setup = find_descendant::<gtk::Label>(&p_widget, |l| {
        l.text().starts_with("Original setup and shared context")
    })
    .expect("expanded Brief carries the original setup");
    let result =
        find_descendant::<gtk::Label>(&p_widget, |l| l.text() == "Result").expect("result heading");
    let activity = find_descendant::<gtk::Label>(&p_widget, |l| l.text() == "Activity")
        .expect("activity heading");
    let y = |label: &gtk::Label| label.compute_bounds(body).expect("peek section bounds").y();
    assert!(y(&setup) < y(&result) && y(&result) < y(&activity));
    let transcript_widget = peek_impl.transcript_view().widget();
    assert!(
        find_descendant::<gtk::Label>(&transcript_widget, |l| {
            l.text().starts_with("Original setup and shared context")
        })
        .is_none(),
        "the setup lives only in Brief"
    );
    let child_transcript_lbl =
        find_descendant::<gtk::Label>(&p_widget, |l| l.text().contains("Flagged 14 phrases"))
            .expect("child transcript markdown should render via reused TranscriptView");
    let turn_bounds = child_transcript_lbl
        .compute_bounds(peek_impl.body_box())
        .expect("child transcript bounds inside peek body");
    assert!(
        turn_bounds.x() >= 16.0,
        "embedded SubagentPeek transcript must keep its 16 px left horizontal rail, got x={}",
        turn_bounds.x()
    );
    assert!(
        style::css::rules()
            .contains(".minga-agent-transcript-embedded { padding: 4px 16px 8px 16px; }"),
        "embedded SubagentPeek transcript must declare 16 px horizontal padding"
    );

    // Exercise Sibling, Brief, Inspect, Close, Compose buttons.
    let mut sib_btns = Vec::new();
    collect_descendants::<gtk::Button>(&p_widget, &mut sib_btns);
    let sib_buttons: Vec<gtk::Button> = sib_btns
        .into_iter()
        .filter(|b| has_css_class(b, "minga-subagent-sibling-btn"))
        .collect();
    assert_eq!(sib_buttons.len(), 4);
    assert!(has_css_class(
        &sib_buttons[2],
        "minga-subagent-sibling-active"
    ));
    assert_eq!(
        sib_buttons[2].tooltip_text().as_deref(),
        Some("Editorial and Jargon Roaster, Done, selected")
    );
    sib_buttons[0].emit_clicked();
    let next = find_descendant::<gtk::Button>(&p_widget, |b| {
        b.tooltip_text().as_deref() == Some("Next subagent (]])")
    })
    .expect("next sibling navigation button");
    next.emit_clicked();

    let brief_btn = find_descendant::<gtk::Button>(&p_widget, |b| {
        has_css_class(b, "minga-subagent-section-btn")
            && find_descendant::<gtk::Label>(b.upcast_ref(), |l| l.text() == "Brief").is_some()
    })
    .expect("Brief toggle button");
    brief_btn.emit_clicked();

    let so_far_btn = find_descendant::<gtk::Button>(&p_widget, |b| {
        has_css_class(b, "minga-subagent-section-btn")
            && find_descendant::<gtk::Label>(b.upcast_ref(), |l| l.text() == "Activity").is_some()
    })
    .expect("Activity header button");
    so_far_btn.emit_clicked();

    let compose_btn = find_descendant::<gtk::Button>(&p_widget, |b| {
        has_css_class(b, "minga-subagent-compose-btn")
    })
    .expect("Message this subagent button");
    compose_btn.emit_clicked();

    let close_peek_btn =
        find_descendant::<gtk::Button>(&p_widget, |b| has_css_class(b, "minga-subagent-close-btn"))
            .expect("Close subagent peek button");
    close_peek_btn.emit_clicked();

    assert_eq!(
        take_non_fit_actions(&sent),
        vec![
            Outbound::GuiAction(GuiAction::SubagentPeekAction(SubagentPeekAction::Sibling {
                window_id: 2,
                displayed: b"roaster-3".to_vec(),
                target: b"fact-1".to_vec(),
            })),
            Outbound::GuiAction(GuiAction::SubagentPeekAction(SubagentPeekAction::Sibling {
                window_id: 2,
                displayed: b"roaster-3".to_vec(),
                target: b"skeptic-4".to_vec(),
            })),
            Outbound::GuiAction(GuiAction::SubagentPeekAction(SubagentPeekAction::Brief {
                window_id: 2,
                displayed: b"roaster-3".to_vec(),
            })),
            Outbound::GuiAction(GuiAction::SubagentPeekAction(SubagentPeekAction::Inspect {
                window_id: 2,
                displayed: b"roaster-3".to_vec(),
            })),
            Outbound::GuiAction(GuiAction::SubagentPeekAction(SubagentPeekAction::Compose {
                window_id: 2,
                displayed: b"roaster-3".to_vec(),
                row: 0,
                column: 0,
            })),
            Outbound::GuiAction(GuiAction::SubagentPeekAction(SubagentPeekAction::Close {
                window_id: 2,
                displayed: b"roaster-3".to_vec(),
            })),
        ]
    );

    let peek_frappe_png = render_png(&window, container.upcast_ref(), win_w, win_h);
    maybe_save(
        capture_dir.as_deref(),
        "wave4c-peek-inspect-frappe.png",
        &peek_frappe_png,
    );

    // Backdrop dimming check on SubagentPeek
    window.set_state_flags(gtk::StateFlags::BACKDROP, false);
    let peek_backdrop_png = render_png(&window, container.upcast_ref(), win_w, win_h);
    assert_ne!(
        peek_frappe_png, peek_backdrop_png,
        "backdrop state must dim SubagentPeek"
    );
    window.unset_state_flags(gtk::StateFlags::BACKDROP);

    // Reduce Motion deterministic frame check: second render matches byte-for-byte with Working StateMarks paused.
    let peek_frappe_png_2 = render_png(&window, container.upcast_ref(), win_w, win_h);
    assert_eq!(
        peek_frappe_png, peek_frappe_png_2,
        "Reduce Motion keeps StateMarks deterministic across frames"
    );

    for (name, seq, theme) in [("latte", 15, latte), ("astrodark", 16, astrodark)] {
        publish_frame(&mut model, &mut chrome, seq, &theme.roles, vec![]);
        apply_theme(&sheet, &chat_surface, &peek_surface, &theme.roles);
        present_all(&model, &chrome);
        let theme_png = render_png(&window, container.upcast_ref(), win_w, win_h);
        assert_ne!(
            theme_png, peek_frappe_png,
            "{name} theme must recolour SubagentPeek"
        );
        maybe_save(
            capture_dir.as_deref(),
            &format!("wave4c-peek-inspect-{name}.png"),
            &theme_png,
        );
    }

    // Editing mode in SubagentPeek composer: Submit + real Ime routing + modal !surface==2 guard + AgentHelp z-order above SubagentPeek
    publish_frame(
        &mut model,
        &mut chrome,
        17,
        &frappe.roles,
        vec![
            Command::GuiFocusOwner(GuiFocusOwner {
                surface: 2,
                ..GuiFocusOwner::default()
            }),
            peek_cmd(PeekSpec {
                focused: true,
                editing: true,
                brief_open: false,
                has_result: true,
                prompt: "Check pricing\nand about",
                cursor_row: 1,
                cursor_column: 4,
                notice: "Child will read this after its current tool.",
            }),
        ],
    );
    apply_theme(&sheet, &chat_surface, &peek_surface, &frappe.roles);
    present_all(&model, &chrome);
    assert!(peek_impl.is_editing());

    // Open AgentHelp while SubagentPeek is open and verify AgentHelp wins hit-testing over SubagentPeek's right half.
    publish_frame(&mut model, &mut chrome, 18, &frappe.roles, vec![help_cmd()]);
    present_all(&model, &chrome);
    settle(&window);
    assert!(peek_impl.is_open() && help_impl.is_open());
    let hit = container
        .pick(
            f64::from(peek_bounds.x() + 40.0),
            f64::from(peek_bounds.y() + 40.0),
            gtk::PickFlags::DEFAULT,
        )
        .expect("right-half point picks a widget");
    assert!(
        hit == h_widget || hit.is_ancestor(&h_widget),
        "AgentHelp must stack above SubagentPeek and intercept hits on the right half"
    );
    // Close AgentHelp again and return focus to SubagentPeek on surface == 2.
    publish_frame(
        &mut model,
        &mut chrome,
        19,
        &frappe.roles,
        vec![Command::GuiAgentHelp(GuiAgentHelp::Hidden)],
    );
    present_all(&model, &chrome);
    assert!(!help_impl.is_open());

    let send_sub_btn =
        find_descendant::<gtk::Button>(&p_widget, |b| has_css_class(b, "minga-subagent-send-btn"))
            .expect("subagent Send button");
    assert!(send_sub_btn.is_sensitive());
    send_sub_btn.emit_clicked();

    // Drive the real GTK Ime + Chrome::commit_owner + keys::commit + active_subagent_peek_insert_target path.
    let chrome_rc = Rc::new(RefCell::new(chrome.clone()));
    let im = gtk::IMContextSimple::new();
    im.set_client_widget(Some(&window));
    im.focus_in();
    let ime_chrome_owner = Rc::clone(&chrome_rc);
    let ime_chrome_commit = Rc::clone(&chrome_rc);
    let ime_sink = sink.clone();
    let ime = Ime::connect(
        &im,
        move || ime_chrome_owner.borrow().commit_owner(),
        |_| {},
        move |routed| {
            if let Some(Commit::SubagentPeek { window_id, text }) = routed {
                let guard = ime_chrome_commit.borrow();
                if let Some((target_win, displayed)) = guard.active_subagent_peek_insert_target()
                    && target_win == window_id
                {
                    ime_sink.action(GuiAction::SubagentPeekAction(
                        SubagentPeekAction::InsertText {
                            window_id,
                            displayed: displayed.to_vec(),
                            text: text.into_bytes(),
                        },
                    ));
                }
            }
        },
    );
    let surface = window.surface().expect("window has surface");
    let keyboard = display
        .default_seat()
        .and_then(|seat| seat.keyboard())
        .expect("Xvfb has keyboard");
    let keycode = |key: gdk::Key| {
        display
            .map_keyval(key)
            .and_then(|keys| keys.first().map(|k| k.keycode()))
            .expect("US keymap has key")
    };
    let send_im_key = |press: bool, key: gdk::Key, state: gdk::ModifierType| {
        let code = keycode(key);
        let filter =
            |im: &gtk::IMContext| im.filter_key(press, &surface, &keyboard, 0, code, state, 0);
        if press {
            ime.key_pressed_with(filter)
        } else {
            filter(ime.context())
        }
    };
    let held = gdk::ModifierType::CONTROL_MASK | gdk::ModifierType::SHIFT_MASK;
    let none = gdk::ModifierType::empty();
    assert!(send_im_key(true, gdk::Key::u, held));
    send_im_key(false, gdk::Key::u, held);
    send_im_key(false, gdk::Key::Shift_L, held);
    send_im_key(false, gdk::Key::Control_L, gdk::ModifierType::CONTROL_MASK);
    for digit in [gdk::Key::_7, gdk::Key::_3, gdk::Key::_2, gdk::Key::b] {
        assert!(send_im_key(true, digit, none));
        send_im_key(false, digit, none);
    }
    assert!(send_im_key(true, gdk::Key::space, none));
    send_im_key(false, gdk::Key::space, none);

    assert_eq!(
        take_non_fit_actions(&sent),
        vec![
            Outbound::GuiAction(GuiAction::SubagentPeekAction(SubagentPeekAction::Submit {
                window_id: 2,
                displayed: b"roaster-3".to_vec(),
            })),
            Outbound::GuiAction(GuiAction::SubagentPeekAction(
                SubagentPeekAction::InsertText {
                    window_id: 2,
                    displayed: b"roaster-3".to_vec(),
                    text: "\u{732b}".as_bytes().to_vec(),
                }
            )),
        ]
    );

    // Modal overlay (!surface == 2) while peek still has focused && editing must cancel composition and block InsertText.
    assert!(send_im_key(true, gdk::Key::u, held));
    send_im_key(false, gdk::Key::u, held);
    send_im_key(false, gdk::Key::Shift_L, held);
    send_im_key(false, gdk::Key::Control_L, gdk::ModifierType::CONTROL_MASK);
    assert!(send_im_key(true, gdk::Key::e, none));
    send_im_key(false, gdk::Key::e, none);
    publish_frame(
        &mut model,
        &mut chrome,
        20,
        &frappe.roles,
        vec![Command::GuiFocusOwner(GuiFocusOwner {
            surface: 4, // Minibuffer modal
            ..GuiFocusOwner::default()
        })],
    );
    *chrome_rc.borrow_mut() = chrome.clone();
    ime.check_target();
    assert_eq!(chrome.active_subagent_peek_insert_target(), None);
    let _ = send_im_key(true, gdk::Key::space, none);
    assert!(
        take_non_fit_actions(&sent).is_empty(),
        "modal overlay focus (surface != 2) must prevent InsertText from firing"
    );

    // Restore surface == 2 for final editing PNG capture.
    publish_frame(
        &mut model,
        &mut chrome,
        21,
        &frappe.roles,
        vec![Command::GuiFocusOwner(GuiFocusOwner {
            surface: 2,
            ..GuiFocusOwner::default()
        })],
    );
    present_all(&model, &chrome);

    let peek_edit_png = render_png(&window, container.upcast_ref(), win_w, win_h);
    maybe_save(
        capture_dir.as_deref(),
        "wave4c-peek-editing-frappe.png",
        &peek_edit_png,
    );

    // Slim single-line empty queue capsule (no pending or removed rows).
    publish_frame(
        &mut model,
        &mut chrome,
        22,
        &frappe.roles,
        vec![Command::GuiAgentQueue(GuiAgentQueue {
            visible: 1,
            focused: 1,
            workspace_id: 7,
            record_id: b"conv-main".to_vec(),
            empty: EmptyList {
                title: b"Nothing queued".to_vec(),
                ..EmptyList::default()
            },
            ..GuiAgentQueue::default()
        })],
    );
    present_all(&model, &chrome);
    assert!(
        find_descendant::<gtk::Widget>(&q_widget, |w| {
            has_css_class(w, "minga-agent-queue-empty-capsule")
        })
        .is_some(),
        "truly empty queue must render slim dashed empty capsule"
    );
    assert!(
        find_descendant::<gtk::Widget>(&q_widget, |w| {
            has_css_class(w, "minga-agent-queue-empty-inner")
        })
        .is_none(),
        "truly empty queue must omit tall empty card body"
    );

    // Queue theme switch must refresh baked inline-code Pango background attributes without a new
    // queue command.
    publish_frame(
        &mut model,
        &mut chrome,
        23,
        &frappe.roles,
        vec![Command::GuiAgentQueue(GuiAgentQueue {
            visible: 1,
            focused: 0,
            workspace_id: 7,
            record_id: b"conv-main".to_vec(),
            pending: vec![queue_row(QueueRowSpec {
                id: 201,
                revision: 1,
                label: "#1",
                preview: "Run `mix test` next",
                attachment_count: 0,
                more_lines: 0,
                send_now: 1,
                attachments: &[],
            })],
            ..GuiAgentQueue::default()
        })],
    );
    present_all(&model, &chrome);
    let preview_lbl_before = find_descendant::<gtk::Label>(&q_widget, |l| {
        has_css_class(l, "minga-agent-queue-preview-secondary")
    })
    .expect("collapsed queue preview label");
    let bg_frappe = preview_lbl_before
        .attributes()
        .and_then(|attrs| {
            attrs
                .attributes()
                .into_iter()
                .find(|a| a.attr_class().type_() == gtk::pango::AttrType::Background)
                .and_then(|a| a.downcast::<gtk::pango::AttrColor>().ok())
                .map(|c| {
                    let col = c.color();
                    (col.red(), col.green(), col.blue())
                })
        })
        .expect("inline code span must have Pango background color");

    apply_theme(&sheet, &chat_surface, &peek_surface, &latte.roles);
    let preview_lbl_after = find_descendant::<gtk::Label>(&q_widget, |l| {
        has_css_class(l, "minga-agent-queue-preview-secondary")
    })
    .expect("collapsed queue preview label after theme switch");
    let bg_latte = preview_lbl_after
        .attributes()
        .and_then(|attrs| {
            attrs
                .attributes()
                .into_iter()
                .find(|a| a.attr_class().type_() == gtk::pango::AttrType::Background)
                .and_then(|a| a.downcast::<gtk::pango::AttrColor>().ok())
                .map(|c| {
                    let col = c.color();
                    (col.red(), col.green(), col.blue())
                })
        })
        .expect("inline code span after theme switch must have Pango background color");
    assert_ne!(
        bg_frappe, bg_latte,
        "switching themes must refresh inline code background attributes on queue labels"
    );

    // Recovered idle queue with send_now enabled renders explicit Send and Discard actions.
    publish_frame(
        &mut model,
        &mut chrome,
        24,
        &frappe.roles,
        vec![Command::GuiAgentQueue(GuiAgentQueue {
            visible: 1,
            focused: 1,
            workspace_id: 7,
            record_id: b"reopened".to_vec(),
            title: b"Queued".to_vec(),
            summary: b"1 queued".to_vec(),
            selected_id: 42,
            hints: vec![
                AgentQueueHint {
                    action: WireQueueAction::SendNow,
                    key: b"s".to_vec(),
                    label: b"send".to_vec(),
                },
                AgentQueueHint {
                    action: WireQueueAction::Remove,
                    key: b"dd".to_vec(),
                    label: b"remove".to_vec(),
                },
            ],
            pending: vec![queue_row(QueueRowSpec {
                id: 42,
                revision: 7,
                label: "1",
                preview: "Recovered prompt after restart",
                attachment_count: 1,
                more_lines: 0,
                send_now: 1,
                attachments: &["notes.md"],
            })],
            removed: Vec::new(),
            empty: EmptyList::default(),
            removed_note: Vec::new(),
        })],
    );
    present_all(&model, &chrome);
    let send_btn = find_descendant::<gtk::Button>(&q_widget, |b| {
        has_css_class(b, "minga-agent-queue-send-pill")
    })
    .expect("recovered idle queue must render Send pill button");
    send_btn.emit_clicked();
    assert_eq!(
        take_non_fit_actions(&sent),
        vec![Outbound::GuiAction(GuiAction::AgentQueueAction(
            AgentQueueAction::SendNow {
                workspace_id: 7,
                record_id: b"reopened".to_vec(),
                row: QueueRow {
                    id: 42,
                    revision: 7,
                },
            }
        ))]
    );
}
