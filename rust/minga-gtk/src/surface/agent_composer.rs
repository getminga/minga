//! The agent composer capsule, model pill, and action controls (`gui_agent_chat`; `docs/design/surfaces.md`, "Conversation and composer"; `docs/design/linux.md`; `AgentPromptView.swift`; `AgentChatHeaderView.swift`).
//!
//! Renders the real prompt buffer (`window_id = 65_534`, `PromptRenderWindow`, or `ChatPrompt` fallback when no window is attached) inside [`EditorView`] so text, spans, image capsules, and Normal/Insert/Visual cursors draw crisply, growing up to 10 lines before scrolling internally. Inside the capsule sit the mode badge (`INSERT`/`NORMAL`/`VISUAL`), attachments paperclip + count, `ModelPill` (with rich tooltip and click -> `agent_pick_model`), thinking/overflow menu (`MenuButton` + `Popover`), and circular Send/Queue, Continue, and Stop buttons. Below the capsule sit `pending_model_change`, `question.queue_note`, and focused `composer_hints`.

use std::borrow::Cow;
use std::cell::{Cell, RefCell};
use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};
use std::rc::Rc;

use gtk::prelude::*;
use gtk::{cairo, gdk, pango};
use gtk4 as gtk;
use minga_frontend_core::StructuredListChrome;
use minga_model::design_tokens::{ColorRole, SpineState};
use minga_model::pure::chat::Chat;
use minga_wire::generated::enums::{
    AgentRemoteConnectionStatus, AgentWorkingFolderKind, DraftAttachmentKind,
    StructuredListSurface, StructuredListTone,
};
use minga_wire::generated::messages::{
    ComposerHint, DraftAttachmentItem, GuiAgentChatContinueTarget, GuiAgentChatModelRouting,
    GuiAgentChatWorkingFolder,
    StructuredListRow, ThinkingOption,
};
use minga_wire::hand::gui_theme::{GuiTheme, ThemeSlot};
use minga_wire::hand::set_cursor_shape::CursorShape;
use minga_wire::outbound::{
    GuiAction, InlineObjectOperation, PresentationLifetime, PromptProportionalMetrics, QueueKind,
    SURFACE_AGENT_DRAFT_ATTACHMENTS, TextPosition,
};

use super::agent::image_preview::{
    ImagePreviewPopover, PreviewContent, preview_anchor, preview_picture_size,
};
use super::task_review::build_xcode_path_breadcrumb;
use super::{IntentSink, Presented};
use crate::assets::{AssetCache, caption_for_label, format_details};
use crate::editor::columns::checked_text;
use crate::editor::source::{Caret, EditorSource, Row};
use crate::editor::text::CapsuleKind;
use crate::editor::{
    CellMetrics, EditorTheme, EditorView, FontSpec, GridSize, InlineObjectEvent, PointerCell,
    PointerEvent, Preedit,
};
use crate::shell::pointer::{PaneOrigin, PointerIntent, ScrollRemainder, translate};
use crate::shell::source::ModelSource;
use crate::style::{RoleColors, metrics};

/// Reserved window id for the agent prompt `RenderWindow` (`PromptRenderWindow.prompt_window_id/0`).
pub const PROMPT_WINDOW_ID: u16 = 65_534;
/// Maximum visible text lines before internal scrolling (`PromptProjection.@max_visible_rows`).
pub const MAX_VISIBLE_ROWS: u8 = 10;

const ICON_SIZE_ATTACH: i32 = 13;
const ICON_SIZE_PILL_CPU: i32 = 12;
const ICON_SIZE_CHEVRON: i32 = 9;
const ICON_SIZE_OVERFLOW: i32 = 12;
const ICON_SIZE_ACTION: i32 = 12;
const ICON_SIZE_STOP: i32 = 11;
const ICON_SIZE_NOTE: i32 = 12;
const ICON_SIZE_CHECK: i32 = 12;

/// Vertical scroll step for discrete mouse wheels (3 lines, matching `shell::pointer::WHEEL_STEP`).
const WHEEL_STEP: f64 = 3.0;

/// Whether the composer capsule should be shown (`AgentChatView.swift:113`).
pub fn is_composer_visible(chat: &Chat) -> bool {
    chat.visible && (chat.lifecycle.is_none() || chat.prompt.visible_rows > 0)
}

/// Display name of a prompt `vim_mode` byte (`EditorSemanticTypes.swift:66-77`).
pub fn mode_display_name(vim_mode: u8) -> &'static str {
    match vim_mode {
        1 => "INSERT",
        2 => "VISUAL",
        3 => "COMMAND",
        4 => "O-PENDING",
        5 => "SEARCH",
        6 => "REPLACE",
        _ => "NORMAL",
    }
}

/// Replaces macOS `⌘` chords in BEAM-authored composer hints with the terminal/Linux bindings they alias (`docs/design/linux.md`).
pub fn linux_hint_keys(keys: &str, vim_mode: u8) -> Option<Cow<'_, str>> {
    if !keys.contains('\u{2318}') {
        return Some(Cow::Borrowed(keys));
    }
    match keys {
        "\u{2318}." => match vim_mode {
            1 => Some(Cow::Borrowed("\u{2303}C")),
            0 => Some(Cow::Borrowed("SPC a s")),
            _ => None,
        },
        "\u{2318}\u{21a9}" => Some(Cow::Borrowed("esc \u{21a9}")),
        _ => None,
    }
}

/// Returns the tooltip for the composer's Stop button from the committed `stop_key_hint` (or focused composer stop hint).
pub fn stop_tooltip(chat: &Chat) -> String {
    let hint = checked_text(&chat.stop_key_hint);
    if !hint.is_empty() {
        return format!("Stop ({hint})");
    }
    if let Some(hint) = chat
        .composer_hints
        .iter()
        .find(|h| h.action.as_slice() == b"stop")
    {
        let keys = checked_text(&hint.keys);
        if let Some(label) = linux_hint_keys(keys.as_ref(), chat.prompt.vim_mode)
            .as_deref()
            .filter(|s| !s.is_empty())
        {
            return format!("Stop ({label})");
        }
    }
    "Stop".to_string()
}

/// Whether `vim_mode` is insert mode (`vim_mode == 1`).
pub fn is_insert_mode(vim_mode: u8) -> bool {
    vim_mode == 1
}

/// Whether Minga's turn is running as the composer decides it (`AgentPromptView.swift:320-322`).
pub fn is_turn_active(chat: &Chat) -> bool {
    let spine = SpineState::from_agent_status(chat.status);
    let has_active_status = matches!(chat.status, 1 | 2 | 5);
    spine != Some(SpineState::Stopped) && (has_active_status || chat.stop_target.is_some())
}

/// The stopped request Continue resumes (`AgentPromptView.swift:325-327`).
pub fn resume_target(chat: &Chat) -> Option<&GuiAgentChatContinueTarget> {
    if !is_turn_active(chat) && chat.lifecycle.is_none() {
        chat.continue_target.as_ref()
    } else {
        None
    }
}

/// Placeholder shown while the prompt draft is empty (`AgentPromptView.swift:96-104`).
pub fn placeholder_text(chat: &Chat) -> &'static str {
    if resume_target(chat).is_some() {
        return "Continue, or tell Minga what to do instead";
    }
    if is_turn_active(chat)
        && chat
            .composer_hints
            .iter()
            .any(|hint| hint.action.as_slice() == b"send queued now")
    {
        return "Press \u{21a9} again to send the first one now";
    }
    "Ask Minga"
}

/// Splits `provider:model` from `chat.model` into `(display_provider, display_model)` (`AgentChatState.swift:917-928`).
pub fn split_model_name(model: &str) -> (&str, &str) {
    match model.split_once(':') {
        Some((provider, name)) => (provider, name),
        None => ("", model),
    }
}

/// Splits `"Project · minga"` into `("Project", Some("minga"))` so the kind prefix never truncates before the name.
fn split_folder_label(label: &str, kind: AgentWorkingFolderKind) -> (String, Option<String>) {
    if let Some((prefix, rest)) = label.split_once(" \u{00b7} ") {
        let suffix = (!rest.is_empty()).then(|| rest.to_string());
        return (prefix.to_string(), suffix);
    }
    if !label.is_empty() {
        return (label.to_string(), None);
    }
    let fallback = match kind {
        AgentWorkingFolderKind::Scratch => "Scratch",
        AgentWorkingFolderKind::Project => "Project",
        AgentWorkingFolderKind::Folder => "Folder",
        AgentWorkingFolderKind::Unavailable => "No folder",
    };
    (fallback.to_string(), None)
}

fn remote_folder_summary(remote_host: &str, status: AgentRemoteConnectionStatus) -> Option<String> {
    if remote_host.is_empty() {
        return None;
    }
    let word = match status {
        AgentRemoteConnectionStatus::Local | AgentRemoteConnectionStatus::Connected => None,
        AgentRemoteConnectionStatus::Reconnecting => Some("reconnecting"),
        AgentRemoteConnectionStatus::Disconnected => Some("offline"),
        AgentRemoteConnectionStatus::Ended => Some("ended"),
        AgentRemoteConnectionStatus::Unavailable => Some("unavailable"),
    };
    match word {
        Some(word) => Some(format!("{remote_host} ({word})")),
        None => Some(remote_host.to_string()),
    }
}

/// Human-readable thinking label from `thinking_options` or fallback capitalization (`AgentChatState.swift:930-941`).
pub fn thinking_display_label(chat: &Chat) -> String {
    let current = checked_text(&chat.thinking_level);
    for option in &chat.thinking_options {
        if checked_text(&option.level) == current {
            let label = checked_text(&option.label);
            if !label.is_empty() {
                return label.into_owned();
            }
        }
    }
    match current.as_ref() {
        "off" | "" => "Off".to_string(),
        "low" => "Low".to_string(),
        "medium" => "Medium".to_string(),
        "high" => "High".to_string(),
        other => {
            let mut chars = other.chars();
            match chars.next() {
                Some(first) => first.to_uppercase().collect::<String>() + chars.as_str(),
                None => "Off".to_string(),
            }
        }
    }
}

/// Text shown inside `ModelPill` (`AgentChatHeaderView.swift:180-183`).
pub fn model_pill_label(chat: &Chat) -> String {
    let pill = checked_text(&chat.model_pill);
    if !pill.is_empty() {
        return pill.into_owned();
    }
    let model = checked_text(&chat.model);
    let (_, display_model) = split_model_name(model.as_ref());
    if display_model.is_empty() {
        "Agent".to_string()
    } else {
        display_model.to_string()
    }
}

/// Rich tooltip for `ModelPill` naming provider, full model, thinking level, context usage, and key (`AgentChatHeaderView.swift:228-236`).
pub fn model_tooltip(chat: &Chat) -> String {
    let model = checked_text(&chat.model);
    let (provider, display_model) = split_model_name(model.as_ref());
    let mut lines = Vec::new();
    if !provider.is_empty() {
        lines.push(format!("Provider: {provider}"));
    }
    let model_name = if display_model.is_empty() {
        "Agent"
    } else {
        display_model
    };
    lines.push(format!("Model: {model_name}"));
    if !chat.thinking_options.is_empty() {
        lines.push(format!("Thinking: {}", thinking_display_label(chat)));
    }
    if let Some(routing) = &chat.model_routing {
        let route = checked_text(&routing.route_label);
        if !route.is_empty() {
            lines.push(format!("Route: {route}"));
        }
        let credential = checked_text(&routing.credential_profile);
        if !credential.is_empty() {
            lines.push(format!("Credential: {credential}"));
        }
        let capabilities = checked_text(&routing.capabilities_label);
        if !capabilities.is_empty() {
            lines.push(format!("Capabilities: {capabilities}"));
        }
    }
    if let Some(usage) = &chat.context_usage {
        let detail = checked_text(&usage.detail);
        let label = checked_text(&usage.label);
        let text = if detail.is_empty() { label } else { detail };
        if !text.is_empty() {
            lines.push(format!("Context: {text}"));
        }
    }
    lines.push("Pick model and thinking (SPC m m)".to_string());
    lines.join("\n")
}

/// Returns the ambient context pressure percentage cue (`0..=100`) when the BEAM marks context usage high.
pub fn high_context_pressure_percent(routing: Option<&GuiAgentChatModelRouting>) -> Option<u8> {
    let routing = routing?;
    (routing.context_pressure_high != 0 && routing.context_pressure_percent <= 100)
        .then_some(routing.context_pressure_percent)
}

fn has_chord_modifier(mods: gdk::ModifierType) -> bool {
    mods.intersects(
        gdk::ModifierType::CONTROL_MASK
            | gdk::ModifierType::ALT_MASK
            | gdk::ModifierType::SUPER_MASK,
    )
}

fn is_model_pill_toggle_key(keyval: gdk::Key, mods: gdk::ModifierType) -> bool {
    !has_chord_modifier(mods)
        && matches!(
            keyval,
            gdk::Key::k | gdk::Key::K | gdk::Key::i | gdk::Key::I | gdk::Key::Menu | gdk::Key::F10
        )
}

fn toggle_model_popover(popover: &gtk::Popover, kb_open: &Cell<bool>) {
    if popover.is_visible() && kb_open.get() {
        kb_open.set(false);
        popover.set_autohide(false);
        popover.popdown();
    } else {
        kb_open.set(true);
        popover.set_autohide(true);
        popover.popup();
    }
}

fn dismiss_kb_model_popover(
    popover: &gtk::Popover,
    kb_open: &Cell<bool>,
    pill: &gtk::Button,
    keyval: gdk::Key,
    mods: gdk::ModifierType,
) -> bool {
    if !popover.is_visible() || !kb_open.get() || has_chord_modifier(mods) {
        return false;
    }
    if !matches!(keyval, gdk::Key::Escape | gdk::Key::q | gdk::Key::Q) {
        return false;
    }
    kb_open.set(false);
    popover.set_autohide(false);
    popover.popdown();
    pill.grab_focus();
    true
}

/// Outbound action triggered by the primary button (`Send`, `Queue`, or `Continue`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PrimaryAction {
    Submit {
        prompt_generation: u64,
        attachment_offer: u64,
    },
    Queue {
        prompt_generation: u64,
        attachment_offer: u64,
        kind: QueueKind,
        session_id: Vec<u8>,
        request_id: Vec<u8>,
        sequence: u64,
    },
    Continue {
        session_id: Vec<u8>,
        request_id: Vec<u8>,
    },
}

impl PrimaryAction {
    pub fn into_gui_action(self) -> GuiAction {
        match self {
            PrimaryAction::Submit {
                prompt_generation,
                attachment_offer,
            } => GuiAction::AgentComposerSubmit {
                prompt_generation,
                attachment_offer,
            },
            PrimaryAction::Queue {
                prompt_generation,
                attachment_offer,
                kind,
                session_id,
                request_id,
                sequence,
            } => GuiAction::AgentComposerQueue {
                prompt_generation,
                attachment_offer,
                kind,
                session_id,
                request_id,
                sequence,
            },
            PrimaryAction::Continue {
                session_id,
                request_id,
            } => GuiAction::AgentContinueTurn {
                session_id,
                request_id,
            },
        }
    }
}

/// Visual state and action of the primary composer button (`AgentPromptActionButtons`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PrimaryButtonState {
    pub is_continue: bool,
    pub label: &'static str,
    pub tooltip: &'static str,
    pub action: Option<PrimaryAction>,
}

/// Computes the primary button state from `chat` (`AgentPromptView.swift:262-296`).
pub fn primary_button_state(chat: &Chat) -> PrimaryButtonState {
    if let Some(resume) = resume_target(chat) {
        return PrimaryButtonState {
            is_continue: true,
            label: "Continue",
            tooltip: "Continue the stopped reply (\u{21a9})",
            action: Some(PrimaryAction::Continue {
                session_id: resume.session_id.clone(),
                request_id: resume.request_id.clone(),
            }),
        };
    }

    let active = is_turn_active(chat);
    let has_draft = chat.prompt_presentation != 0 && !chat.prompt.prompt.is_empty();
    let queue = if active && has_draft {
        chat.queue_target.as_ref()
    } else {
        None
    };
    let sendable = has_draft && !active && chat.lifecycle.is_none();
    let waiting_for_question = chat.question.is_some();

    let action = if waiting_for_question {
        queue.map(|target| PrimaryAction::Queue {
            prompt_generation: chat.prompt_presentation,
            attachment_offer: chat.draft_attachments.offer,
            kind: QueueKind::Steering,
            session_id: target.session_id.clone(),
            request_id: target.request_id.clone(),
            sequence: target.sequence,
        })
    } else if active {
        queue.map(|target| PrimaryAction::Queue {
            prompt_generation: chat.prompt_presentation,
            attachment_offer: chat.draft_attachments.offer,
            kind: QueueKind::FollowUp,
            session_id: target.session_id.clone(),
            request_id: target.request_id.clone(),
            sequence: target.sequence,
        })
    } else if sendable {
        Some(PrimaryAction::Submit {
            prompt_generation: chat.prompt_presentation,
            attachment_offer: chat.draft_attachments.offer,
        })
    } else {
        None
    };

    let tooltip = if active && !waiting_for_question {
        "Queue for after this turn (\u{21a9}); send now (\u{2303}\u{21a9})"
    } else {
        "Send (\u{21a9})"
    };

    PrimaryButtonState {
        is_continue: false,
        label: "Send",
        tooltip,
        action,
    }
}

/// Whether the Stop square button should be shown (`AgentPromptView.swift:293`).
pub fn stop_button_visible(chat: &Chat) -> bool {
    resume_target(chat).is_none()
        && SpineState::from_agent_status(chat.status) != Some(SpineState::Stopped)
        && is_turn_active(chat)
}

/// Fixed overflow commands matching `AgentChatHeaderView.HeaderCommand` (`AgentChatHeaderView.swift:120-174`).
pub const OVERFLOW_COMMANDS: [(&str, &str, &str, &str); 8] = [
    (
        "agent_draft_attachments",
        "Draft Attachments",
        "Inspect and remove draft attachments (SPC a x l)",
        "Draft attachments",
    ),
    (
        "agent_checklist",
        "Tasks",
        "Inspect Agent checklist (SPC m k)",
        "Agent checklist",
    ),
    (
        "agent_queued_inputs",
        "Queued Inputs",
        "Inspect queued Agent inputs (SPC m q)",
        "Queued Agent inputs",
    ),
    (
        "agent_retained_history",
        "Retained History",
        "Read retained messages (SPC m h)",
        "Retained Agent history",
    ),
    (
        "agent_session_details",
        "Session Details",
        "Inspect session usage, cost, and context budget (SPC m u)",
        "Session Details",
    ),
    (
        "agent_move_to_project",
        "Move to Project…",
        "Move chat to project (SPC m p)",
        "Move to Project",
    ),
    (
        "agent_toggle_help",
        "Keyboard Shortcuts",
        "Keyboard shortcuts (?)",
        "Agent help",
    ),
    (
        "agent_close",
        "Close",
        "Close conversation (q)",
        "Close conversation",
    ),
];

/// Fallback [`EditorSource`] built directly from `Chat::prompt` when `window(65_534)` is not in `Committed`.
struct ChatPromptSource {
    lines: Vec<String>,
    hashes: Vec<u32>,
    top_row: usize,
    caret: Option<Caret>,
    epoch: u32,
}

impl ChatPromptSource {
    fn from_chat(chat: &Chat, visible_rows: u8) -> ChatPromptSource {
        let text = checked_text(&chat.prompt.prompt);
        let lines: Vec<String> = if text.is_empty() {
            vec![String::new()]
        } else {
            text.split('\n').map(str::to_string).collect()
        };
        let hashes: Vec<u32> = lines
            .iter()
            .enumerate()
            .map(|(i, line)| {
                let mut h = DefaultHasher::new();
                i.hash(&mut h);
                line.hash(&mut h);
                h.finish() as u32
            })
            .collect();

        let cursor_row = usize::from(chat.prompt.cursor_line).min(lines.len().saturating_sub(1));
        let vis = usize::from(visible_rows.max(1));
        let max_top = lines.len().saturating_sub(vis);
        let top_row = cursor_row.saturating_sub(vis - 1).min(max_top);

        let shape = match chat.prompt.vim_mode {
            1 => CursorShape::Beam,
            4 => CursorShape::Underline,
            _ => CursorShape::Block,
        };
        let caret = chat.input_focused.then_some(Caret {
            row: cursor_row,
            col: chat.prompt.cursor_col,
            shape,
        });

        let mut eh = DefaultHasher::new();
        text.as_ref().hash(&mut eh);
        chat.prompt.vim_mode.hash(&mut eh);
        chat.input_focused.hash(&mut eh);
        let epoch = (eh.finish() as u32).max(1);

        ChatPromptSource {
            lines,
            hashes,
            top_row,
            caret,
            epoch,
        }
    }
}

impl EditorSource for ChatPromptSource {
    fn row_count(&self) -> usize {
        self.lines.len()
    }

    fn row(&self, index: usize) -> Option<Row<'_>> {
        let line = self.lines.get(index)?;
        Some(Row {
            row_id: (index as u64) + 1,
            content_hash: self.hashes[index],
            row_type: 0,
            text: Cow::Borrowed(line),
            spans: Vec::new(),
            inline_objects: Vec::new(),
        })
    }

    fn row_identity(&self, index: usize) -> Option<(u64, u32)> {
        self.hashes
            .get(index)
            .map(|&hash| ((index as u64) + 1, hash))
    }

    fn top_row(&self) -> usize {
        self.top_row
    }

    fn caret(&self) -> Option<Caret> {
        self.caret
    }

    fn content_epoch(&self) -> u32 {
        self.epoch
    }
}

fn default_roles() -> RoleColors {
    RoleColors::default()
}

fn theme_from_model(model: Presented<'_>, fallback: &RoleColors) -> (RoleColors, EditorTheme) {
    let theme = model.committed.theme();
    if theme.colors().is_empty() {
        return (fallback.clone(), EditorTheme::from_roles(fallback));
    }
    let roles = RoleColors::from_fn(|role| {
        theme
            .color(role.slot())
            .map(crate::editor::theme::rgb24)
            .unwrap_or_else(|| fallback.get(role))
    });
    let slots = GuiTheme {
        slots: theme
            .colors()
            .iter()
            .map(|c| ThemeSlot {
                slot_id: c.slot,
                r: (c.rgb >> 16) as u8,
                g: (c.rgb >> 8) as u8,
                b: c.rgb as u8,
            })
            .collect(),
    };
    let editor_theme = EditorTheme::from_gui_theme(&roles, &slots);
    (roles, editor_theme)
}

#[derive(Clone, Copy)]
enum ComposerIcon {
    Paperclip,
    Cpu,
    ChevronDown,
    ChevronUp,
    DiffPlusMinus,
    Ellipsis,
    ArrowUp,
    StopSquare,
    PlayTriangle,
    ReturnArrow,
    Checkmark,
    Folder,
    FileDoc,
    ServerRack,
    WarningTriangle,
}

fn build_icon(icon: ComposerIcon, box_px: i32, classes: &[&str]) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(box_px)
        .content_height(box_px)
        .valign(gtk::Align::Center)
        .halign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .build();
    for class in classes {
        area.add_css_class(class);
    }
    area.set_draw_func(move |widget, cr, width, height| {
        let rgba = widget.color();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let _ = cr.save();
        cr.scale(f64::from(width) / 16.0, f64::from(height) / 16.0);
        draw_icon(cr, icon);
        let _ = cr.restore();
    });
    area
}

fn draw_icon(cr: &cairo::Context, icon: ComposerIcon) {
    cr.set_line_cap(cairo::LineCap::Round);
    cr.set_line_join(cairo::LineJoin::Round);
    match icon {
        ComposerIcon::Paperclip => {
            // Centered in [1.5..14.5] x [1.5..14.5] with half-stroke clearance.
            cr.set_line_width(1.45);
            cr.move_to(10.0, 5.386);
            cr.line_to(6.293, 9.093);
            cr.arc_negative(
                7.0,
                9.8,
                1.0,
                std::f64::consts::FRAC_PI_4 * 5.0,
                std::f64::consts::FRAC_PI_4,
            );
            cr.line_to(11.414, 6.800);
            cr.arc_negative(
                10.0,
                5.386,
                2.0,
                std::f64::consts::FRAC_PI_4,
                std::f64::consts::FRAC_PI_4 * 5.0,
            );
            cr.line_to(4.879, 7.679);
            cr.arc_negative(
                7.0,
                9.8,
                3.0,
                std::f64::consts::FRAC_PI_4 * 5.0,
                std::f64::consts::FRAC_PI_4,
            );
            cr.line_to(11.221, 9.821);
            let _ = cr.stroke();
        }
        ComposerIcon::Cpu => {
            cr.set_line_width(1.4);
            rounded_rect_path(cr, 3.5, 3.5, 9.0, 9.0, 2.0);
            let _ = cr.stroke();
            for pos in [6.0, 10.0] {
                cr.move_to(pos, 1.0);
                cr.line_to(pos, 3.5);
                let _ = cr.stroke();
                cr.move_to(pos, 12.5);
                cr.line_to(pos, 15.0);
                let _ = cr.stroke();
                cr.move_to(1.0, pos);
                cr.line_to(3.5, pos);
                let _ = cr.stroke();
                cr.move_to(12.5, pos);
                cr.line_to(15.0, pos);
                let _ = cr.stroke();
            }
        }
        ComposerIcon::ChevronDown => {
            cr.set_line_width(1.8);
            cr.move_to(4.0, 6.0);
            cr.line_to(8.0, 10.0);
            cr.line_to(12.0, 6.0);
            let _ = cr.stroke();
        }
        ComposerIcon::ChevronUp => {
            cr.set_line_width(1.8);
            cr.move_to(4.0, 10.0);
            cr.line_to(8.0, 6.0);
            cr.line_to(12.0, 10.0);
            let _ = cr.stroke();
        }
        ComposerIcon::DiffPlusMinus => {
            cr.set_line_width(1.6);
            // Plus at top-left
            cr.move_to(3.0, 5.5);
            cr.line_to(7.5, 5.5);
            let _ = cr.stroke();
            cr.move_to(5.25, 3.25);
            cr.line_to(5.25, 7.75);
            let _ = cr.stroke();
            // Slash
            cr.move_to(11.5, 3.5);
            cr.line_to(4.5, 12.5);
            let _ = cr.stroke();
            // Minus at bottom-right
            cr.move_to(8.5, 11.2);
            cr.line_to(13.0, 11.2);
            let _ = cr.stroke();
        }
        ComposerIcon::Ellipsis => {
            for x in [3.5, 8.0, 12.5] {
                cr.arc(x, 8.0, 1.25, 0.0, std::f64::consts::TAU);
                let _ = cr.fill();
            }
        }
        ComposerIcon::ArrowUp => {
            cr.set_line_width(1.7);
            cr.move_to(8.0, 13.5);
            cr.line_to(8.0, 2.5);
            let _ = cr.stroke();
            cr.move_to(3.5, 7.0);
            cr.line_to(8.0, 2.5);
            cr.line_to(12.5, 7.0);
            let _ = cr.stroke();
        }
        ComposerIcon::StopSquare => {
            rounded_rect_path(cr, 2.8, 2.8, 10.4, 10.4, 1.8);
            let _ = cr.fill();
        }
        ComposerIcon::PlayTriangle => {
            cr.move_to(5.2, 3.6);
            cr.line_to(12.6, 8.0);
            cr.line_to(5.2, 12.4);
            cr.close_path();
            let _ = cr.fill();
        }
        ComposerIcon::ReturnArrow => {
            cr.set_line_width(1.5);
            cr.move_to(3.5, 3.5);
            cr.line_to(3.5, 9.5);
            cr.line_to(12.5, 9.5);
            let _ = cr.stroke();
            cr.move_to(9.5, 6.5);
            cr.line_to(12.5, 9.5);
            cr.line_to(9.5, 12.5);
            let _ = cr.stroke();
        }
        ComposerIcon::Checkmark => {
            cr.set_line_width(1.7);
            cr.move_to(3.0, 8.5);
            cr.line_to(6.2, 11.7);
            cr.line_to(13.0, 4.8);
            let _ = cr.stroke();
        }
        ComposerIcon::Folder => {
            cr.set_line_width(1.5);
            cr.move_to(2.0, 4.5);
            cr.line_to(6.2, 4.5);
            cr.line_to(7.8, 6.0);
            cr.line_to(14.0, 6.0);
            cr.line_to(14.0, 12.5);
            cr.line_to(2.0, 12.5);
            cr.close_path();
            let _ = cr.stroke();
        }
        ComposerIcon::FileDoc => {
            cr.set_line_width(1.5);
            cr.move_to(4.0, 2.5);
            cr.line_to(9.8, 2.5);
            cr.line_to(12.2, 4.9);
            cr.line_to(12.2, 13.5);
            cr.line_to(4.0, 13.5);
            cr.close_path();
            let _ = cr.stroke();
            cr.move_to(9.8, 2.5);
            cr.line_to(9.8, 4.9);
            cr.line_to(12.2, 4.9);
            let _ = cr.stroke();
        }
        ComposerIcon::ServerRack => {
            cr.set_line_width(1.4);
            rounded_rect_path(cr, 2.5, 3.0, 11.0, 4.2, 1.0);
            let _ = cr.stroke();
            rounded_rect_path(cr, 2.5, 8.8, 11.0, 4.2, 1.0);
            let _ = cr.stroke();
            cr.arc(5.0, 5.1, 0.8, 0.0, std::f64::consts::TAU);
            let _ = cr.fill();
            cr.arc(5.0, 10.9, 0.8, 0.0, std::f64::consts::TAU);
            let _ = cr.fill();
        }
        ComposerIcon::WarningTriangle => {
            cr.set_line_width(1.5);
            cr.move_to(8.0, 2.8);
            cr.line_to(13.8, 13.0);
            cr.line_to(2.2, 13.0);
            cr.close_path();
            let _ = cr.stroke();
            cr.move_to(8.0, 6.5);
            cr.line_to(8.0, 9.6);
            let _ = cr.stroke();
            cr.arc(8.0, 11.3, 0.75, 0.0, std::f64::consts::TAU);
            let _ = cr.fill();
        }
    }
}

fn rounded_rect_path(cr: &cairo::Context, x: f64, y: f64, w: f64, h: f64, r: f64) {
    let r = r.min(w / 2.0).min(h / 2.0);
    cr.new_sub_path();
    cr.arc(x + w - r, y + r, r, -std::f64::consts::FRAC_PI_2, 0.0);
    cr.arc(x + w - r, y + h - r, r, 0.0, std::f64::consts::FRAC_PI_2);
    cr.arc(
        x + r,
        y + h - r,
        r,
        std::f64::consts::FRAC_PI_2,
        std::f64::consts::PI,
    );
    cr.arc(
        x + r,
        y + r,
        r,
        std::f64::consts::PI,
        3.0 * std::f64::consts::FRAC_PI_2,
    );
    cr.close_path();
}

#[derive(Default, PartialEq, Eq)]
struct HoverSignature {
    model: Vec<u8>,
    thinking_level: Vec<u8>,
    thinking_options: Vec<ThinkingOption>,
    pending_model_change: Vec<u8>,
    context_label: Option<Vec<u8>>,
    context_detail: Option<Vec<u8>>,
    model_routing: Option<GuiAgentChatModelRouting>,
}

fn changes_button_label<'a>(full: &'a str, compact: &'a str, width_px: f64) -> &'a str {
    if width_px > 0.0 && width_px < 520.0 && !compact.is_empty() {
        compact
    } else {
        full
    }
}

#[derive(PartialEq, Eq)]
struct ChangesSignature {
    offer: u64,
    current_id: u64,
    status_label: Vec<u8>,
    subtitle: Vec<u8>,
    rows: Vec<StructuredListRow>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct FitKey {
    generation: u64,
    columns: u16,
    max_rows: u16,
    proportional: Option<Box<PromptProportionalMetrics>>,
}

#[derive(Clone, Debug)]
struct CachedProportionalTable {
    family: String,
    size_hundredths: i64,
    fallback_narrow_dpt: u16,
    fallback_wide_dpt: u16,
    ascii_advances: [u16; 95],
}

/// Resolves the desktop proportional interface font family used by GTK conversation prose.
/// Follows `gtk-font-name` without bundling or hardcoding a font family, with `sans-serif` fallback.
pub fn resolve_interface_font_family(context: &pango::Context) -> String {
    let raw = gtk::Settings::default()
        .and_then(|settings| settings.gtk_font_name())
        .and_then(|name| {
            let desc = pango::FontDescription::from_string(name.as_str());
            desc.family().map(|f| f.to_string())
        })
        .filter(|f| !f.trim().is_empty())
        .or_else(|| {
            context
                .font_description()
                .and_then(|desc| desc.family().map(|f| f.to_string()))
                .filter(|f| !f.trim().is_empty())
        });
    match raw {
        Some(family) => {
            let trimmed = family.trim();
            if trimmed
                .split(',')
                .any(|part| part.trim().eq_ignore_ascii_case("sans-serif"))
            {
                trimmed.to_string()
            } else {
                format!("{trimmed}, sans-serif")
            }
        }
        None => "sans-serif".to_string(),
    }
}

struct SharedState {
    prompt_source: Option<Rc<ModelSource>>,
    pointer_remainder: ScrollRemainder,
    scroll_remainder_y: f64,
    prompt_presentation: u64,
    window_presentation: Option<u64>,
    last_grid: Option<GridSize>,
    last_width_px: f64,
    last_fit: Option<FitKey>,
    last_visible_rows: u8,
    proportional_cache: Option<CachedProportionalTable>,
    primary_action: Option<PrimaryAction>,
    stop_target: Option<(Vec<u8>, Vec<u8>)>,
    stopping: bool,
    stop_tooltip: String,
    font: FontSpec,
    roles: RoleColors,
    pill_text: String,
    menu_signature: (Vec<ThinkingOption>, Vec<u8>),
    hover_signature: HoverSignature,
    working_folder_signature: Option<GuiAgentChatWorkingFolder>,
    draft_items_signature: (u64, Vec<DraftAttachmentItem>),
    hints_signature: (bool, u8, Vec<ComposerHint>),
    changes_signature: Option<ChangesSignature>,
    changes_full_label: String,
    changes_compact_label: String,
    hover_timer: Option<gtk::glib::SourceId>,
    asset_cache: Option<AssetCache>,
}

/// The native GTK4 agent composer capsule, unified divider-free control bar, model pill + hover card, and action controls.
pub struct AgentComposer {
    root: gtk::Box,
    capsule: gtk::Box,
    editor_view: EditorView,
    preview_popover: Rc<ImagePreviewPopover>,
    placeholder_label: gtk::Label,
    snapshot_chips_box: gtk::FlowBox,
    attach_count_label: gtk::Label,
    attach_btn: gtk::Button,
    attach_menu_popover: gtk::Popover,
    prompt_overlay: gtk::Overlay,
    controls_spacer: gtk::Box,
    working_folder_btn: gtk::MenuButton,
    working_folder_icon_box: gtk::Box,
    working_folder_kind_label: gtk::Label,
    working_folder_name_label: gtk::Label,
    working_folder_remote_label: gtk::Label,
    working_folder_popover: gtk::Popover,
    working_folder_popover_box: gtk::Box,
    model_pill_btn: gtk::Button,
    model_pill_label: gtk::Label,
    model_hover_popover: gtk::Popover,
    model_hover_box: gtk::Box,
    model_hover_keyboard_open: Rc<Cell<bool>>,
    context_pressure_btn: gtk::Button,
    context_pressure_label: gtk::Label,
    overflow_btn: gtk::MenuButton,
    overflow_popover_box: gtk::Box,
    overflow_popover: gtk::Popover,
    changes_btn: gtk::MenuButton,
    changes_label: gtk::Label,
    changes_popover: gtk::Popover,
    changes_header_count: gtk::Label,
    changes_search: gtk::SearchEntry,
    changes_list_box: gtk::Box,
    changes_offer: Rc<Cell<u64>>,
    changes_current_id: Rc<Cell<u64>>,
    changes_rows: Rc<RefCell<Vec<StructuredListRow>>>,
    primary_btn: gtk::Button,
    primary_icon_box: gtk::Box,
    stop_btn: gtk::Button,
    stop_label: gtk::Label,
    pending_model_box: gtk::Box,
    pending_model_label: gtk::Label,
    question_note_label: gtk::Label,
    hints_row: gtk::Box,
    hints_box: gtk::Box,
    drop_hint_label: gtk::Label,
    sink: IntentSink,
    state: Rc<RefCell<SharedState>>,
    showing_continue: Cell<Option<bool>>,
    font_name_handler: Cell<Option<gtk::glib::SignalHandlerId>>,
}

impl Drop for AgentComposer {
    fn drop(&mut self) {
        // Both popovers were parented manually. Detach them while the editor and model button are still alive.
        if let Some(timer) = self.state.borrow_mut().hover_timer.take() {
            timer.remove();
        }
        if let (Some(handler), Some(settings)) =
            (self.font_name_handler.take(), gtk::Settings::default())
        {
            settings.disconnect(handler);
        }
        self.preview_popover.dismiss();
        self.preview_popover.popover().unparent();
        self.model_hover_popover.unparent();
        self.attach_menu_popover.unparent();
    }
}

impl AgentComposer {
    pub fn new(sink: IntentSink) -> AgentComposer {
        let default_role_colors = default_roles();
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::XS as i32)
            .hexpand(true)
            .visible(false)
            .css_classes(["minga-composer"])
            .build();
        root.update_property(&[gtk::accessible::Property::Label("Agent prompt")]);

        let capsule = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .overflow(gtk::Overflow::Hidden)
            .css_classes(["minga-composer-capsule"])
            .build();

        let editor_view = EditorView::new();
        editor_view.set_vexpand(false);
        editor_view.set_hexpand(true);
        editor_view.set_proportional(true);
        let initial_font = FontSpec {
            family: resolve_interface_font_family(&editor_view.pango_context()),
            size_px: f64::from(metrics::TypeStep::Title.px()),
            ..FontSpec::default()
        };
        editor_view.set_font(initial_font.clone());
        editor_view.set_theme(EditorTheme::from_roles(&default_role_colors));
        let preview_popover = ImagePreviewPopover::new(&editor_view);

        let placeholder_label = gtk::Label::builder()
            .label("Ask Minga")
            .xalign(0.0)
            .halign(gtk::Align::Start)
            .valign(gtk::Align::Start)
            .margin_start(metrics::spacing::XS as i32)
            .can_target(false)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-composer-placeholder"])
            .build();

        let prompt_overlay = gtk::Overlay::builder()
            .hexpand(true)
            .css_classes(["minga-composer-editor-wrap"])
            .build();
        prompt_overlay.set_child(Some(&editor_view));
        prompt_overlay.add_overlay(&placeholder_label);

        let controls_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .css_classes(["minga-composer-controls"])
            .build();

        // Attachments button
        let attach_content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .valign(gtk::Align::Center)
            .build();
        attach_content.append(&build_icon(ComposerIcon::Paperclip, ICON_SIZE_ATTACH, &[]));
        let attach_count_label = gtk::Label::builder()
            .visible(false)
            .single_line_mode(true)
            .css_classes(["minga-text-body", "monospace"])
            .build();
        attach_content.append(&attach_count_label);

        let attach_btn = gtk::Button::builder()
            .child(&attach_content)
            .can_focus(false)
            .focus_on_click(false)
            .tooltip_text("Attach files… (images or UTF-8 text snapshots). Right-click to inspect draft attachments.")
            .css_classes(["flat", "minga-composer-attach"])
            .build();
        attach_btn.set_cursor_from_name(Some("pointer"));
        attach_btn.update_property(&[gtk::accessible::Property::Label("Attach files")]);

        // Secondary context menu on right-click keeping Draft attachments inspector reachable.
        let attach_menu_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::HAIRLINE as i32)
            .css_classes(["minga-composer-menu"])
            .build();
        let attach_menu_popover = gtk::Popover::builder()
            .child(&attach_menu_box)
            .has_arrow(false)
            .autohide(true)
            .position(gtk::PositionType::Top)
            .build();
        attach_menu_popover.set_parent(&attach_btn);
        for (cmd, title, a11y) in [
            ("agent_attach_files", "Attach files…", "Attach files"),
            (
                "agent_draft_attachments",
                "Draft attachments",
                "Inspect draft attachments",
            ),
        ] {
            let lbl = gtk::Label::builder()
                .label(title)
                .xalign(0.0)
                .hexpand(true)
                .css_classes(["minga-text-body"])
                .build();
            let item_btn = gtk::Button::builder()
                .child(&lbl)
                .can_focus(false)
                .focus_on_click(false)
                .css_classes(["flat", "minga-composer-menu-item"])
                .build();
            item_btn.set_cursor_from_name(Some("pointer"));
            item_btn.update_property(&[gtk::accessible::Property::Label(a11y)]);
            let sink_cb = sink.clone();
            let pop_weak = attach_menu_popover.downgrade();
            item_btn.connect_clicked(move |_| {
                if let Some(p) = pop_weak.upgrade() {
                    p.popdown();
                }
                sink_cb.action(GuiAction::ExecuteCommand {
                    name: cmd.as_bytes().to_vec(),
                });
            });
            attach_menu_box.append(&item_btn);
        }
        {
            let right_click = gtk::GestureClick::builder().button(3).build();
            let pop_weak = attach_menu_popover.downgrade();
            right_click.connect_pressed(move |gesture, _, _, _| {
                gesture.set_state(gtk::EventSequenceState::Claimed);
                if let Some(p) = pop_weak.upgrade() {
                    p.popup();
                }
            });
            attach_btn.add_controller(right_click);
        }

        let snapshot_chips_box = gtk::FlowBox::builder()
            .selection_mode(gtk::SelectionMode::None)
            .homogeneous(false)
            .max_children_per_line(16)
            .column_spacing(metrics::spacing::XS)
            .row_spacing(metrics::spacing::XS)
            .halign(gtk::Align::Start)
            .hexpand(true)
            .visible(false)
            .css_classes(["minga-draft-snapshots"])
            .build();
        snapshot_chips_box
            .update_property(&[gtk::accessible::Property::Label("Attached text snapshots")]);

        // Working-folder badge + popover (same placement as Home: before the model selector, never next to Send).
        let wf_content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .build();
        let working_folder_icon_box = gtk::Box::builder().valign(gtk::Align::Center).build();
        let wf_text_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(0)
            .valign(gtk::Align::Center)
            .build();
        let working_folder_kind_label = gtk::Label::builder()
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::None)
            .css_classes(["minga-text-body", "minga-chat-folder-kind"])
            .build();
        let working_folder_name_label = gtk::Label::builder()
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .visible(false)
            .css_classes(["minga-text-body", "minga-chat-folder-name"])
            .build();
        let working_folder_remote_label = gtk::Label::builder()
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::None)
            .visible(false)
            .css_classes(["minga-text-small", "minga-chat-folder-remote"])
            .build();
        wf_text_box.append(&working_folder_kind_label);
        wf_text_box.append(&working_folder_name_label);
        wf_text_box.append(&working_folder_remote_label);
        wf_content.append(&working_folder_icon_box);
        wf_content.append(&wf_text_box);

        let working_folder_popover_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .css_classes(["minga-model-hover-content", "minga-chat-folder-popover"])
            .build();
        let working_folder_popover = gtk::Popover::builder()
            .child(&working_folder_popover_box)
            .has_arrow(false)
            .position(gtk::PositionType::Top)
            .autohide(true)
            .css_classes(["minga-model-hover-card", "minga-chat-folder-popover-card"])
            .build();
        let working_folder_btn = gtk::MenuButton::builder()
            .child(&wf_content)
            .popover(&working_folder_popover)
            .visible(false)
            .can_focus(true)
            .hexpand(false)
            .css_classes(["minga-home-target-tag", "minga-chat-folder-badge"])
            .build();
        working_folder_btn.set_cursor_from_name(Some("pointer"));
        working_folder_btn.update_property(&[gtk::accessible::Property::Label("Working folder")]);

        // Model pill button + hover popover card
        let pill_content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing((metrics::spacing::MD - metrics::spacing::PIXEL) as i32)
            .valign(gtk::Align::Center)
            .build();
        pill_content.append(&build_icon(
            ComposerIcon::Cpu,
            ICON_SIZE_PILL_CPU,
            &["minga-model-pill-icon"],
        ));
        let model_pill_label = gtk::Label::builder()
            .label("Agent")
            .xalign(0.0)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-text-body"])
            .build();
        pill_content.append(&model_pill_label);
        pill_content.append(&build_icon(
            ComposerIcon::ChevronDown,
            ICON_SIZE_CHEVRON,
            &["minga-model-pill-chevron"],
        ));

        let model_pill_btn = gtk::Button::builder()
            .child(&pill_content)
            .can_focus(true)
            .focus_on_click(false)
            .hexpand(false)
            .css_classes(["minga-model-pill"])
            .build();
        model_pill_btn.set_cursor_from_name(Some("pointer"));
        model_pill_btn.update_property(&[gtk::accessible::Property::Label("Agent model")]);

        let model_hover_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .css_classes(["minga-model-hover-content"])
            .build();
        model_hover_box.update_property(&[gtk::accessible::Property::Label(
            "Active model route and capabilities",
        )]);
        let model_hover_popover = gtk::Popover::builder()
            .child(&model_hover_box)
            .has_arrow(false)
            .position(gtk::PositionType::Top)
            .autohide(false)
            .css_classes(["minga-model-hover-card"])
            .build();
        model_hover_popover.set_parent(&model_pill_btn);
        let model_hover_keyboard_open = Rc::new(Cell::new(false));

        let context_pressure_label = gtk::Label::builder()
            .label("")
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::None)
            .css_classes(["minga-text-small", "minga-medium", "monospace"])
            .build();
        let context_pressure_btn = gtk::Button::builder()
            .child(&context_pressure_label)
            .visible(false)
            .can_focus(true)
            .focus_on_click(false)
            .hexpand(false)
            .css_classes(["minga-context-pressure"])
            .build();
        context_pressure_btn.set_cursor_from_name(Some("pointer"));
        context_pressure_btn
            .update_property(&[gtk::accessible::Property::Label("Context pressure")]);

        // Thinking / overflow menu button
        let overflow_popover_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::HAIRLINE as i32)
            .css_classes(["minga-composer-menu"])
            .build();
        let overflow_popover = gtk::Popover::builder()
            .child(&overflow_popover_box)
            .has_arrow(false)
            .autohide(true)
            .build();
        let overflow_btn = gtk::MenuButton::builder()
            .child(&build_icon(ComposerIcon::Ellipsis, ICON_SIZE_OVERFLOW, &[]))
            .popover(&overflow_popover)
            .can_focus(false)
            .focus_on_click(false)
            .tooltip_text("More Agent actions: tasks, queue, history, session details, move to project, keys, close")
            .css_classes(["flat", "minga-composer-overflow"])
            .build();
        overflow_btn.set_cursor_from_name(Some("pointer"));
        overflow_btn.update_property(&[gtk::accessible::Property::Label("More Agent actions")]);

        let controls_spacer = gtk::Box::builder().hexpand(true).build();

        // Session Changes control + anchored popover (`:edit_timeline` structured list, #6697).
        let changes_content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .build();
        changes_content.append(&build_icon(
            ComposerIcon::DiffPlusMinus,
            ICON_SIZE_PILL_CPU,
            &["minga-model-pill-icon"],
        ));
        let changes_label = gtk::Label::builder()
            .label("0 files")
            .xalign(0.0)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-text-body"])
            .build();
        changes_content.append(&changes_label);
        changes_content.append(&build_icon(
            ComposerIcon::ChevronUp,
            ICON_SIZE_CHEVRON,
            &["minga-model-pill-chevron"],
        ));

        let changes_popover_root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .build();
        let changes_header_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .css_classes(["minga-composer-changes-popover-header"])
            .build();
        let changes_title = gtk::Label::builder()
            .label("Changes")
            .xalign(0.0)
            .hexpand(true)
            .single_line_mode(true)
            .css_classes(["minga-text-emphasis", "minga-semibold"])
            .build();
        let changes_header_count = gtk::Label::builder()
            .label("")
            .single_line_mode(true)
            .css_classes(["minga-text-small", "minga-muted"])
            .build();
        changes_header_row.append(&changes_title);
        changes_header_row.append(&changes_header_count);

        let changes_search = gtk::SearchEntry::builder()
            .placeholder_text("Filter files\u{2026}")
            .hexpand(true)
            .css_classes(["minga-composer-changes-search", "minga-text-body"])
            .build();

        let changes_list_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::HAIRLINE as i32)
            .css_classes(["minga-composer-changes-list"])
            .build();
        let changes_scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .max_content_height(300)
            .propagate_natural_height(true)
            .hexpand(true)
            .child(&changes_list_box)
            .build();

        let changes_footer = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .css_classes(["minga-composer-changes-footer"])
            .build();
        let footer_btn_content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .build();
        footer_btn_content.append(
            &gtk::Label::builder()
                .label("All files")
                .xalign(0.0)
                .hexpand(true)
                .css_classes(["minga-text-body", "minga-medium"])
                .build(),
        );
        footer_btn_content.append(
            &gtk::Label::builder()
                .label("] F")
                .css_classes(["minga-text-small", "monospace", "minga-muted"])
                .build(),
        );
        let changes_footer_btn = gtk::Button::builder()
            .child(&footer_btn_content)
            .hexpand(true)
            .can_focus(false)
            .focus_on_click(false)
            .tooltip_text("Search all Agent changed files (] F)")
            .css_classes(["flat", "minga-composer-menu-item"])
            .build();
        changes_footer_btn.set_cursor_from_name(Some("pointer"));
        changes_footer_btn.update_property(&[gtk::accessible::Property::Label(
            "Search all Agent changed files",
        )]);
        changes_footer.append(&changes_footer_btn);

        changes_popover_root.append(&changes_header_row);
        changes_popover_root.append(&changes_search);
        changes_popover_root.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        changes_popover_root.append(&changes_scroller);
        changes_popover_root.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        changes_popover_root.append(&changes_footer);

        let changes_popover = gtk::Popover::builder()
            .child(&changes_popover_root)
            .has_arrow(false)
            .position(gtk::PositionType::Top)
            .autohide(true)
            .css_classes(["minga-model-hover-card", "minga-chat-changes-popover-card"])
            .build();
        let changes_btn = gtk::MenuButton::builder()
            .child(&changes_content)
            .popover(&changes_popover)
            .visible(false)
            .can_focus(false)
            .focus_on_click(false)
            .tooltip_text("Session file changes (] F to search all)")
            .css_classes(["minga-composer-changes-btn"])
            .build();
        changes_btn.set_cursor_from_name(Some("pointer"));
        changes_btn.update_property(&[gtk::accessible::Property::Label("Session changes")]);

        let changes_offer = Rc::new(Cell::new(0u64));
        let changes_current_id = Rc::new(Cell::new(0u64));
        let changes_rows: Rc<RefCell<Vec<StructuredListRow>>> = Rc::new(RefCell::new(Vec::new()));

        {
            let sink = sink.clone();
            let offer_cell = Rc::clone(&changes_offer);
            let popover_weak = changes_popover.downgrade();
            changes_footer_btn.connect_clicked(move |_| {
                let offer = offer_cell.get();
                if offer != 0 {
                    if let Some(pop) = popover_weak.upgrade() {
                        pop.popdown();
                    }
                    sink.action(GuiAction::SurfaceAction {
                        surface_id: StructuredListSurface::EditTimeline.to_wire(),
                        offer,
                        action_id: b"browse_files".to_vec(),
                        row_id: 0,
                    });
                }
            });
        }
        {
            let sink = sink.clone();
            let offer_cell = Rc::clone(&changes_offer);
            let current_cell = Rc::clone(&changes_current_id);
            let rows_ref = Rc::clone(&changes_rows);
            let list_box = changes_list_box.clone();
            let popover_weak = changes_popover.downgrade();
            changes_search.connect_search_changed(move |entry| {
                let query = entry.text();
                rebuild_changes_rows(
                    &list_box,
                    &rows_ref.borrow(),
                    offer_cell.get(),
                    current_cell.get(),
                    query.as_str(),
                    &offer_cell,
                    &popover_weak,
                    &sink,
                );
            });
        }
        {
            let search = changes_search.clone();
            changes_popover.connect_closed(move |_| {
                if !search.text().is_empty() {
                    search.set_text("");
                }
            });
        }

        // Primary Send / Queue / Continue button
        let primary_icon_box = gtk::Box::builder()
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Center)
            .build();
        primary_icon_box.append(&build_icon(ComposerIcon::ArrowUp, ICON_SIZE_ACTION, &[]));
        let primary_btn = gtk::Button::builder()
            .child(&primary_icon_box)
            .can_focus(false)
            .focus_on_click(false)
            .sensitive(false)
            .tooltip_text("Send (\u{21a9})")
            .css_classes(["minga-composer-action", "minga-composer-primary"])
            .build();
        primary_btn.set_cursor_from_name(Some("pointer"));
        primary_btn.update_property(&[gtk::accessible::Property::Label("Send")]);

        // Stop button
        let stop_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .valign(gtk::Align::Center)
            .build();
        stop_box.append(&build_icon(ComposerIcon::StopSquare, ICON_SIZE_STOP, &[]));
        let stop_label = gtk::Label::builder()
            .label("Stopping...")
            .single_line_mode(true)
            .visible(false)
            .css_classes(["minga-text-small", "minga-semibold"])
            .build();
        stop_box.append(&stop_label);
        let stop_btn = gtk::Button::builder()
            .child(&stop_box)
            .can_focus(false)
            .focus_on_click(false)
            .visible(false)
            .tooltip_text("Stop")
            .css_classes(["minga-composer-action", "minga-composer-stop"])
            .build();
        stop_btn.set_cursor_from_name(Some("pointer"));
        stop_btn.update_property(&[gtk::accessible::Property::Label("Stop")]);

        controls_row.append(&attach_btn);
        controls_row.append(&working_folder_btn);
        controls_row.append(&model_pill_btn);
        controls_row.append(&context_pressure_btn);
        controls_row.append(&overflow_btn);
        controls_row.append(&controls_spacer);
        controls_row.append(&changes_btn);
        controls_row.append(&primary_btn);
        controls_row.append(&stop_btn);

        capsule.append(&prompt_overlay);
        capsule.append(&snapshot_chips_box);
        capsule.append(&controls_row);

        // Below capsule: pending model change, question queue note, focused composer hints + quiet drop hint
        let pending_model_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .visible(false)
            .css_classes(["minga-composer-note"])
            .build();
        pending_model_box.append(&build_icon(ComposerIcon::ReturnArrow, ICON_SIZE_NOTE, &[]));
        let pending_model_label = gtk::Label::builder()
            .xalign(0.0)
            .hexpand(true)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-text-small"])
            .build();
        pending_model_box.append(&pending_model_label);

        let question_note_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .visible(false)
            .css_classes(["minga-composer-note", "minga-text-small"])
            .build();

        let hints_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .hexpand(true)
            .visible(false)
            .css_classes(["minga-composer-hints-row"])
            .build();

        let hints_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .visible(false)
            .css_classes(["minga-composer-hints"])
            .build();
        hints_box.update_property(&[gtk::accessible::Property::Label("Composer keys")]);

        let hints_spacer = gtk::Box::builder().hexpand(true).build();
        let drop_hint_label = gtk::Label::builder()
            .label("Drop images or text files")
            .xalign(1.0)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .visible(false)
            .css_classes(["minga-composer-drop-hint", "minga-text-small"])
            .build();
        drop_hint_label.update_property(&[gtk::accessible::Property::Label(
            "Drop images or eligible UTF-8 text files onto the conversation to attach",
        )]);

        hints_row.append(&hints_box);
        hints_row.append(&hints_spacer);
        hints_row.append(&drop_hint_label);

        root.append(&capsule);
        root.append(&pending_model_box);
        root.append(&question_note_label);
        root.append(&hints_row);

        let state = Rc::new(RefCell::new(SharedState {
            prompt_source: None,
            pointer_remainder: ScrollRemainder::default(),
            scroll_remainder_y: 0.0,
            prompt_presentation: 0,
            window_presentation: None,
            last_grid: None,
            last_width_px: 0.0,
            last_fit: None,
            last_visible_rows: 1,
            proportional_cache: None,
            primary_action: None,
            stop_target: None,
            stopping: false,
            stop_tooltip: "Stop".to_string(),
            font: initial_font,
            roles: default_role_colors,
            pill_text: "Agent".to_string(),
            menu_signature: (Vec::new(), Vec::new()),
            hover_signature: HoverSignature::default(),
            working_folder_signature: None,
            draft_items_signature: (0, Vec::new()),
            hints_signature: (false, 0, Vec::new()),
            changes_signature: None,
            changes_full_label: String::new(),
            changes_compact_label: String::new(),
            hover_timer: None,
            asset_cache: None,
        }));

        // Wire button signals
        {
            let sink = sink.clone();
            attach_btn.connect_clicked(move |_| {
                sink.action(GuiAction::ExecuteCommand {
                    name: b"agent_attach_files".to_vec(),
                });
            });
        }
        {
            let sink = sink.clone();
            let popover_weak = model_hover_popover.downgrade();
            let shared = Rc::clone(&state);
            let kb_open = Rc::clone(&model_hover_keyboard_open);
            model_pill_btn.connect_clicked(move |_| {
                if let Some(id) = shared.borrow_mut().hover_timer.take() {
                    id.remove();
                }
                kb_open.set(false);
                if let Some(popover) = popover_weak.upgrade() {
                    popover.set_autohide(false);
                    popover.popdown();
                }
                sink.action(GuiAction::ExecuteCommand {
                    name: b"agent_pick_model".to_vec(),
                });
            });
        }
        {
            let sink = sink.clone();
            let popover_weak = model_hover_popover.downgrade();
            let shared = Rc::clone(&state);
            let kb_open = Rc::clone(&model_hover_keyboard_open);
            context_pressure_btn.connect_clicked(move |_| {
                if let Some(id) = shared.borrow_mut().hover_timer.take() {
                    id.remove();
                }
                kb_open.set(false);
                if let Some(popover) = popover_weak.upgrade() {
                    popover.set_autohide(false);
                    popover.popdown();
                }
                sink.action(GuiAction::ExecuteCommand {
                    name: b"agent_session_details".to_vec(),
                });
            });
        }
        {
            let kb_open = Rc::clone(&model_hover_keyboard_open);
            let popover_weak = model_hover_popover.downgrade();
            model_hover_popover.connect_closed(move |_| {
                kb_open.set(false);
                if let Some(popover) = popover_weak.upgrade() {
                    popover.set_autohide(false);
                }
            });
        }
        {
            let keys = gtk::EventControllerKey::new();
            let shared = Rc::clone(&state);
            let popover_weak = model_hover_popover.downgrade();
            let kb_open = Rc::clone(&model_hover_keyboard_open);
            let pill_weak = model_pill_btn.downgrade();
            keys.connect_key_pressed(move |_, keyval, _, mods| {
                if is_model_pill_toggle_key(keyval, mods) {
                    if let Some(id) = shared.borrow_mut().hover_timer.take() {
                        id.remove();
                    }
                    if let Some(popover) = popover_weak.upgrade() {
                        toggle_model_popover(&popover, &kb_open);
                    }
                    return gtk::glib::Propagation::Stop;
                }
                if let Some(popover) = popover_weak.upgrade()
                    && let Some(pill) = pill_weak.upgrade()
                    && dismiss_kb_model_popover(&popover, &kb_open, &pill, keyval, mods)
                {
                    return gtk::glib::Propagation::Stop;
                }
                gtk::glib::Propagation::Proceed
            });
            model_pill_btn.add_controller(keys);
        }
        {
            let keys = gtk::EventControllerKey::new();
            let popover_weak = model_hover_popover.downgrade();
            let kb_open = Rc::clone(&model_hover_keyboard_open);
            let pill_weak = model_pill_btn.downgrade();
            keys.connect_key_pressed(move |_, keyval, _, mods| {
                if let Some(popover) = popover_weak.upgrade()
                    && let Some(pill) = pill_weak.upgrade()
                    && dismiss_kb_model_popover(&popover, &kb_open, &pill, keyval, mods)
                {
                    return gtk::glib::Propagation::Stop;
                }
                gtk::glib::Propagation::Proceed
            });
            model_hover_popover.add_controller(keys);
        }
        {
            let motion = gtk::EventControllerMotion::new();
            let shared = Rc::clone(&state);
            let popover_weak = model_hover_popover.downgrade();
            let kb_open = Rc::clone(&model_hover_keyboard_open);
            motion.connect_enter(move |_, _, _| {
                if let Some(id) = shared.borrow_mut().hover_timer.take() {
                    id.remove();
                }
                let animations_on = gtk::Settings::default()
                    .map(|s| s.is_gtk_enable_animations())
                    .unwrap_or(true);
                if !animations_on {
                    if let Some(popover) = popover_weak.upgrade() {
                        if !kb_open.get() {
                            popover.set_autohide(false);
                        }
                        popover.popup();
                    }
                    return;
                }
                let shared_inner = Rc::clone(&shared);
                let pop_inner = popover_weak.clone();
                let kb_inner = Rc::clone(&kb_open);
                let source_id = gtk::glib::timeout_add_local_once(
                    std::time::Duration::from_millis(350),
                    move || {
                        shared_inner.borrow_mut().hover_timer = None;
                        if let Some(popover) = pop_inner.upgrade() {
                            if !kb_inner.get() {
                                popover.set_autohide(false);
                            }
                            popover.popup();
                        }
                    },
                );
                shared.borrow_mut().hover_timer = Some(source_id);
            });
            let shared_leave = Rc::clone(&state);
            let popover_leave = model_hover_popover.downgrade();
            let kb_leave = Rc::clone(&model_hover_keyboard_open);
            motion.connect_leave(move |_| {
                if let Some(id) = shared_leave.borrow_mut().hover_timer.take() {
                    id.remove();
                }
                if !kb_leave.get()
                    && let Some(popover) = popover_leave.upgrade()
                {
                    popover.popdown();
                }
            });
            model_pill_btn.add_controller(motion);
        }
        {
            let sink = sink.clone();
            let shared = Rc::clone(&state);
            primary_btn.connect_clicked(move |_| {
                let action = shared.borrow().primary_action.clone();
                if let Some(action) = action {
                    sink.action(action.into_gui_action());
                }
            });
        }
        {
            let sink = sink.clone();
            let shared = Rc::clone(&state);
            stop_btn.connect_clicked(move |_| {
                let (stopping, target) = {
                    let s = shared.borrow();
                    (s.stopping, s.stop_target.clone())
                };
                if !stopping && let Some((session_id, request_id)) = target {
                    sink.action(GuiAction::AgentStopTurn {
                        session_id,
                        request_id,
                    });
                }
            });
        }

        // Wire EditorView grid/width fit -> AgentPromptFit
        {
            let sink = sink.clone();
            let shared = Rc::clone(&state);
            let view_weak = editor_view.downgrade();
            editor_view.connect_grid_size(move |grid| {
                let Some(view) = view_weak.upgrade() else {
                    return;
                };
                let mut s = shared.borrow_mut();
                s.last_grid = Some(grid);
                let w = f64::from(view.width());
                if w > 0.0 {
                    s.last_width_px = w;
                }
                maybe_report_fit(&mut s, &view.pango_context(), &sink);
            });
        }
        {
            let sink = sink.clone();
            let shared = Rc::clone(&state);
            let view_weak = editor_view.downgrade();
            let changes_label_weak = changes_label.downgrade();
            editor_view.connect_width_changed(move |width_px| {
                let Some(view) = view_weak.upgrade() else {
                    return;
                };
                let label_text = {
                    let mut s = shared.borrow_mut();
                    s.last_width_px = width_px;
                    maybe_report_fit(&mut s, &view.pango_context(), &sink);
                    changes_button_label(&s.changes_full_label, &s.changes_compact_label, width_px)
                        .to_string()
                };
                if let Some(lbl) = changes_label_weak.upgrade()
                    && !label_text.is_empty()
                {
                    lbl.set_label(&label_text);
                }
            });
        }

        // Watch desktop interface font (`gtk-font-name`) so composer draft and metrics follow live changes.
        let font_name_handler = gtk::Settings::default().map(|settings| {
            let sink = sink.clone();
            let shared = Rc::clone(&state);
            let view_weak = editor_view.downgrade();
            let root_weak = root.downgrade();
            settings.connect_gtk_font_name_notify(move |_| {
                let Some(view) = view_weak.upgrade() else {
                    return;
                };
                let context = view.pango_context();
                let family = resolve_interface_font_family(&context);
                let (next_font, visible_rows) = {
                    let mut s = shared.borrow_mut();
                    if s.font.family == family {
                        return;
                    }
                    s.font.family = family;
                    s.proportional_cache = None;
                    (s.font.clone(), s.last_visible_rows)
                };
                view.set_font(next_font.clone());
                if root_weak.upgrade().is_some_and(|r| r.is_visible()) {
                    let cell_metrics = CellMetrics::measure(&context, &next_font);
                    let height_px = (f64::from(visible_rows) * cell_metrics.pitch)
                        .ceil()
                        .max(1.0) as i32;
                    view.set_height_request(height_px);
                }
                let mut s = shared.borrow_mut();
                let w = f64::from(view.width());
                if w > 0.0 {
                    s.last_width_px = w;
                }
                maybe_report_fit(&mut s, &context, &sink);
            })
        });

        // Wire EditorView inline object capsule clicks, drags, menus, and hover previews (#5300).
        {
            let sink = sink.clone();
            let shared = Rc::clone(&state);
            let popover = Rc::clone(&preview_popover);
            let view_weak = editor_view.downgrade();
            editor_view.connect_inline_object(move |event| match event {
                InlineObjectEvent::Open { object_id } => {
                    if popover.active_object_id() == Some(*object_id) && popover.is_focused() {
                        popover.dismiss();
                    } else if let Some(view) = view_weak.upgrade() {
                        let _ =
                            show_preview_inner(&view, &popover, &shared, &sink, *object_id, true);
                    }
                }
                InlineObjectEvent::Remove { object_id } => {
                    popover.dismiss();
                    sink.action(GuiAction::InlineObjectAction {
                        object_id: *object_id,
                        operation: InlineObjectOperation::Remove,
                    });
                }
                InlineObjectEvent::Menu { object_id } => {
                    popover.dismiss();
                    sink.action(GuiAction::InlineObjectAction {
                        object_id: *object_id,
                        operation: InlineObjectOperation::Menu,
                    });
                }
                InlineObjectEvent::Move { object_id, cell } => {
                    popover.dismiss();
                    if let Some(pos) = resolve_text_position(&shared.borrow(), *cell) {
                        sink.action(GuiAction::InlineObjectAction {
                            object_id: *object_id,
                            operation: InlineObjectOperation::Move(pos),
                        });
                    }
                }
                InlineObjectEvent::HoverChanged(hover) => {
                    if let Some(h) = hover
                        && h.kind == CapsuleKind::Image
                    {
                        let object_id = h.object_id;
                        let view_w = view_weak.clone();
                        let pop_inner = Rc::clone(&popover);
                        let shared_inner = Rc::clone(&shared);
                        let sink_inner = sink.clone();
                        popover.set_capsule_hovered(true, Some(object_id), move || {
                            if let Some(view) = view_w.upgrade() {
                                let _ = show_preview_inner(
                                    &view,
                                    &pop_inner,
                                    &shared_inner,
                                    &sink_inner,
                                    object_id,
                                    false,
                                );
                            }
                        });
                    } else {
                        popover.set_capsule_hovered(false, None, || {});
                    }
                }
            });
        }

        // Wire EditorView pointer -> editor_text_event / AgentPromptScroll / FocusWindow
        {
            let sink = sink.clone();
            let shared = Rc::clone(&state);
            let popover = Rc::clone(&preview_popover);
            let root_weak = root.downgrade();
            editor_view.connect_pointer(move |event| {
                if let PointerEvent::Scroll {
                    dy, unit, pitch, ..
                } = event
                {
                    popover.dismiss();
                    let mut s = shared.borrow_mut();
                    let generation = s.prompt_presentation;
                    if generation == 0 {
                        return;
                    }
                    let rows = match unit {
                        gdk::ScrollUnit::Surface => dy / pitch.max(1.0),
                        _ => dy * WHEEL_STEP,
                    };
                    s.scroll_remainder_y += rows;
                    let whole = s.scroll_remainder_y.trunc();
                    s.scroll_remainder_y -= whole;
                    if whole != 0.0 {
                        let delta = whole.clamp(f64::from(i32::MIN), f64::from(i32::MAX)) as i32;
                        sink.action(GuiAction::AgentPromptScroll {
                            window_id: PROMPT_WINDOW_ID,
                            generation,
                            delta_rows: delta,
                        });
                    }
                    return;
                }
                if matches!(event, PointerEvent::Press { .. }) && !popover.is_focused() {
                    popover.dismiss();
                }

                let (intents, generation) = {
                    let mut s = shared.borrow_mut();
                    let generation = s.prompt_presentation;
                    let Some(source) = s.prompt_source.clone() else {
                        return;
                    };
                    (
                        translate(
                            event,
                            &source,
                            PaneOrigin::default(),
                            &mut s.pointer_remainder,
                        ),
                        generation,
                    )
                };

                for intent in intents {
                    match intent {
                        PointerIntent::Text(ev) => {
                            sink.editor_text(ev);
                        }
                        PointerIntent::Mouse(ev) => {
                            if let PointerEvent::Press { button, .. } = event
                                && *button == gdk::BUTTON_PRIMARY
                                && generation != 0
                            {
                                sink.action(GuiAction::FocusWindow {
                                    window_id: PROMPT_WINDOW_ID,
                                    generation,
                                });
                            } else {
                                sink.mouse(ev);
                            }
                        }
                        PointerIntent::Command(name) => {
                            sink.action(GuiAction::ExecuteCommand {
                                name: name.into_bytes(),
                            });
                        }
                        PointerIntent::PastePrimary => {
                            let Some(root_ref) = root_weak.upgrade() else {
                                continue;
                            };
                            let sink = sink.clone();
                            let clipboard = root_ref.display().primary_clipboard();
                            clipboard.read_text_async(
                                None::<&gtk::gio::Cancellable>,
                                move |text| {
                                    if let Ok(Some(text)) = text
                                        && !text.is_empty()
                                    {
                                        sink.paste(&text);
                                    }
                                },
                            );
                        }
                        PointerIntent::Scroll { .. } | PointerIntent::Pan { .. } => {}
                    }
                }
            });
        }

        // Update pill Pango attributes on backdrop changes
        {
            let pill_label = model_pill_label.clone();
            let shared = Rc::clone(&state);
            model_pill_btn.connect_state_flags_changed(move |btn, previous| {
                let was = previous.contains(gtk::StateFlags::BACKDROP);
                let now = btn.state_flags().contains(gtk::StateFlags::BACKDROP);
                if was != now {
                    let s = shared.borrow();
                    apply_pill_attrs(&pill_label, &s.pill_text, &s.roles, now);
                }
            });
        }

        let composer = AgentComposer {
            root,
            capsule,
            editor_view,
            preview_popover,
            placeholder_label,
            snapshot_chips_box,
            attach_count_label,
            attach_btn,
            attach_menu_popover,
            prompt_overlay,
            controls_spacer,
            working_folder_btn,
            working_folder_icon_box,
            working_folder_kind_label,
            working_folder_name_label,
            working_folder_remote_label,
            working_folder_popover,
            working_folder_popover_box,
            model_pill_btn,
            model_pill_label,
            model_hover_popover,
            model_hover_box,
            model_hover_keyboard_open,
            context_pressure_btn,
            context_pressure_label,
            overflow_btn,
            overflow_popover_box,
            overflow_popover,
            changes_btn,
            changes_label,
            changes_popover,
            changes_header_count,
            changes_search,
            changes_list_box,
            changes_offer,
            changes_current_id,
            changes_rows,
            primary_btn,
            primary_icon_box,
            stop_btn,
            stop_label,
            pending_model_box,
            pending_model_label,
            question_note_label,
            hints_row,
            hints_box,
            drop_hint_label,
            sink,
            state,
            showing_continue: Cell::new(None),
            font_name_handler: Cell::new(font_name_handler),
        };
        composer.rebuild_overflow_menu(&[], b"");
        composer
    }

    pub fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    pub fn editor_view(&self) -> &EditorView {
        &self.editor_view
    }

    pub fn preview_popover(&self) -> &Rc<ImagePreviewPopover> {
        &self.preview_popover
    }

    /// Connects the shared asset/thumbnail cache so image capsules show thumbnails and the preview popover updates live as decoding completes.
    pub fn set_asset_cache(&self, cache: AssetCache) {
        self.state.borrow_mut().asset_cache = Some(cache.clone());
        self.editor_view
            .set_asset_cache(PROMPT_WINDOW_ID, cache.clone());
        self.preview_popover.bind_cache(cache);
    }

    /// Opens the image preview popover for `object_id` (hover when `!focused`, `K` when `focused`).
    pub fn show_inline_object_preview(&self, object_id: u32, focused: bool) -> bool {
        show_preview_inner(
            &self.editor_view,
            &self.preview_popover,
            &self.state,
            &self.sink,
            object_id,
            focused,
        )
    }

    /// Dismisses any open inline object preview popover and clears pending hover timers.
    pub fn dismiss_inline_object_preview(&self) {
        self.preview_popover.dismiss();
    }

    /// Handles a window-level key press against the preview popover (`Return` opens, `x` removes, `Escape` dismisses when focused; any key closes an unfocused hover popover without consuming it).
    pub fn handle_preview_key(&self, keyval: gdk::Key, mods: gdk::ModifierType) -> bool {
        self.preview_popover.handle_key(keyval, mods)
    }

    /// Routes window-level capture keys while the Session Changes popover is open so typing reaches its inline filter entry and `Escape` dismisses it cleanly without leaking to the BEAM.
    pub fn handle_changes_popover_key(&self, keyval: gdk::Key) -> Option<gtk::glib::Propagation> {
        if !self.changes_popover.is_visible() {
            return None;
        }
        if keyval == gdk::Key::Escape {
            self.changes_popover.popdown();
            return Some(gtk::glib::Propagation::Stop);
        }
        Some(gtk::glib::Propagation::Proceed)
    }

    /// Routes window-level capture keys while the keyboard-opened model inspection popover is open.
    ///
    /// Plain `Escape`, `q`, and `Q` dismiss the popover and return focus to `model_pill_btn`.
    /// Chords (`Ctrl`/`Alt`/`Super`) and mouse-hover-only popovers (`kb_open == false`) are never swallowed.
    pub fn handle_model_popover_key(
        &self,
        keyval: gdk::Key,
        mods: gdk::ModifierType,
    ) -> Option<gtk::glib::Propagation> {
        if dismiss_kb_model_popover(
            &self.model_hover_popover,
            &self.model_hover_keyboard_open,
            &self.model_pill_btn,
            keyval,
            mods,
        ) {
            Some(gtk::glib::Propagation::Stop)
        } else {
            None
        }
    }

    /// Handles window-level capture keys when the active model pill has keyboard focus.
    ///
    /// Plain `k`, `K`, `i`, `I`, `Menu`, and `F10` toggle the inspection popover with `autohide(true)`.
    pub fn handle_model_pill_key(
        &self,
        keyval: gdk::Key,
        mods: gdk::ModifierType,
    ) -> Option<gtk::glib::Propagation> {
        if !self.root.is_visible()
            || !self.model_pill_btn.is_visible()
            || (!self.model_pill_btn.has_focus() && !self.model_pill_btn.is_focus())
        {
            return None;
        }
        if is_model_pill_toggle_key(keyval, mods) {
            if let Some(id) = self.state.borrow_mut().hover_timer.take() {
                id.remove();
            }
            toggle_model_popover(&self.model_hover_popover, &self.model_hover_keyboard_open);
            return Some(gtk::glib::Propagation::Stop);
        }
        None
    }

    /// Maps a snapped composer grid cell to a wire [`TextPosition`] for `drop_files`, `drop_image_data`, or `Move`.
    pub fn text_position_for_cell(&self, cell: PointerCell) -> Option<TextPosition> {
        resolve_text_position(&self.state.borrow(), cell)
    }

    /// Returns the committed prompt presentation generation (0 when absent).
    pub fn prompt_presentation(&self) -> u64 {
        self.state.borrow().prompt_presentation
    }

    /// Returns whether the composer holds a committed presentation that can accept drops.
    pub fn has_presentation(&self) -> bool {
        let state = self.state.borrow();
        let Some(source) = state.prompt_source.as_ref() else {
            return false;
        };
        source
            .presentation_id()
            .or((state.prompt_presentation != 0).then_some(state.prompt_presentation))
            .is_some()
    }

    /// Maps the composer's committed cursor to a wire [`TextPosition`] so transcript drops carry the release-time composer presentation for editor validation, returning `None` if the draft is scrolled away from its cursor.
    pub fn cursor_text_position(&self) -> Option<TextPosition> {
        resolve_cursor_text_position(&self.state.borrow())
    }

    /// Draws a static 2 pt drop landing caret at the exact committed composer cursor (independent of input focus), or clears it when the cursor is absent from the presented rows.
    pub fn show_cursor_drop_caret(&self) -> bool {
        let cell = {
            let state = self.state.borrow();
            let has_pres = state
                .prompt_source
                .as_ref()
                .and_then(|s| s.presentation_id())
                .or((state.prompt_presentation != 0).then_some(state.prompt_presentation))
                .is_some();
            if has_pres {
                state
                    .prompt_source
                    .as_ref()
                    .and_then(|src| src.prompt_cursor_cell())
            } else {
                None
            }
        };
        if let Some((row, col)) = cell {
            self.editor_view.set_drop_caret_at_cell(row, col);
            true
        } else {
            self.editor_view.clear_drop_caret();
            false
        }
    }

    pub fn overflow_menu_button(&self) -> &gtk::MenuButton {
        &self.overflow_btn
    }

    pub fn model_hover_popover(&self) -> &gtk::Popover {
        &self.model_hover_popover
    }

    pub fn context_pressure_button(&self) -> &gtk::Button {
        &self.context_pressure_btn
    }

    pub fn model_pill_button(&self) -> &gtk::Button {
        &self.model_pill_btn
    }

    pub fn is_open(&self) -> bool {
        self.root.is_visible()
    }

    /// Calls `callback` with the composer `EditorView` and caret cell whenever its caret moves.
    pub fn connect_caret(&self, callback: impl Fn(&EditorView, Option<gdk::Rectangle>) + 'static) {
        let view_weak = self.editor_view.downgrade();
        self.editor_view.connect_caret_moved(move |rect| {
            if let Some(view) = view_weak.upgrade() {
                callback(&view, rect);
            }
        });
    }

    /// Sets the composer font metrics while keeping the desktop proportional interface family and `14 pt` `#5576` prose size.
    pub fn set_font(&self, mut font: FontSpec) {
        let context = self.editor_view.pango_context();
        font.family = resolve_interface_font_family(&context);
        font.size_px = f64::from(metrics::TypeStep::Title.px());
        let visible_rows = {
            let mut state = self.state.borrow_mut();
            if state.font == font {
                return;
            }
            state.font = font.clone();
            state.proportional_cache = None;
            state.last_visible_rows
        };
        self.editor_view.set_font(font.clone());
        if self.root.is_visible() {
            let cell_metrics = CellMetrics::measure(&context, &font);
            let height_px = (f64::from(visible_rows) * cell_metrics.pitch)
                .ceil()
                .max(1.0) as i32;
            self.editor_view.set_height_request(height_px);
        }
        let mut state = self.state.borrow_mut();
        let w = f64::from(self.editor_view.width());
        if w > 0.0 {
            state.last_width_px = w;
        }
        maybe_report_fit(&mut state, &context, &self.sink);
    }

    /// Returns the live, visible, sensitive model pill button when reachable by `F6` panel cycling.
    pub fn model_pill_focus_button(&self) -> Option<gtk::Button> {
        if self.root.is_visible()
            && self.model_pill_btn.is_visible()
            && self.model_pill_btn.is_sensitive()
            && self.model_pill_btn.is_mapped()
        {
            Some(self.model_pill_btn.clone())
        } else {
            None
        }
    }

    /// Returns the live, visible, sensitive context pressure cue button when reachable by `F6` panel cycling.
    pub fn context_pressure_focus_button(&self) -> Option<gtk::Button> {
        if self.root.is_visible()
            && self.context_pressure_btn.is_visible()
            && self.context_pressure_btn.is_sensitive()
            && self.context_pressure_btn.is_mapped()
        {
            Some(self.context_pressure_btn.clone())
        } else {
            None
        }
    }

    /// Returns the live, visible, sensitive working-folder badge when present (including in disconnected chats).
    pub fn working_folder_button(&self) -> Option<gtk::MenuButton> {
        if self.root.is_visible()
            && self.working_folder_btn.is_visible()
            && self.working_folder_btn.is_sensitive()
        {
            Some(self.working_folder_btn.clone())
        } else {
            None
        }
    }

    /// Updates the editor theme and role colors used inside the composer.
    pub fn set_theme(&self, roles: RoleColors, editor_theme: EditorTheme) {
        let (pill_text, is_backdrop) = {
            let mut state = self.state.borrow_mut();
            state.roles = roles;
            let is_backdrop = self
                .model_pill_btn
                .state_flags()
                .contains(gtk::StateFlags::BACKDROP);
            (state.pill_text.clone(), is_backdrop)
        };
        self.editor_view.set_theme(editor_theme);
        apply_pill_attrs(
            &self.model_pill_label,
            &pill_text,
            &self.state.borrow().roles,
            is_backdrop,
        );
    }

    /// Draws or clears the input method preedit inside the composer `EditorView`.
    pub fn set_preedit(&self, preedit: Option<Preedit>) {
        self.editor_view.set_preedit(preedit);
    }

    /// Enables or disables caret glide and blink animations.
    pub fn set_caret_animation(&self, enabled: bool) {
        self.editor_view.set_caret_animation(enabled);
        self.editor_view.set_caret_blink(enabled);
    }

    /// Presents the composer from the published model.
    pub fn present(&self, model: Presented<'_>) {
        let chat = model.committed.conversation().chat();
        let prompt_source = model.committed.window(PROMPT_WINDOW_ID).map(|window| {
            Rc::new(ModelSource::new(
                window,
                model.chrome.window(PROMPT_WINDOW_ID),
            ))
        });
        let (roles, editor_theme) = theme_from_model(model, &self.state.borrow().roles);
        let cursor_animation = model.chrome.cursor_animation().unwrap_or(true);
        let edit_timeline = model
            .chrome
            .structured_list(StructuredListSurface::EditTimeline)
            .filter(|list| list.visible());
        self.present_with_theme(
            chat,
            prompt_source,
            Some(roles),
            Some(editor_theme),
            cursor_animation,
            edit_timeline,
        );
    }

    /// Presents one decoded [`Chat`] directly (useful in unit/integration tests and standalone previews).
    pub fn present_chat(
        &self,
        chat: &Chat,
        prompt_source: Option<Rc<ModelSource>>,
        roles: Option<RoleColors>,
        cursor_animation: bool,
    ) {
        let editor_theme = roles.as_ref().map(EditorTheme::from_roles);
        self.present_with_theme(
            chat,
            prompt_source,
            roles,
            editor_theme,
            cursor_animation,
            None,
        );
    }

    fn present_with_theme(
        &self,
        chat: &Chat,
        prompt_source: Option<Rc<ModelSource>>,
        roles: Option<RoleColors>,
        editor_theme: Option<EditorTheme>,
        cursor_animation: bool,
        edit_timeline: Option<&StructuredListChrome>,
    ) {
        let visible = is_composer_visible(chat);
        let badge_only = !visible && chat.visible && chat.working_folder.is_some();
        self.root.set_visible(visible || badge_only);
        if !visible {
            self.overflow_popover.popdown();
            self.model_hover_popover.popdown();
            self.attach_menu_popover.popdown();
            self.preview_popover.dismiss();
            self.editor_view.clear_drop_caret();
            let discarded = {
                let mut state = self.state.borrow_mut();
                if let Some(id) = state.hover_timer.take() {
                    id.remove();
                }
                state.prompt_source = None;
                state.window_presentation.take()
            };
            if let Some(id) = discarded {
                self.sink
                    .presentation(PROMPT_WINDOW_ID, id, PresentationLifetime::Discarded);
            }
            self.prompt_overlay.set_visible(false);
            self.snapshot_chips_box.set_visible(false);
            self.placeholder_label.set_visible(false);
            self.attach_btn.set_visible(false);
            self.attach_menu_popover.popdown();
            self.model_pill_btn.set_visible(false);
            self.overflow_btn.set_visible(false);
            self.controls_spacer.set_visible(false);
            self.changes_popover.popdown();
            self.changes_btn.set_visible(false);
            self.changes_offer.set(0);
            self.state.borrow_mut().changes_signature = None;
            self.primary_btn.set_visible(false);
            self.stop_btn.set_visible(false);
            self.stop_label.set_visible(false);
            self.stop_btn.remove_css_class("minga-composer-stopping");
            self.state.borrow_mut().stopping = false;
            self.state.borrow_mut().stop_target = None;
            self.pending_model_box.set_visible(false);
            self.question_note_label.set_visible(false);
            self.hints_box.set_visible(false);
            self.drop_hint_label.set_visible(false);
            self.hints_row.set_visible(false);
            self.state.borrow_mut().draft_items_signature = (0, Vec::new());
            self.capsule.remove_css_class("minga-composer-insert");
            self.capsule.remove_css_class("minga-composer-focused");
            if badge_only {
                if self.state.borrow().working_folder_signature != chat.working_folder {
                    self.update_working_folder_badge(chat.working_folder.as_ref());
                    self.state.borrow_mut().working_folder_signature = chat.working_folder.clone();
                }
            } else {
                self.working_folder_popover.popdown();
                self.working_folder_btn.set_visible(false);
                self.state.borrow_mut().working_folder_signature = None;
            }
            return;
        }
        self.prompt_overlay.set_visible(true);
        self.attach_btn.set_visible(true);
        self.model_pill_btn.set_visible(true);
        self.overflow_btn.set_visible(true);
        self.controls_spacer.set_visible(true);

        if let Some(roles) = roles {
            self.state.borrow_mut().roles = roles;
        }
        if let Some(theme) = editor_theme {
            self.editor_view.set_theme(theme);
        }
        self.set_caret_animation(cursor_animation);

        // Mode & focus border accent (Normal mode also keeps focus ring when focused).
        if is_insert_mode(chat.prompt.vim_mode) {
            self.capsule.add_css_class("minga-composer-insert");
        } else {
            self.capsule.remove_css_class("minga-composer-insert");
        }
        if chat.input_focused {
            self.capsule.add_css_class("minga-composer-focused");
        } else {
            self.capsule.remove_css_class("minga-composer-focused");
        }

        // Prompt height & source
        let visible_rows = resolve_visible_rows(chat, prompt_source.as_deref());
        let context = self.editor_view.pango_context();
        let font = self.state.borrow().font.clone();
        let cell_metrics = CellMetrics::measure(&context, &font);
        let height_px = (f64::from(visible_rows) * cell_metrics.pitch)
            .ceil()
            .max(1.0) as i32;
        self.editor_view.set_height_request(height_px);

        let next_pres = prompt_source.as_ref().and_then(|s| s.presentation_id());
        let leases = {
            let mut state = self.state.borrow_mut();
            if state.prompt_presentation != chat.prompt_presentation {
                state.last_fit = None;
            }
            state.prompt_presentation = chat.prompt_presentation;
            state.last_visible_rows = visible_rows;
            state.prompt_source = prompt_source.clone();
            let w = f64::from(self.editor_view.width());
            if w > 0.0 {
                state.last_width_px = w;
            }
            maybe_report_fit(&mut state, &context, &self.sink);

            let mut leases = Vec::new();
            if next_pres != state.window_presentation {
                if let Some(id) = next_pres {
                    leases.push((id, PresentationLifetime::Active));
                }
                if let Some(old) = state.window_presentation {
                    leases.push((old, PresentationLifetime::Discarded));
                }
                state.window_presentation = next_pres;
            }
            leases
        };
        for (presentation_id, lifetime) in leases {
            self.sink
                .presentation(PROMPT_WINDOW_ID, presentation_id, lifetime);
        }
        let effective_pres =
            next_pres.or((chat.prompt_presentation != 0).then_some(chat.prompt_presentation));
        self.editor_view.set_presentation_id(effective_pres);
        if let Some(active_id) = self.preview_popover.active_object_id() {
            let still_present = prompt_source
                .as_ref()
                .is_some_and(|src| source_contains_inline_object(src.as_ref(), active_id));
            if !still_present {
                self.preview_popover.dismiss();
            }
        }
        if let Some(source) = prompt_source {
            self.editor_view.set_source(source);
        } else {
            self.editor_view
                .set_source(Rc::new(ChatPromptSource::from_chat(chat, visible_rows)));
        }

        // Placeholder
        if chat.prompt.prompt.is_empty() {
            self.placeholder_label.set_label(placeholder_text(chat));
            let margin_start = if chat.input_focused && !is_insert_mode(chat.prompt.vim_mode) {
                (metrics::spacing::MD + metrics::spacing::HAIRLINE) as i32
            } else {
                metrics::spacing::XS as i32
            };
            self.placeholder_label.set_margin_start(margin_start);
            self.placeholder_label.set_visible(true);
        } else {
            self.placeholder_label.set_visible(false);
        }

        // Attachments button
        let attach_count = chat.draft_attachments.count;
        if attach_count > 0 {
            self.attach_count_label.set_label(&attach_count.to_string());
            self.attach_count_label.set_visible(true);
            self.attach_btn
                .add_css_class("minga-composer-attach-active");
        } else {
            self.attach_count_label.set_label("");
            self.attach_count_label.set_visible(false);
            self.attach_btn
                .remove_css_class("minga-composer-attach-active");
        }
        self.attach_btn
            .update_property(&[gtk::accessible::Property::Description(&format!(
                "{attach_count} attached"
            ))]);

        // Text snapshot chips (section 0x20, surface_id = 201 remove_snapshot)
        let items_sig = (
            chat.draft_attachments.offer,
            chat.draft_attachment_items.clone(),
        );
        if self.state.borrow().draft_items_signature != items_sig {
            self.rebuild_draft_snapshot_chips(
                chat.draft_attachments.offer,
                &chat.draft_attachment_items,
            );
            self.state.borrow_mut().draft_items_signature = items_sig;
        }

        // Working-folder badge (before the model selector, matching Home)
        if self.state.borrow().working_folder_signature != chat.working_folder {
            self.update_working_folder_badge(chat.working_folder.as_ref());
            self.state.borrow_mut().working_folder_signature = chat.working_folder.clone();
        }

        // Model pill + hover card
        let pill_text = model_pill_label(chat);
        self.model_pill_label.set_label(&pill_text);
        {
            let mut state = self.state.borrow_mut();
            state.pill_text = pill_text.clone();
            let is_backdrop = self
                .model_pill_btn
                .state_flags()
                .contains(gtk::StateFlags::BACKDROP);
            apply_pill_attrs(
                &self.model_pill_label,
                &pill_text,
                &state.roles,
                is_backdrop,
            );
        }
        let hover_sig = HoverSignature {
            model: chat.model.clone(),
            thinking_level: chat.thinking_level.clone(),
            thinking_options: chat.thinking_options.clone(),
            pending_model_change: chat.pending_model_change.clone(),
            context_label: chat.context_usage.as_ref().map(|u| u.label.clone()),
            context_detail: chat.context_usage.as_ref().map(|u| u.detail.clone()),
            model_routing: chat.model_routing.clone(),
        };
        if self.state.borrow().hover_signature != hover_sig {
            self.rebuild_model_hover_card(chat);
            self.state.borrow_mut().hover_signature = hover_sig;
        }
        let full_model = checked_text(&chat.model);
        let (provider, _) = split_model_name(full_model.as_ref());
        let mut a11y_parts = Vec::new();
        if provider.is_empty() {
            a11y_parts.push(pill_text);
        } else {
            a11y_parts.push(format!("{pill_text}, {provider}"));
        }
        if let Some(routing) = &chat.model_routing {
            let route = checked_text(&routing.route_label);
            if !route.is_empty() {
                a11y_parts.push(format!("route: {route}"));
            }
        }
        let a11y_value = a11y_parts.join(", ");
        self.model_pill_btn
            .update_property(&[gtk::accessible::Property::Description(&a11y_value)]);

        // Quiet ambient context pressure percentage cue beside the model pill (high-water mark only).
        if let Some(percent) = high_context_pressure_percent(chat.model_routing.as_ref()) {
            let text = format!("{percent}%");
            self.context_pressure_label.set_label(&text);
            let hint = chat
                .model_routing
                .as_ref()
                .map(|r| checked_text(&r.session_details_hint))
                .unwrap_or(Cow::Borrowed(""));
            let hint_suffix = if hint.is_empty() {
                String::new()
            } else {
                format!(" ({hint})")
            };
            self.context_pressure_btn.set_tooltip_text(Some(&format!(
                "Context {percent}% full. Inspect Session Details{hint_suffix}"
            )));
            self.context_pressure_btn
                .update_property(&[gtk::accessible::Property::Label(&format!(
                    "Context pressure {percent} percent"
                ))]);
            self.context_pressure_btn
                .update_property(&[gtk::accessible::Property::Description(&format!(
                    "Opens Session Details{hint_suffix}"
                ))]);
            self.context_pressure_btn.set_visible(true);
        } else {
            self.context_pressure_label.set_label("");
            self.context_pressure_btn.set_tooltip_text(None);
            self.context_pressure_btn.set_visible(false);
        }

        // Thinking / overflow menu
        let menu_sig = (chat.thinking_options.clone(), chat.thinking_level.clone());
        let menu_changed = self.state.borrow().menu_signature != menu_sig;
        if menu_changed {
            self.rebuild_overflow_menu(&chat.thinking_options, &chat.thinking_level);
            self.state.borrow_mut().menu_signature = menu_sig;
        }

        // Session Changes control + anchored popover (`:edit_timeline` structured list).
        self.update_session_changes(edit_timeline);

        // Primary & Stop action buttons
        let primary = primary_button_state(chat);
        let active = is_turn_active(chat);
        let has_draft = chat.prompt_presentation != 0 && !chat.prompt.prompt.is_empty();
        self.primary_btn
            .set_visible(resume_target(chat).is_some() || !active || has_draft);
        self.primary_btn.set_sensitive(primary.action.is_some());
        self.primary_btn.set_tooltip_text(Some(primary.tooltip));
        self.primary_btn
            .update_property(&[gtk::accessible::Property::Label(primary.label)]);
        if self.showing_continue.get() != Some(primary.is_continue) {
            self.showing_continue.set(Some(primary.is_continue));
            clear_box(&self.primary_icon_box);
            let icon = if primary.is_continue {
                ComposerIcon::PlayTriangle
            } else {
                ComposerIcon::ArrowUp
            };
            self.primary_icon_box
                .append(&build_icon(icon, ICON_SIZE_ACTION, &[]));
        }
        self.state.borrow_mut().primary_action = primary.action;

        let show_stop = stop_button_visible(chat);
        self.stop_btn.set_visible(show_stop);
        let stop_target = if show_stop {
            chat.stop_target
                .as_ref()
                .map(|t| (t.session_id.clone(), t.request_id.clone()))
        } else {
            None
        };
        let stopping = show_stop && chat.stopping;
        self.stop_label.set_visible(stopping);
        if stopping {
            self.stop_btn.add_css_class("minga-composer-stopping");
            self.stop_btn.set_sensitive(false);
            self.stop_btn
                .update_property(&[gtk::accessible::Property::Label("Stopping...")]);
        } else {
            self.stop_btn.remove_css_class("minga-composer-stopping");
            self.stop_btn.set_sensitive(stop_target.is_some());
            self.stop_btn
                .update_property(&[gtk::accessible::Property::Label("Stop")]);
        }
        let next_stop_tooltip = if stopping {
            "Stopping...".to_string()
        } else {
            stop_tooltip(chat)
        };
        if self.state.borrow().stop_tooltip != next_stop_tooltip {
            self.stop_btn.set_tooltip_text(Some(&next_stop_tooltip));
            self.state.borrow_mut().stop_tooltip = next_stop_tooltip;
        }
        {
            let mut state = self.state.borrow_mut();
            state.stopping = stopping;
            state.stop_target = if stopping { None } else { stop_target };
        }

        // Pending model change note
        let pending_change = checked_text(&chat.pending_model_change);
        if pending_change.is_empty() {
            self.pending_model_label.set_label("");
            self.pending_model_box.set_visible(false);
        } else {
            self.pending_model_label.set_label(pending_change.as_ref());
            self.pending_model_box
                .set_tooltip_text(Some(pending_change.as_ref()));
            self.pending_model_box
                .update_property(&[gtk::accessible::Property::Label(pending_change.as_ref())]);
            self.pending_model_box.set_visible(true);
        }

        // Question queue note
        let queue_note = chat
            .question
            .as_ref()
            .map(|q| checked_text(&q.queue_note))
            .unwrap_or(Cow::Borrowed(""));
        if queue_note.is_empty() {
            self.question_note_label.set_label("");
            self.question_note_label.set_visible(false);
        } else {
            self.question_note_label.set_label(queue_note.as_ref());
            self.question_note_label
                .update_property(&[gtk::accessible::Property::Label(queue_note.as_ref())]);
            self.question_note_label.set_visible(true);
        }

        // Composer hints (shown ONLY while chat.input_focused) + quiet drop hint at rest
        let hints_sig = (
            chat.input_focused,
            chat.prompt.vim_mode,
            chat.composer_hints.clone(),
        );
        let hints_changed = self.state.borrow().hints_signature != hints_sig;
        if hints_changed {
            self.rebuild_hints(
                chat.input_focused,
                chat.prompt.vim_mode,
                &chat.composer_hints,
            );
            self.state.borrow_mut().hints_signature = hints_sig;
        }
        let show_drop_hint = chat.lifecycle.is_none();
        self.drop_hint_label.set_visible(show_drop_hint);
        self.hints_row
            .set_visible(show_drop_hint || self.hints_box.is_visible());
    }

    fn rebuild_draft_snapshot_chips(&self, offer: u64, items: &[DraftAttachmentItem]) {
        while let Some(child) = self.snapshot_chips_box.first_child() {
            self.snapshot_chips_box.remove(&child);
        }
        if items.is_empty() {
            self.snapshot_chips_box.set_visible(false);
            return;
        }
        for item in items {
            let label_text = checked_text(&item.label).into_owned();
            let source_desc = match item.kind {
                DraftAttachmentKind::Selection => "Selection",
                DraftAttachmentKind::Buffer => "Buffer",
                DraftAttachmentKind::File => "File",
                DraftAttachmentKind::Diagnostics => "Diagnostics",
            };
            let size_text = if item.byte_size < 1024 {
                format!("{} B", item.byte_size)
            } else {
                let kib = (u64::from(item.byte_size).saturating_add(1023)) / 1024;
                format!("{kib} KiB")
            };

            let chip = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .halign(gtk::Align::Start)
                .hexpand(false)
                .valign(gtk::Align::Center)
                .tooltip_text(format!(
                    "{source_desc} text snapshot: {label_text} ({size_text})"
                ))
                .css_classes(["minga-draft-snapshot-chip"])
                .build();
            chip.update_property(&[gtk::accessible::Property::Label(&format!(
                "Text snapshot, {label_text}, {size_text}"
            ))]);

            chip.append(&build_icon(
                ComposerIcon::FileDoc,
                ICON_SIZE_NOTE,
                &["minga-muted"],
            ));
            let kind_lbl = gtk::Label::builder()
                .label("Text snapshot")
                .single_line_mode(true)
                .css_classes([
                    "minga-draft-snapshot-kind",
                    "minga-text-caption",
                    "minga-semibold",
                ])
                .build();
            let name_lbl = gtk::Label::builder()
                .label(&label_text)
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::Middle)
                .css_classes(["minga-draft-snapshot-name", "minga-text-small"])
                .build();
            let remove_icon = gtk::Image::builder()
                .icon_name("window-close-symbolic")
                .pixel_size(ICON_SIZE_CHEVRON)
                .build();
            let remove_btn = gtk::Button::builder()
                .child(&remove_icon)
                .can_focus(false)
                .focus_on_click(false)
                .sensitive(offer > 0)
                .tooltip_text(format!("Remove {label_text} text snapshot"))
                .css_classes(["flat", "minga-draft-snapshot-remove"])
                .build();
            remove_btn.set_cursor_from_name(Some("pointer"));
            remove_btn.update_property(&[gtk::accessible::Property::Label(&format!(
                "Remove {label_text} text snapshot"
            ))]);

            let sink = self.sink.clone();
            let row_id = item.row_id;
            remove_btn.connect_clicked(move |_| {
                if offer > 0 {
                    sink.action(GuiAction::SurfaceAction {
                        surface_id: SURFACE_AGENT_DRAFT_ATTACHMENTS,
                        offer,
                        action_id: b"remove_snapshot".to_vec(),
                        row_id,
                    });
                }
            });

            chip.append(&kind_lbl);
            chip.append(&name_lbl);
            chip.append(&remove_btn);
            let item_wrap = gtk::FlowBoxChild::builder()
                .child(&chip)
                .halign(gtk::Align::Start)
                .hexpand(false)
                .focusable(false)
                .build();
            self.snapshot_chips_box.insert(&item_wrap, -1);
        }
        self.snapshot_chips_box.set_visible(true);
    }

    fn rebuild_overflow_menu(&self, options: &[ThinkingOption], current_level: &[u8]) {
        clear_box(&self.overflow_popover_box);
        let current = checked_text(current_level);

        if !options.is_empty() {
            let heading = gtk::Label::builder()
                .label("Thinking")
                .xalign(0.0)
                .accessible_role(gtk::AccessibleRole::Heading)
                .css_classes([
                    "minga-composer-menu-heading",
                    "minga-text-caption",
                    "minga-bold",
                ])
                .build();
            self.overflow_popover_box.append(&heading);

            for option in options {
                let level = checked_text(&option.level).into_owned();
                let label_text = checked_text(&option.label);
                let display = if label_text.is_empty() {
                    level.clone()
                } else {
                    label_text.into_owned()
                };
                let is_current = level == current.as_ref();

                let row = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(metrics::spacing::XS as i32)
                    .build();
                if is_current {
                    row.append(&build_icon(
                        ComposerIcon::Checkmark,
                        ICON_SIZE_CHECK,
                        &["minga-composer-menu-check"],
                    ));
                } else {
                    let blank = gtk::Box::builder()
                        .width_request(ICON_SIZE_CHECK)
                        .height_request(ICON_SIZE_CHECK)
                        .build();
                    row.append(&blank);
                }
                let lbl = gtk::Label::builder()
                    .label(&display)
                    .xalign(0.0)
                    .hexpand(true)
                    .css_classes(["minga-text-body"])
                    .build();
                row.append(&lbl);

                let btn = gtk::Button::builder()
                    .child(&row)
                    .can_focus(false)
                    .focus_on_click(false)
                    .css_classes(["flat", "minga-composer-menu-item"])
                    .build();
                btn.set_cursor_from_name(Some("pointer"));
                btn.update_property(&[gtk::accessible::Property::Label(&format!(
                    "Thinking: {display}"
                ))]);

                let sink = self.sink.clone();
                let popover_weak = self.overflow_popover.downgrade();
                let command = format!("agent_thinking_{level}");
                btn.connect_clicked(move |_| {
                    if let Some(popover) = popover_weak.upgrade() {
                        popover.popdown();
                    }
                    sink.action(GuiAction::ExecuteCommand {
                        name: command.as_bytes().to_vec(),
                    });
                });
                self.overflow_popover_box.append(&btn);
            }

            let sep = gtk::Separator::new(gtk::Orientation::Horizontal);
            self.overflow_popover_box.append(&sep);
        }

        for (command, title, help, a11y) in OVERFLOW_COMMANDS {
            let lbl = gtk::Label::builder()
                .label(title)
                .xalign(0.0)
                .hexpand(true)
                .css_classes(["minga-text-body"])
                .build();
            let btn = gtk::Button::builder()
                .child(&lbl)
                .can_focus(false)
                .focus_on_click(false)
                .tooltip_text(help)
                .css_classes(["flat", "minga-composer-menu-item"])
                .build();
            btn.set_cursor_from_name(Some("pointer"));
            btn.update_property(&[gtk::accessible::Property::Label(a11y)]);

            let sink = self.sink.clone();
            let popover_weak = self.overflow_popover.downgrade();
            btn.connect_clicked(move |_| {
                if let Some(popover) = popover_weak.upgrade() {
                    popover.popdown();
                }
                sink.action(GuiAction::ExecuteCommand {
                    name: command.as_bytes().to_vec(),
                });
            });
            self.overflow_popover_box.append(&btn);
        }
    }

    fn update_working_folder_badge(&self, folder: Option<&GuiAgentChatWorkingFolder>) {
        self.working_folder_popover.popdown();
        clear_box(&self.working_folder_icon_box);
        clear_box(&self.working_folder_popover_box);

        let Some(folder) = folder else {
            self.working_folder_btn.set_visible(false);
            return;
        };

        let label_cow = checked_text(&folder.label);
        let label = label_cow.as_ref();
        let path_cow = checked_text(&folder.path);
        let path = path_cow.as_ref();
        let detail_cow = checked_text(&folder.detail);
        let detail = detail_cow.as_ref();
        let remote_host_cow = checked_text(&folder.remote_host);
        let remote_host = remote_host_cow.as_ref();
        let is_remote = !remote_host.is_empty();
        let is_remote_alert =
            is_remote && folder.remote_status != AgentRemoteConnectionStatus::Connected;
        let is_scratch = folder.kind == AgentWorkingFolderKind::Scratch;

        let (kind_prefix, name_suffix) = split_folder_label(label, folder.kind);
        self.working_folder_kind_label.set_label(&kind_prefix);
        if let Some(suffix) = name_suffix {
            self.working_folder_name_label
                .set_label(&format!(" \u{00b7} {suffix}"));
            self.working_folder_name_label.set_visible(true);
        } else {
            self.working_folder_name_label.set_label("");
            self.working_folder_name_label.set_visible(false);
        }

        let remote_summary = remote_folder_summary(remote_host, folder.remote_status);
        if let Some(ref summary) = remote_summary {
            self.working_folder_remote_label
                .set_label(&format!(" \u{00b7} {summary}"));
            self.working_folder_remote_label.set_visible(true);
        } else {
            self.working_folder_remote_label.set_label("");
            self.working_folder_remote_label.set_visible(false);
        }

        let icon = if is_remote {
            ComposerIcon::ServerRack
        } else {
            match folder.kind {
                AgentWorkingFolderKind::Scratch => ComposerIcon::FileDoc,
                AgentWorkingFolderKind::Project | AgentWorkingFolderKind::Folder => {
                    ComposerIcon::Folder
                }
                AgentWorkingFolderKind::Unavailable => ComposerIcon::WarningTriangle,
            }
        };
        self.working_folder_icon_box.append(&build_icon(
            icon,
            ICON_SIZE_PILL_CPU,
            &["minga-chat-folder-icon"],
        ));

        self.working_folder_btn
            .remove_css_class("minga-home-target-scratch");
        self.working_folder_btn
            .remove_css_class("minga-chat-folder-warning");
        self.working_folder_btn
            .remove_css_class("minga-chat-folder-muted");
        if is_remote_alert {
            if folder.remote_status == AgentRemoteConnectionStatus::Ended {
                self.working_folder_btn
                    .add_css_class("minga-chat-folder-muted");
            } else {
                self.working_folder_btn
                    .add_css_class("minga-chat-folder-warning");
            }
        } else if is_scratch {
            self.working_folder_btn
                .add_css_class("minga-home-target-scratch");
        } else if folder.kind == AgentWorkingFolderKind::Unavailable {
            self.working_folder_btn
                .add_css_class("minga-chat-folder-warning");
        }

        // Build popover contents: full label, optional remote status, selectable full path, detail, Move action.
        let heading = gtk::Label::builder()
            .label(if label.is_empty() {
                kind_prefix.as_str()
            } else {
                label
            })
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-text-emphasis", "minga-chat-folder-heading"])
            .build();
        self.working_folder_popover_box.append(&heading);

        if let Some(ref summary) = remote_summary {
            let remote_lbl = gtk::Label::builder()
                .label(format!("Remote \u{00b7} {summary}"))
                .xalign(0.0)
                .wrap(true)
                .css_classes(if is_remote_alert {
                    vec!["minga-text-small", "minga-chat-folder-remote-alert"]
                } else {
                    vec!["minga-text-small", "minga-text-muted"]
                })
                .build();
            self.working_folder_popover_box.append(&remote_lbl);
        }

        if !path.is_empty() {
            let path_lbl = gtk::Label::builder()
                .label(path)
                .xalign(0.0)
                .wrap(true)
                .selectable(true)
                .css_classes(["minga-text-small", "monospace", "minga-text-muted"])
                .build();
            self.working_folder_popover_box.append(&path_lbl);
        }

        if !detail.is_empty() {
            let detail_lbl = gtk::Label::builder()
                .label(detail)
                .xalign(0.0)
                .wrap(true)
                .css_classes(["minga-text-small", "minga-text-muted"])
                .build();
            self.working_folder_popover_box.append(&detail_lbl);
        }

        if folder.can_move != 0 {
            let divider = gtk::Box::builder()
                .height_request(1)
                .hexpand(true)
                .css_classes(["minga-model-hover-divider"])
                .build();
            self.working_folder_popover_box.append(&divider);

            let move_content = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::MD as i32)
                .valign(gtk::Align::Center)
                .build();
            move_content.append(&build_icon(
                ComposerIcon::Folder,
                ICON_SIZE_PILL_CPU,
                &["minga-chat-folder-icon"],
            ));
            move_content.append(
                &gtk::Label::builder()
                    .label("Move chat to project\u{2026}")
                    .hexpand(true)
                    .xalign(0.0)
                    .css_classes(["minga-text-body"])
                    .build(),
            );
            move_content.append(
                &gtk::Label::builder()
                    .label("SPC m p")
                    .css_classes(["minga-text-small", "monospace", "minga-text-muted"])
                    .build(),
            );
            let move_btn = gtk::Button::builder()
                .child(&move_content)
                .css_classes(["flat", "minga-composer-menu-item"])
                .build();
            move_btn.set_cursor_from_name(Some("pointer"));
            move_btn.update_property(&[gtk::accessible::Property::Label("Move chat to project")]);
            let sink = self.sink.clone();
            let popover = self.working_folder_popover.clone();
            move_btn.connect_clicked(move |_| {
                popover.popdown();
                sink.action(GuiAction::ExecuteCommand {
                    name: b"agent_move_to_project".to_vec(),
                });
            });
            self.working_folder_popover_box.append(&move_btn);
        }

        let mut tip_lines = vec![if label.is_empty() {
            kind_prefix.clone()
        } else {
            label.to_string()
        }];
        if let Some(ref summary) = remote_summary {
            tip_lines.push(format!("Remote \u{00b7} {summary}"));
        }
        if !path.is_empty() {
            tip_lines.push(path.to_string());
        }
        if !detail.is_empty() {
            tip_lines.push(detail.to_string());
        }
        if folder.can_move != 0 {
            tip_lines.push("Click to inspect or move to project (SPC m p)".to_string());
        }
        let tooltip = tip_lines.join("\n");
        let a11y_label = if is_remote {
            "Working folder, remote"
        } else {
            "Working folder"
        };
        let a11y_desc = tip_lines.join(", ");
        self.working_folder_btn.set_tooltip_text(Some(&tooltip));
        self.working_folder_btn.update_property(&[
            gtk::accessible::Property::Label(a11y_label),
            gtk::accessible::Property::Description(&a11y_desc),
        ]);
        self.working_folder_btn.set_visible(true);
    }

    fn update_session_changes(&self, timeline: Option<&StructuredListChrome>) {
        let Some(list) = timeline.filter(|l| l.drawer.offer != 0 && !l.rows.is_empty()) else {
            if self.changes_offer.get() != 0 || self.changes_btn.is_visible() {
                self.changes_popover.popdown();
                self.changes_btn.set_visible(false);
                self.changes_offer.set(0);
                self.changes_current_id.set(0);
                self.changes_rows.borrow_mut().clear();
                clear_box(&self.changes_list_box);
                let mut st = self.state.borrow_mut();
                st.changes_signature = None;
                st.changes_full_label.clear();
                st.changes_compact_label.clear();
            }
            return;
        };

        let rows_vec: Vec<StructuredListRow> = list.rows.iter().map(|r| (**r).clone()).collect();
        let sig = ChangesSignature {
            offer: list.drawer.offer,
            current_id: list.drawer.current_id,
            status_label: list.drawer.status_label.clone(),
            subtitle: list.drawer.subtitle.clone(),
            rows: rows_vec.clone(),
        };
        if self.state.borrow().changes_signature.as_ref() == Some(&sig) {
            return;
        }
        self.state.borrow_mut().changes_signature = Some(sig);

        let full_label = if !list.drawer.status_label.is_empty() {
            checked_text(&list.drawer.status_label).into_owned()
        } else if !list.drawer.subtitle.is_empty() {
            checked_text(&list.drawer.subtitle).into_owned()
        } else if rows_vec.len() == 1 {
            "1 file".to_string()
        } else {
            format!("{} files", rows_vec.len())
        };
        let compact_label = if !list.drawer.subtitle.is_empty() {
            checked_text(&list.drawer.subtitle).into_owned()
        } else if rows_vec.len() == 1 {
            "1 file".to_string()
        } else {
            format!("{} files", rows_vec.len())
        };
        let visible_label = {
            let mut s = self.state.borrow_mut();
            s.changes_full_label = full_label.clone();
            s.changes_compact_label = compact_label.clone();
            changes_button_label(&full_label, &compact_label, s.last_width_px).to_string()
        };

        self.changes_label.set_label(&visible_label);
        self.changes_header_count.set_label(&full_label);
        self.changes_btn
            .update_property(&[gtk::accessible::Property::Description(&full_label)]);

        self.changes_offer.set(list.drawer.offer);
        self.changes_current_id.set(list.drawer.current_id);
        *self.changes_rows.borrow_mut() = rows_vec.clone();

        let query = self.changes_search.text();
        let popover_weak = self.changes_popover.downgrade();
        rebuild_changes_rows(
            &self.changes_list_box,
            &rows_vec,
            list.drawer.offer,
            list.drawer.current_id,
            query.as_str(),
            &self.changes_offer,
            &popover_weak,
            &self.sink,
        );
        self.changes_btn.set_visible(true);
    }

    fn rebuild_model_hover_card(&self, chat: &Chat) {
        clear_box(&self.model_hover_box);
        let model = checked_text(&chat.model);
        let (provider, display_model) = split_model_name(model.as_ref());

        if !provider.is_empty() {
            self.model_hover_box
                .append(&build_hover_detail_row("Provider", provider));
        }
        let model_name = if display_model.is_empty() {
            "Agent"
        } else {
            display_model
        };
        self.model_hover_box
            .append(&build_hover_detail_row("Model", model_name));
        if !chat.thinking_options.is_empty() || !chat.thinking_level.is_empty() {
            let thinking = thinking_display_label(chat);
            self.model_hover_box
                .append(&build_hover_detail_row("Thinking", &thinking));
        }
        if let Some(routing) = &chat.model_routing {
            let route = checked_text(&routing.route_label);
            if !route.is_empty() {
                self.model_hover_box
                    .append(&build_hover_detail_row("Route", route.as_ref()));
            }
            let credential = checked_text(&routing.credential_profile);
            if !credential.is_empty() {
                self.model_hover_box
                    .append(&build_hover_detail_row("Credential", credential.as_ref()));
            }
            let capabilities = checked_text(&routing.capabilities_label);
            if !capabilities.is_empty() {
                self.model_hover_box.append(&build_hover_detail_row(
                    "Capabilities",
                    capabilities.as_ref(),
                ));
            }
        }
        if let Some(usage) = &chat.context_usage {
            let detail = checked_text(&usage.detail);
            let label = checked_text(&usage.label);
            let text = if detail.is_empty() { label } else { detail };
            if !text.is_empty() {
                self.model_hover_box
                    .append(&build_hover_detail_row("Context", text.as_ref()));
            }
        }

        let sep = gtk::Box::builder()
            .height_request(1)
            .hexpand(true)
            .css_classes(["minga-model-hover-divider"])
            .build();
        self.model_hover_box.append(&sep);

        let footer = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::LG as i32)
            .css_classes(["minga-model-hover-footer"])
            .build();
        footer.append(&build_hover_key_hint("SPC m m", "model"));
        footer.append(&build_hover_key_hint("SPC m t", "thinking"));
        let usage_hint = chat
            .model_routing
            .as_ref()
            .map(|r| checked_text(&r.session_details_hint))
            .unwrap_or(Cow::Borrowed("SPC m u"));
        let usage_content: gtk::Widget = if usage_hint.is_empty() {
            gtk::Label::builder()
                .label("usage")
                .single_line_mode(true)
                .css_classes(["minga-composer-hint-action", "minga-text-body"])
                .build()
                .upcast()
        } else {
            build_hover_key_hint(usage_hint.as_ref(), "usage").upcast()
        };
        let usage_btn = gtk::Button::builder()
            .child(&usage_content)
            .can_focus(true)
            .focus_on_click(false)
            .tooltip_text("Open Session Details")
            .css_classes(["flat", "minga-model-hover-action"])
            .build();
        usage_btn.set_cursor_from_name(Some("pointer"));
        usage_btn.update_property(&[gtk::accessible::Property::Label("Open Session Details")]);
        {
            let sink = self.sink.clone();
            let popover_weak = self.model_hover_popover.downgrade();
            let kb_open = Rc::clone(&self.model_hover_keyboard_open);
            usage_btn.connect_clicked(move |_| {
                kb_open.set(false);
                if let Some(popover) = popover_weak.upgrade() {
                    popover.set_autohide(false);
                    popover.popdown();
                }
                sink.action(GuiAction::ExecuteCommand {
                    name: b"agent_session_details".to_vec(),
                });
            });
        }
        footer.append(&usage_btn);
        self.model_hover_box.append(&footer);
    }

    fn rebuild_hints(&self, input_focused: bool, vim_mode: u8, hints: &[ComposerHint]) {
        clear_box(&self.hints_box);
        if !input_focused || hints.is_empty() {
            self.hints_box.set_visible(false);
            return;
        }
        for hint in hints {
            let raw_keys = checked_text(&hint.keys);
            let Some(keys) = linux_hint_keys(raw_keys.as_ref(), vim_mode) else {
                continue;
            };
            let action = checked_text(&hint.action);
            if keys.is_empty() && action.is_empty() {
                continue;
            }
            let item = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .build();
            if !keys.is_empty() {
                let key_lbl = gtk::Label::builder()
                    .label(keys.as_ref())
                    .single_line_mode(true)
                    .css_classes([
                        "minga-composer-hint-key",
                        "minga-text-small",
                        "minga-medium",
                    ])
                    .build();
                item.append(&key_lbl);
            }
            if !action.is_empty() {
                let action_lbl = gtk::Label::builder()
                    .label(action.as_ref())
                    .single_line_mode(true)
                    .css_classes(["minga-composer-hint-action", "minga-text-small"])
                    .build();
                item.append(&action_lbl);
            }
            self.hints_box.append(&item);
        }
        self.hints_box
            .set_visible(self.hints_box.first_child().is_some());
    }
}

fn build_hover_detail_row(label: &str, value: &str) -> gtk::Box {
    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing((metrics::spacing::MD + metrics::spacing::HAIRLINE) as i32)
        .css_classes(["minga-model-hover-row"])
        .build();
    let label_w = gtk::Label::builder()
        .label(label)
        .xalign(0.0)
        .valign(gtk::Align::Start)
        .width_request(70)
        .single_line_mode(true)
        .css_classes(["minga-model-hover-label", "minga-text-emphasis"])
        .build();
    let value_w = gtk::Label::builder()
        .label(value)
        .xalign(0.0)
        .hexpand(true)
        .wrap(true)
        .wrap_mode(pango::WrapMode::WordChar)
        .css_classes(["minga-model-hover-value", "minga-text-emphasis"])
        .build();
    row.append(&label_w);
    row.append(&value_w);
    row
}

fn build_hover_key_hint(keys: &str, action: &str) -> gtk::Box {
    let item = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::XS as i32)
        .build();
    let key_lbl = gtk::Label::builder()
        .label(keys)
        .single_line_mode(true)
        .css_classes([
            "minga-composer-hint-key",
            "minga-text-body",
            "minga-medium",
            "monospace",
        ])
        .build();
    let action_lbl = gtk::Label::builder()
        .label(action)
        .single_line_mode(true)
        .css_classes(["minga-composer-hint-action", "minga-text-body"])
        .build();
    item.append(&key_lbl);
    item.append(&action_lbl);
    item
}

fn resolve_visible_rows(chat: &Chat, prompt_source: Option<&ModelSource>) -> u8 {
    if prompt_source.is_some() {
        return chat.prompt.visible_rows.clamp(1, MAX_VISIBLE_ROWS);
    }
    let text = checked_text(&chat.prompt.prompt);
    let text_lines = if text.is_empty() {
        1
    } else {
        text.split('\n').count().min(usize::from(MAX_VISIBLE_ROWS)) as u8
    };
    chat.prompt
        .visible_rows
        .max(chat.prompt.line_count)
        .max(text_lines)
        .clamp(1, MAX_VISIBLE_ROWS)
}

fn apply_pill_attrs(label: &gtk::Label, text: &str, roles: &RoleColors, is_backdrop: bool) {
    let attrs = pango::AttrList::new();
    let separator = " \u{b7} ";
    if let Some(idx) = text.find(separator) {
        let mut weight = pango::AttrInt::new_weight(pango::Weight::Medium);
        weight.set_start_index(0);
        weight.set_end_index(idx as u32);
        attrs.insert(weight);

        let muted = roles.get(ColorRole::TextMuted);
        let mut fg = pango::AttrColor::new_foreground(
            u16::from(muted.0) * 257,
            u16::from(muted.1) * 257,
            u16::from(muted.2) * 257,
        );
        fg.set_start_index(idx as u32);
        fg.set_end_index(text.len() as u32);
        attrs.insert(fg);
    } else if !is_backdrop {
        let mut weight = pango::AttrInt::new_weight(pango::Weight::Medium);
        weight.set_start_index(0);
        weight.set_end_index(text.len() as u32);
        attrs.insert(weight);
    }
    label.set_attributes(Some(&attrs));
}

/// Measures exact decipoint (`0.1 px`) advances for printable ASCII plus narrow/wide fallbacks using the composer's proportional font (`PromptProportionalMetrics.measure` in `EditorPresentation.swift`).
pub fn measure_proportional_metrics(
    context: &pango::Context,
    font: &FontSpec,
    rect_width: f64,
) -> Option<PromptProportionalMetrics> {
    if !rect_width.is_finite() || rect_width < 2.0 {
        return None;
    }
    let table = build_proportional_table(context, font);
    let width_dpt = ((rect_width - 2.0).max(1.0) * 10.0)
        .floor()
        .clamp(1.0, f64::from(u16::MAX)) as u16;
    Some(PromptProportionalMetrics {
        width_dpt,
        fallback_narrow_dpt: table.fallback_narrow_dpt,
        fallback_wide_dpt: table.fallback_wide_dpt,
        ascii_advances: table.ascii_advances,
    })
}

fn build_proportional_table(context: &pango::Context, font: &FontSpec) -> CachedProportionalTable {
    let measure_dpt = |text: &str| -> u16 {
        let advance = crate::editor::text::measure_proportional_advance_px(context, font, text);
        (advance.max(0.0) * 10.0)
            .ceil()
            .clamp(1.0, f64::from(u16::MAX)) as u16
    };
    let mut ascii_advances = [1u16; 95];
    let mut fallback_narrow: u16 = 1;
    let mut buf = [0u8; 1];
    for (i, slot) in ascii_advances.iter_mut().enumerate() {
        buf[0] = 0x20 + i as u8;
        let s = std::str::from_utf8(&buf).expect("printable ASCII is valid UTF-8");
        let w = measure_dpt(s);
        *slot = w;
        fallback_narrow = fallback_narrow.max(w);
    }
    let fallback_wide = fallback_narrow
        .max(measure_dpt("\u{6f22}"))
        .max(measure_dpt("\u{1f600}"));
    CachedProportionalTable {
        family: font.family.clone(),
        size_hundredths: (font.size_px * 100.0).round() as i64,
        fallback_narrow_dpt: fallback_narrow,
        fallback_wide_dpt: fallback_wide,
        ascii_advances,
    }
}

fn cached_proportional_metrics(
    state: &mut SharedState,
    context: &pango::Context,
) -> Option<Box<PromptProportionalMetrics>> {
    let rect_width = state.last_width_px;
    if !rect_width.is_finite() || rect_width < 2.0 {
        return None;
    }
    let size_hundredths = (state.font.size_px * 100.0).round() as i64;
    let cache_valid = state
        .proportional_cache
        .as_ref()
        .is_some_and(|c| c.family == state.font.family && c.size_hundredths == size_hundredths);
    if !cache_valid {
        state.proportional_cache = Some(build_proportional_table(context, &state.font));
    }
    let table = state.proportional_cache.as_ref()?;
    // Leave a 2 pt safety margin so subpixel rounding never clips the last glyph or caret.
    let width_dpt = ((rect_width - 2.0).max(1.0) * 10.0)
        .floor()
        .clamp(1.0, f64::from(u16::MAX)) as u16;
    Some(Box::new(PromptProportionalMetrics {
        width_dpt,
        fallback_narrow_dpt: table.fallback_narrow_dpt,
        fallback_wide_dpt: table.fallback_wide_dpt,
        ascii_advances: table.ascii_advances,
    }))
}

fn maybe_report_fit(state: &mut SharedState, context: &pango::Context, sink: &IntentSink) {
    let generation = state.prompt_presentation;
    let Some(grid) = state.last_grid else {
        return;
    };
    if generation == 0 || grid.cols == 0 {
        return;
    }
    let proportional = cached_proportional_metrics(state, context);
    let next_fit = FitKey {
        generation,
        columns: grid.cols,
        max_rows: u16::from(MAX_VISIBLE_ROWS),
        proportional: proportional.clone(),
    };
    if state.last_fit.as_ref() == Some(&next_fit) {
        return;
    }
    state.last_fit = Some(next_fit);
    sink.action(GuiAction::AgentPromptFit {
        window_id: PROMPT_WINDOW_ID,
        generation,
        columns: grid.cols,
        max_rows: u16::from(MAX_VISIBLE_ROWS),
        proportional,
    });
}

fn clear_box(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

#[allow(clippy::too_many_arguments)]
fn rebuild_changes_rows(
    list_box: &gtk::Box,
    rows: &[StructuredListRow],
    offer: u64,
    current_id: u64,
    query: &str,
    live_offer: &Rc<Cell<u64>>,
    popover_weak: &gtk::glib::WeakRef<gtk::Popover>,
    sink: &IntentSink,
) {
    clear_box(list_box);
    let q = query.trim().to_lowercase();
    let mut rendered = 0usize;

    for row in rows {
        let title = checked_text(&row.title).into_owned();
        let subtitle = checked_text(&row.subtitle).into_owned();
        let badge = checked_text(&row.badge).into_owned();
        let meta = checked_text(&row.meta).into_owned();

        if !q.is_empty()
            && !title.to_lowercase().contains(&q)
            && !badge.to_lowercase().contains(&q)
            && !subtitle.to_lowercase().contains(&q)
        {
            continue;
        }
        rendered += 1;

        let is_current = current_id != 0 && row.id == current_id;
        let content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .valign(gtk::Align::Center)
            .build();
        content.append(&build_xcode_path_breadcrumb(&title, true));

        if !meta.is_empty() {
            let meta_lbl = gtk::Label::builder()
                .label(&meta)
                .single_line_mode(true)
                .css_classes(["minga-text-small", "monospace", "minga-muted"])
                .build();
            content.append(&meta_lbl);
        }

        if !subtitle.is_empty() {
            let pill_tone = match row.tone {
                StructuredListTone::Accent => "minga-composer-changes-pill-accent",
                StructuredListTone::Success => "minga-composer-changes-pill-success",
                StructuredListTone::Error => "minga-composer-changes-pill-error",
                StructuredListTone::Warning => "minga-composer-changes-pill-warning",
                _ => "minga-composer-changes-pill-muted",
            };
            let pill = gtk::Label::builder()
                .label(&subtitle)
                .single_line_mode(true)
                .css_classes(["minga-composer-changes-pill", pill_tone])
                .build();
            content.append(&pill);
        }

        let mut classes = vec!["flat", "minga-composer-changes-row"];
        if is_current {
            classes.push("minga-composer-changes-row-current");
        }
        let btn = gtk::Button::builder()
            .child(&content)
            .hexpand(true)
            .can_focus(false)
            .focus_on_click(false)
            .tooltip_text(if badge.is_empty() { &title } else { &badge })
            .css_classes(classes)
            .build();
        btn.set_cursor_from_name(Some("pointer"));
        let verb = if row.tone == StructuredListTone::Accent {
            "Review"
        } else {
            "Open"
        };
        let full_path = if badge.is_empty() { &title } else { &badge };
        let a11y = if subtitle.is_empty() {
            format!("{verb} {full_path}")
        } else {
            format!("{verb} {full_path}, {subtitle}")
        };
        btn.update_property(&[gtk::accessible::Property::Label(&a11y)]);
        if is_current {
            btn.update_state(&[gtk::accessible::State::Selected(Some(true))]);
        }

        let row_id = row.id;
        let sink = sink.clone();
        let live_offer = Rc::clone(live_offer);
        let popover_weak = popover_weak.clone();
        btn.connect_clicked(move |_| {
            if live_offer.get() == offer && offer != 0 {
                if let Some(pop) = popover_weak.upgrade() {
                    pop.popdown();
                }
                sink.action(GuiAction::SurfaceAction {
                    surface_id: StructuredListSurface::EditTimeline.to_wire(),
                    offer,
                    action_id: b"review_file".to_vec(),
                    row_id,
                });
            }
        });
        list_box.append(&btn);
    }

    if rendered == 0 {
        let empty = gtk::Label::builder()
            .label("No matching files")
            .halign(gtk::Align::Center)
            .margin_top(metrics::spacing::MD as i32)
            .margin_bottom(metrics::spacing::MD as i32)
            .css_classes(["minga-text-body", "minga-muted"])
            .build();
        list_box.append(&empty);
    }
}

fn resolve_text_position(state: &SharedState, cell: PointerCell) -> Option<TextPosition> {
    let source = state.prompt_source.as_ref()?;
    let presentation_id = source
        .presentation_id()
        .or((state.prompt_presentation != 0).then_some(state.prompt_presentation))?;
    let last = EditorSource::row_count(source.as_ref()).checked_sub(1)?;
    let hit = source.hit(cell.row.min(last), cell.col)?;
    Some(TextPosition {
        window_id: source.window_id(),
        presentation_id,
        row_index: hit.store_index,
        row_id: hit.row_id,
        utf16_offset: hit.utf16_offset,
    })
}

fn resolve_cursor_text_position(state: &SharedState) -> Option<TextPosition> {
    let source = state.prompt_source.as_ref()?;
    let presentation_id = source
        .presentation_id()
        .or((state.prompt_presentation != 0).then_some(state.prompt_presentation))?;
    let hit = source.prompt_cursor_hit()?;
    Some(TextPosition {
        window_id: source.window_id(),
        presentation_id,
        row_index: hit.store_index,
        row_id: hit.row_id,
        utf16_offset: hit.utf16_offset,
    })
}

fn source_contains_inline_object(source: &ModelSource, object_id: u32) -> bool {
    let count = EditorSource::row_count(source);
    for idx in 0..count {
        if let Some(row) = EditorSource::row(source, idx)
            && row
                .inline_objects
                .iter()
                .any(|obj| obj.object_id == object_id)
        {
            return true;
        }
    }
    false
}

fn show_preview_inner(
    editor_view: &EditorView,
    popover: &Rc<ImagePreviewPopover>,
    state: &Rc<RefCell<SharedState>>,
    sink: &IntentSink,
    object_id: u32,
    focused: bool,
) -> bool {
    let marker_rect = match editor_view.capsule_bounds(object_id) {
        Some(rect) => rect,
        None => {
            let exists = state
                .borrow()
                .prompt_source
                .as_ref()
                .is_some_and(|src| source_contains_inline_object(src.as_ref(), object_id));
            if !exists {
                return false;
            }
            editor_view
                .caret_rect()
                .unwrap_or_else(|| gdk::Rectangle::new(0, 0, 1, 1))
        }
    };
    let (anchor_rect, position) = preview_anchor(marker_rect, editor_view.caret_rect());
    let cache = state.borrow().asset_cache.clone();
    let meta = cache
        .as_ref()
        .and_then(|c| c.metadata(PROMPT_WINDOW_ID, object_id));
    let decoded = match (cache.as_ref(), meta.as_ref()) {
        (Some(c), Some(m)) => c.image(&m.sha256),
        _ => None,
    };
    let fallback_label = editor_view
        .presented_capsules()
        .into_iter()
        .find(|c| c.object_id == object_id)
        .map(|c| caption_for_label(&c.label))
        .unwrap_or_else(|| "Image".to_string());
    let filename = meta
        .as_ref()
        .map(|m| m.filename.clone())
        .unwrap_or_else(|| fallback_label.clone());
    let details = meta
        .as_ref()
        .map(|m| format_details(decoded.as_ref(), &m.media_type, m.byte_size))
        .unwrap_or_default();
    let preview_size = decoded.as_ref().map(preview_picture_size);
    let sha256 = meta.map(|m| m.sha256);

    let sink_open = sink.clone();
    let on_open: Rc<dyn Fn()> = Rc::new(move || {
        sink_open.action(GuiAction::InlineObjectAction {
            object_id,
            operation: InlineObjectOperation::Open,
        });
    });
    let sink_remove = sink.clone();
    let on_remove: Rc<dyn Fn()> = Rc::new(move || {
        sink_remove.action(GuiAction::InlineObjectAction {
            object_id,
            operation: InlineObjectOperation::Remove,
        });
    });
    let view_weak = editor_view.downgrade();
    let on_dismiss_focus: Option<Rc<dyn Fn()>> = focused.then(|| {
        Rc::new(move || {
            if let Some(v) = view_weak.upgrade() {
                v.grab_focus();
            }
        }) as Rc<dyn Fn()>
    });

    popover.show(
        anchor_rect,
        position,
        Some(PROMPT_WINDOW_ID),
        PreviewContent {
            object_id: Some(object_id),
            sha256,
            filename: filename.clone(),
            details: details.clone(),
            preview: decoded.map(|d| d.preview),
            preview_size,
            focused,
            has_remove: true,
        },
        fallback_label,
        details,
        on_open,
        Some(on_remove),
        on_dismiss_focus,
    );
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use minga_wire::generated::messages::{GuiAgentChatContextUsage, GuiAgentChatQueueTarget};
    use minga_wire::hand::gui_agent_chat::{
        ChatLifecycle, LifecycleKind, LifecycleRemedy, StopTarget,
    };

    fn live_chat() -> Chat {
        Chat {
            visible: true,
            prompt_presentation: 42,
            ..Chat::default()
        }
    }

    fn hint(keys: &str, action: &str) -> ComposerHint {
        ComposerHint {
            keys: keys.as_bytes().to_vec(),
            action: action.as_bytes().to_vec(),
        }
    }

    #[test]
    fn placeholder_follows_resume_queued_and_default_precedence() {
        let mut chat = live_chat();
        assert_eq!(placeholder_text(&chat), "Ask Minga");

        // Active turn with "send queued now" hint
        chat.status = 1; // thinking
        chat.composer_hints = vec![hint("↩", "send queued now")];
        assert_eq!(
            placeholder_text(&chat),
            "Press \u{21a9} again to send the first one now"
        );

        // Resume target takes precedence when no turn is active
        chat.status = 7; // stopped
        chat.continue_target = Some(GuiAgentChatContinueTarget {
            session_id: b"s1".to_vec(),
            request_id: b"r1".to_vec(),
        });
        assert_eq!(
            placeholder_text(&chat),
            "Continue, or tell Minga what to do instead"
        );

        // Stopped status disables active turn even if stop_target is stale
        chat.stop_target = Some(StopTarget {
            session_id: b"s1".to_vec(),
            request_id: b"r1".to_vec(),
        });
        assert!(!is_turn_active(&chat));
        assert_eq!(
            placeholder_text(&chat),
            "Continue, or tell Minga what to do instead"
        );
    }

    #[test]
    fn primary_and_stop_buttons_track_idle_active_question_and_resume_states() {
        let mut chat = live_chat();
        // Empty draft: Send disabled, Stop hidden
        let p = primary_button_state(&chat);
        assert!(!p.is_continue);
        assert_eq!(p.action, None);
        assert_eq!(p.tooltip, "Send (\u{21a9})");
        assert!(!stop_button_visible(&chat));

        // Draft ready while idle -> Submit
        chat.prompt.prompt = b"refactor retry".to_vec();
        let p = primary_button_state(&chat);
        assert_eq!(
            p.action,
            Some(PrimaryAction::Submit {
                prompt_generation: 42,
                attachment_offer: 0,
            })
        );
        assert!(!stop_button_visible(&chat));

        // Active turn with queue target -> FollowUp queue + Stop visible
        chat.status = 1;
        chat.stop_target = Some(StopTarget {
            session_id: b"sess".to_vec(),
            request_id: b"req".to_vec(),
        });
        chat.queue_target = Some(GuiAgentChatQueueTarget {
            session_id: b"sess".to_vec(),
            request_id: b"req".to_vec(),
            sequence: 9,
        });
        let p = primary_button_state(&chat);
        assert_eq!(
            p.action,
            Some(PrimaryAction::Queue {
                prompt_generation: 42,
                attachment_offer: 0,
                kind: QueueKind::FollowUp,
                session_id: b"sess".to_vec(),
                request_id: b"req".to_vec(),
                sequence: 9,
            })
        );
        assert_eq!(
            p.tooltip,
            "Queue for after this turn (\u{21a9}); send now (\u{2303}\u{21a9})"
        );
        assert!(stop_button_visible(&chat));

        // Pending question -> Steering queue
        chat.question = Some(minga_wire::hand::gui_agent_chat::QuestionCard {
            offer: 1,
            focused: false,
            step: 0,
            steps: Vec::new(),
            prompt: b"Continue?".to_vec(),
            multi_select: false,
            options: Vec::new(),
            highlight: 0,
            typed: Vec::new(),
            editing: false,
            cursor: 0,
            submit_label: Vec::new(),
            queue_note: b"Queued until you answer".to_vec(),
        });
        let p = primary_button_state(&chat);
        assert_eq!(
            p.action,
            Some(PrimaryAction::Queue {
                prompt_generation: 42,
                attachment_offer: 0,
                kind: QueueKind::Steering,
                session_id: b"sess".to_vec(),
                request_id: b"req".to_vec(),
                sequence: 9,
            })
        );
        assert_eq!(p.tooltip, "Send (\u{21a9})");

        // Resume target when stopped -> Continue, Stop hidden
        chat.question = None;
        chat.status = 7;
        chat.continue_target = Some(GuiAgentChatContinueTarget {
            session_id: b"sess".to_vec(),
            request_id: b"req2".to_vec(),
        });
        let p = primary_button_state(&chat);
        assert!(p.is_continue);
        assert_eq!(p.label, "Continue");
        assert_eq!(
            p.action,
            Some(PrimaryAction::Continue {
                session_id: b"sess".to_vec(),
                request_id: b"req2".to_vec(),
            })
        );
        assert!(!stop_button_visible(&chat));

        // Non-conversation lifecycle hides Continue and prevents Submit
        chat.lifecycle = Some(ChatLifecycle {
            kind: LifecycleKind::Starting,
            reason: Vec::new(),
            remedy: LifecycleRemedy::None,
            action_label: Vec::new(),
            key_hint: Vec::new(),
            headline: Vec::new(),
            note: Vec::new(),
        });
        assert_eq!(resume_target(&chat), None);
        assert_eq!(primary_button_state(&chat).action, None);
    }

    #[test]
    fn model_tooltip_formats_provider_model_thinking_and_context() {
        let mut chat = live_chat();
        chat.model = b"Anthropic:Claude Sonnet 5".to_vec();
        chat.model_pill = "Sonnet 5 \u{b7} Low".as_bytes().to_vec();
        chat.thinking_level = b"low".to_vec();
        chat.thinking_options = vec![
            ThinkingOption {
                level: b"off".to_vec(),
                label: b"Off".to_vec(),
            },
            ThinkingOption {
                level: b"low".to_vec(),
                label: b"Low".to_vec(),
            },
        ];
        chat.context_usage = Some(GuiAgentChatContextUsage {
            label: b"38k / 200k context".to_vec(),
            detail: b"38,000 reported by the provider of a 200,000-token window".to_vec(),
        });

        assert_eq!(model_pill_label(&chat), "Sonnet 5 \u{b7} Low");
        assert_eq!(
            model_tooltip(&chat),
            "Provider: Anthropic\n\
             Model: Claude Sonnet 5\n\
             Thinking: Low\n\
             Context: 38,000 reported by the provider of a 200,000-token window\n\
             Pick model and thinking (SPC m m)"
        );

        // Falls back to label when detail is empty, and omits thinking when no options
        chat.thinking_options.clear();
        chat.context_usage = Some(GuiAgentChatContextUsage {
            label: "~900 context \u{b7} limit unknown".as_bytes().to_vec(),
            detail: Vec::new(),
        });
        assert_eq!(
            model_tooltip(&chat),
            "Provider: Anthropic\n\
             Model: Claude Sonnet 5\n\
             Context: ~900 context \u{b7} limit unknown\n\
             Pick model and thinking (SPC m m)"
        );
    }

    #[test]
    fn mode_display_names_match_protocol() {
        assert_eq!(mode_display_name(0), "NORMAL");
        assert_eq!(mode_display_name(1), "INSERT");
        assert_eq!(mode_display_name(2), "VISUAL");
        assert_eq!(mode_display_name(3), "COMMAND");
        assert_eq!(mode_display_name(4), "O-PENDING");
        assert_eq!(mode_display_name(5), "SEARCH");
        assert_eq!(mode_display_name(6), "REPLACE");
        assert_eq!(mode_display_name(99), "NORMAL");
        assert!(is_insert_mode(1));
        assert!(!is_insert_mode(0));
    }

    #[test]
    fn linux_hint_keys_replaces_macos_command_chords() {
        assert_eq!(linux_hint_keys("\u{2318}.", 0).as_deref(), Some("SPC a s"));
        assert_eq!(
            linux_hint_keys("\u{2318}.", 1).as_deref(),
            Some("\u{2303}C")
        );
        assert_eq!(linux_hint_keys("\u{2318}.", 2), None);
        assert_eq!(
            linux_hint_keys("\u{2318}\u{21a9}", 1).as_deref(),
            Some("esc \u{21a9}")
        );
        assert_eq!(linux_hint_keys("\u{21a9}", 1).as_deref(), Some("\u{21a9}"));
        assert_eq!(linux_hint_keys("\u{2318}S", 0), None);
    }

    #[test]
    fn overflow_commands_include_move_to_project() {
        assert!(OVERFLOW_COMMANDS.iter().any(|(cmd, title, help, a11y)| {
            *cmd == "agent_move_to_project"
                && *title == "Move to Project…"
                && help.contains("SPC m p")
                && *a11y == "Move to Project"
        }));
        assert!(OVERFLOW_COMMANDS.iter().any(|(cmd, title, help, a11y)| {
            *cmd == "agent_session_details"
                && *title == "Session Details"
                && help.contains("SPC m u")
                && *a11y == "Session Details"
        }));
    }

    #[test]
    fn high_context_pressure_percent_respects_high_water_mark_and_bounds() {
        assert_eq!(high_context_pressure_percent(None), None);
        let low = GuiAgentChatModelRouting {
            context_pressure_percent: 74,
            context_pressure_high: 0,
            ..GuiAgentChatModelRouting::default()
        };
        assert_eq!(high_context_pressure_percent(Some(&low)), None);
        let high = GuiAgentChatModelRouting {
            context_pressure_percent: 82,
            context_pressure_high: 1,
            ..GuiAgentChatModelRouting::default()
        };
        assert_eq!(high_context_pressure_percent(Some(&high)), Some(82));
        let unknown = GuiAgentChatModelRouting {
            context_pressure_percent: 255,
            context_pressure_high: 1,
            ..GuiAgentChatModelRouting::default()
        };
        assert_eq!(high_context_pressure_percent(Some(&unknown)), None);
    }

    #[test]
    fn stop_tooltip_prefers_stop_key_hint_and_falls_back_truthfully() {
        let mut chat = Chat::default();
        assert_eq!(stop_tooltip(&chat), "Stop");

        chat.composer_hints = vec![hint("\u{2303}C", "stop")];
        chat.prompt.vim_mode = 1;
        assert_eq!(stop_tooltip(&chat), "Stop (\u{2303}C)");

        chat.stop_key_hint = "\u{2325}.".as_bytes().to_vec();
        assert_eq!(stop_tooltip(&chat), "Stop (\u{2325}.)");
    }

    #[test]
    fn changes_button_label_degrades_cleanly_when_narrow() {
        assert_eq!(
            changes_button_label("3 files · +12 −4", "3 files", 720.0),
            "3 files · +12 −4"
        );
        assert_eq!(
            changes_button_label("3 files · +12 −4", "3 files", 420.0),
            "3 files"
        );
        assert_eq!(
            changes_button_label("3 files · +12 −4", "3 files", 0.0),
            "3 files · +12 −4"
        );
        assert_eq!(
            changes_button_label("3 files · +12 −4", "", 420.0),
            "3 files · +12 −4"
        );
    }
}
