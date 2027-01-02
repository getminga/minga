//! Conversation transcript view: speaker turn boxes, incremental message updates,
//! live/folded thinking blocks, `UserSentNow`, follow-output gating, and smooth scroll-to-bottom
//! (`AgentChatView.swift`, `TranscriptFollow.swift`).

use std::cell::{Cell, OnceCell, RefCell};
use std::collections::{HashMap, HashSet};
use std::rc::{Rc, Weak};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk::{cairo, gdk, glib, graphene, gsk};
use gtk4 as gtk;
use minga_model::conversation::{Details, HeldTranscript};
use minga_model::design_tokens::SpineState;
use minga_wire::generated::enums::AgentSendErrorRecoveryKind;
use minga_wire::generated::messages::{
    AgentTranscriptEntryDetails, GuiAgentChatPaneTarget, GuiAgentChatSendErrorRecovery,
    GuiSubagentPeek, SubagentPeekStep,
};
use minga_wire::hand::agent_conversation::{
    ApprovalCard, MessageBody, SystemLevel, TranscriptMessage, Usage,
};
use minga_wire::outbound::{GuiAction, SURFACE_AGENT_ERROR_RECOVERY, SubagentPeekAction};

use super::activity_rail::{
    RailAnalysis, RailScrollState, RailState, RailUiAction, render_activity_rail,
    render_activity_rail_with_meta, try_update_activity_rail_in_place,
};
use super::image_preview;
use super::inline_code;
use super::markdown;
use super::pane_label::{MARK_SIZE_PX, build_state_mark};
use super::tool_card::{
    ToolStepMeta, extract_diff_counts, extract_tool_parts, render_approval_fallback,
    render_tool_card_in_rail_with_meta, resolved_state,
};
use crate::assets::{AssetCache, MessageImageAttachment, MessageImageSurface};
use crate::editor::columns::checked_text;
use crate::style::{self, RoleColors, metrics};
use crate::surface::IntentSink;

/// Distance from the bottom within which the transcript still counts as following (`TranscriptFollow.bottomSlack`).
pub const BOTTOM_SLACK: f64 = 50.0;
/// Minimum upward move that pauses auto-follow (`TranscriptFollow.scrollEpsilon`).
pub const SCROLL_EPSILON: f64 = 1.0;
/// Follow-output pill fade duration (`AgentChatView.swift:323`).
pub const PILL_FADE_MS: u32 = 200;
/// Debounce window before emitting a settled `chat_visible_anchor` while unpinned.
pub const ANCHOR_DEBOUNCE_MS: u64 = 120;
/// Scroll-to-bottom ease-out duration (`AgentChatView.swift:794`).
pub const SCROLL_DURATION_US: i64 = 150_000;
/// How many of its newest lines live thinking displays (`AgentChatView.liveThinkingLines`).
pub const LIVE_THINKING_LINES: usize = 3;
/// Gap threshold between exchanges before inserting a relative-time divider (`ConversationMetrics.timeGapThresholdMs`).
pub const TIME_GAP_THRESHOLD_MS: u64 = metrics::conversation::TIME_GAP_THRESHOLD_MS;

/// Formats a token count with ASCII thousands separators (for example `571,654`).
#[must_use]
pub fn format_token_count(value: u32) -> String {
    let digits = value.to_string();
    let len = digits.len();
    let mut out = String::with_capacity(len + len / 3);
    for (idx, ch) in digits.chars().enumerate() {
        if idx > 0 && (len - idx).is_multiple_of(3) {
            out.push(',');
        }
        out.push(ch);
    }
    out
}

/// Pure gap rule comparing two Unix-millisecond timestamps and their local `(year, month, day)`.
#[must_use]
pub fn should_insert_time_divider_with_days(
    previous_unix_ms: u64,
    current_unix_ms: u64,
    previous_day: (i32, i32, i32),
    current_day: (i32, i32, i32),
) -> bool {
    if previous_unix_ms == 0 || current_unix_ms == 0 || current_unix_ms <= previous_unix_ms {
        return false;
    }
    if current_unix_ms - previous_unix_ms > TIME_GAP_THRESHOLD_MS {
        return true;
    }
    previous_day != current_day
}

fn local_datetime(unix_ms: u64) -> Option<glib::DateTime> {
    if unix_ms == 0 {
        return None;
    }
    let secs = i64::try_from(unix_ms / 1_000).ok()?;
    glib::DateTime::from_unix_utc(secs).ok()?.to_local().ok()
}

fn local_day_tuple(dt: &glib::DateTime) -> (i32, i32, i32) {
    (dt.year(), dt.month(), dt.day_of_month())
}

/// Returns whether a relative-time divider belongs between two exchange timestamps in local time.
#[must_use]
pub fn should_insert_time_divider(previous_unix_ms: u64, current_unix_ms: u64) -> bool {
    let (Some(prev), Some(curr)) = (
        local_datetime(previous_unix_ms),
        local_datetime(current_unix_ms),
    ) else {
        return false;
    };
    should_insert_time_divider_with_days(
        previous_unix_ms,
        current_unix_ms,
        local_day_tuple(&prev),
        local_day_tuple(&curr),
    )
}

/// Pure relative-time formatter matching macOS `AgentConversationTime.relativeLabel`.
#[must_use]
pub fn format_relative_time_parts(
    elapsed_secs: i64,
    same_day: bool,
    is_yesterday: bool,
    exact_time: &str,
    month_day: &str,
) -> String {
    if elapsed_secs < 60 {
        return "Just now".to_string();
    }
    if same_day {
        if elapsed_secs < 3_600 {
            return format!("{}m ago", elapsed_secs / 60);
        }
        return format!("{}h ago", elapsed_secs / 3_600);
    }
    if is_yesterday {
        return format!("Yesterday, {exact_time}");
    }
    month_day.to_string()
}

/// Formats a Unix-millisecond timestamp as a local clock string (for example `"4:12 PM"`).
#[must_use]
pub fn format_exact_local_time(unix_ms: u64) -> Option<String> {
    let dt = local_datetime(unix_ms)?;
    dt.format("%-I:%M %p").ok().map(|s| s.trim().to_string())
}

/// Formats a relative-time divider label for `occurred_at_unix_ms` relative to `now_unix_ms`.
#[must_use]
pub fn format_relative_time_label(occurred_at_unix_ms: u64, now_unix_ms: u64) -> Option<String> {
    let dt = local_datetime(occurred_at_unix_ms)?;
    let now = local_datetime(now_unix_ms)?;
    let elapsed_secs = now.to_unix().saturating_sub(dt.to_unix());
    let same_day = local_day_tuple(&dt) == local_day_tuple(&now);
    let is_yesterday = now
        .add_days(-1)
        .is_ok_and(|y| local_day_tuple(&dt) == local_day_tuple(&y));
    let exact_time = dt
        .format("%-I:%M %p")
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    let month_day = dt
        .format("%b %-d")
        .map(|s| s.to_string())
        .unwrap_or_default();
    Some(format_relative_time_parts(
        elapsed_secs,
        same_day,
        is_yesterday,
        &exact_time,
        &month_day,
    ))
}

/// Formats the hover-only metadata line for a prompt or closing Minga reply.
#[must_use]
pub fn format_hover_metadata(occurred_at_unix_ms: u64, usage: Option<Usage>) -> Option<String> {
    format_hover_metadata_for_turn(0, occurred_at_unix_ms, usage)
}

/// Formats the hover-only metadata line, prepending `Turn N` when `turn_number > 0`.
#[must_use]
pub fn format_hover_metadata_for_turn(
    turn_number: u32,
    occurred_at_unix_ms: u64,
    usage: Option<Usage>,
) -> Option<String> {
    let mut parts = Vec::new();
    if turn_number > 0 {
        parts.push(format!("Turn {turn_number}"));
    }
    if let Some(time) = format_exact_local_time(occurred_at_unix_ms) {
        parts.push(time);
    }
    if let Some(u) = usage {
        parts.push(format!(
            "\u{2191} {} \u{2193} {}",
            format_token_count(u.input),
            format_token_count(u.output)
        ));
        if u.cost_micros > 0 {
            parts.push(reported_cost(u.cost_micros));
        }
    }
    if parts.is_empty() {
        None
    } else {
        Some(parts.join(" \u{00b7} "))
    }
}

/// Formats the metadata and contextual shortcut strip revealed while a transcript item holds keyboard focus.
#[must_use]
pub fn format_focus_metadata_line(
    occurred_at_unix_ms: u64,
    usage: Option<Usage>,
    keys: &[&str],
) -> String {
    format_focus_metadata_line_for_turn(0, occurred_at_unix_ms, usage, keys)
}

/// Formats the focus metadata and shortcut strip, prepending `Turn N` when `turn_number > 0`.
#[must_use]
pub fn format_focus_metadata_line_for_turn(
    turn_number: u32,
    occurred_at_unix_ms: u64,
    usage: Option<Usage>,
    keys: &[&str],
) -> String {
    let mut parts = Vec::new();
    if let Some(meta) = format_hover_metadata_for_turn(turn_number, occurred_at_unix_ms, usage) {
        parts.push(meta);
    }
    for key in keys {
        if !key.is_empty() {
            parts.push((*key).to_string());
        }
    }
    parts.join(" \u{00b7} ")
}

/// Inline contextual shortcut hint for a focused activity rail.
#[must_use]
pub fn rail_focus_hint_text(folded: bool) -> &'static str {
    if folded {
        "\u{21a9} / za expand"
    } else {
        "\u{21a9} / za fold"
    }
}

/// Tracks the per-conversation `rail_toggle_gen` baseline (`docs/GUI_PROTOCOL.md` section 0x1B).
/// The first observed generation establishes the baseline and returns `None`; only strictly
/// increasing generations with a non-zero `entry_id` return `Some(entry_id)`.
pub fn next_rail_toggle_target(
    baseline: &mut Option<u32>,
    toggle_gen: u32,
    entry_id: u32,
) -> Option<u32> {
    let Some(prev) = *baseline else {
        *baseline = Some(toggle_gen);
        return None;
    };
    if toggle_gen > prev {
        *baseline = Some(toggle_gen);
        (entry_id > 0).then_some(entry_id)
    } else {
        None
    }
}

/// One-shot transcript scroll commands delivered in section `0x1B` (`docs/GUI_PROTOCOL.md`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ScrollCommand {
    PageDown = 1,
    PageUp = 2,
    Bottom = 3,
    Top = 4,
}

impl ScrollCommand {
    #[must_use]
    pub fn from_wire(raw: u8) -> Option<Self> {
        match raw {
            1 => Some(Self::PageDown),
            2 => Some(Self::PageUp),
            3 => Some(Self::Bottom),
            4 => Some(Self::Top),
            _ => None,
        }
    }
}

/// Tracks the per-conversation `scroll_gen` baseline (`docs/GUI_PROTOCOL.md` section 0x1B).
/// The first observed generation establishes the baseline and returns `None`; strictly
/// increasing generations return the latest `ScrollCommand` once and advance the baseline.
pub fn next_scroll_command(
    baseline: &mut Option<u32>,
    scroll_gen: u32,
    scroll_cmd: u8,
) -> Option<ScrollCommand> {
    let Some(prev) = *baseline else {
        *baseline = Some(scroll_gen);
        return None;
    };
    if scroll_gen > prev {
        *baseline = Some(scroll_gen);
        ScrollCommand::from_wire(scroll_cmd)
    } else {
        None
    }
}

/// Vertical bounds of one navigable transcript item relative to the transcript list box.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct NavigableItemBounds {
    pub entry_id: u32,
    pub block_index: i32,
    pub top_y: f64,
    pub bottom_y: f64,
}

impl NavigableItemBounds {
    fn distance_to(self, center_y: f64) -> f64 {
        if center_y < self.top_y {
            self.top_y - center_y
        } else if center_y > self.bottom_y {
            center_y - self.bottom_y
        } else {
            0.0
        }
    }
}

/// Selects the navigable transcript item intersecting the vertical center of the viewport,
/// preferring a fenced code block card over its enclosing reply, and falling back to the
/// nearest navigable item when the center lands on a gap or divider (`docs/GUI_PROTOCOL.md`).
#[must_use]
pub fn select_center_navigable_item(
    items: &[NavigableItemBounds],
    viewport_top: f64,
    viewport_height: f64,
) -> Option<(u32, i32)> {
    if items.is_empty() || viewport_height <= 0.0 {
        return None;
    }
    let center_y = viewport_top + viewport_height * 0.5;
    if let Some(code_block) = items
        .iter()
        .find(|item| item.block_index >= 0 && item.top_y <= center_y && center_y <= item.bottom_y)
    {
        return Some((code_block.entry_id, code_block.block_index));
    }
    if let Some(whole) = items
        .iter()
        .find(|item| item.top_y <= center_y && center_y <= item.bottom_y)
    {
        return Some((whole.entry_id, whole.block_index));
    }
    items
        .iter()
        .min_by(|lhs, rhs| {
            let ld = lhs.distance_to(center_y);
            let rd = rhs.distance_to(center_y);
            ld.total_cmp(&rd)
                .then_with(|| rhs.block_index.cmp(&lhs.block_index))
        })
        .map(|item| (item.entry_id, item.block_index))
}

/// Returns whether a half-page scroll command lands inside the bottom follow threshold.
#[must_use]
pub fn half_page_reaches_bottom(direction: f64, target: f64, max_val: f64) -> bool {
    direction > 0.0 && max_val - target <= BOTTOM_SLACK
}

/// Cancels a pending debounced anchor report when the epoch changes or auto-follow resumes.
#[cfg(test)]
fn should_emit_debounced_anchor(expected_gen: u64, current_gen: u64, is_following: bool) -> bool {
    expected_gen == current_gen && !is_following
}

/// Transcript item currently holding keyboard focus (section 0x1B).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TranscriptFocusState {
    pub entry_id: u32,
    pub block_index: i32,
}

impl Default for TranscriptFocusState {
    fn default() -> Self {
        Self {
            entry_id: 0,
            block_index: -1,
        }
    }
}

fn add_usage(lhs: Usage, rhs: Usage) -> Usage {
    Usage {
        input: lhs.input.saturating_add(rhs.input),
        output: lhs.output.saturating_add(rhs.output),
        cache_read: lhs.cache_read.saturating_add(rhs.cache_read),
        cache_write: lhs.cache_write.saturating_add(rhs.cache_write),
        cost_micros: lhs.cost_micros.saturating_add(rhs.cost_micros),
    }
}

static STORYBOARD_MODE: AtomicBool = AtomicBool::new(false);

/// Disables live background timers (such as relative-time divider refreshes) during Storyboard captures.
pub fn set_storyboard_mode(enabled: bool) {
    STORYBOARD_MODE.store(enabled, Ordering::Relaxed);
}

/// Returns whether Storyboard capture mode is active (suppressing live background timers).
pub(super) fn is_storyboard_mode() -> bool {
    STORYBOARD_MODE.load(Ordering::Relaxed)
}

/// Returns whether a time divider should schedule a 60-second live refresh timer.
/// Text timestamp updates are not motion, so `reduce_motion` does not gate them;
/// only Storyboard captures and injected test clocks suppress the timer.
#[must_use]
pub fn should_schedule_divider_refresh(
    storyboard_mode: bool,
    reference_now_unix_ms: Option<u64>,
) -> bool {
    !storyboard_mode && reference_now_unix_ms.is_none()
}

fn current_unix_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .ok()
        .and_then(|d| u64::try_from(d.as_millis()).ok())
        .unwrap_or(0)
}

/// Hook allowing Wave 4A-3 (`approval_card.rs`) to replace the fallback inline approval card
/// without touching `transcript.rs`.
pub type ApprovalCardHook = Rc<dyn Fn(u32, &ApprovalCard, bool, &IntentSink) -> gtk::Widget>;

/// Hook allowing `AgentChatSurface` to pass companion `0xB9` entry details into `AgentApprovalCard`.
pub type ApprovalCardDetailsHook = Rc<
    dyn Fn(
        u32,
        &ApprovalCard,
        Option<&AgentTranscriptEntryDetails>,
        bool,
        &IntentSink,
    ) -> gtk::Widget,
>;

/// Footer chip decoded from `gui_agent_transcript_details` (`0xB9`) (`CoreAgentTranscript.swift`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ReplyFooter {
    Waiting { label: String },
    Changed { label: String, duration: String },
}

/// Extracts the reply footer from companion `0xB9` entry details (`1` waiting, `2` changed).
#[must_use]
pub fn reply_footer_of(detail: Option<&Details>) -> Option<ReplyFooter> {
    let detail = detail?;
    match detail.footer_kind {
        1 => {
            let label = checked_text(&detail.footer_label).into_owned();
            (!label.is_empty()).then_some(ReplyFooter::Waiting { label })
        }
        2 => {
            let label = checked_text(&detail.footer_label).into_owned();
            let duration = checked_text(&detail.footer_duration).into_owned();
            (!label.is_empty()).then_some(ReplyFooter::Changed { label, duration })
        }
        _ => None,
    }
}

/// Measured scroll geometry of the transcript viewport (`TranscriptScrollGeometry`).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ScrollGeometry {
    pub offset_y: f64,
    pub visible_height: f64,
    pub content_height: f64,
    pub row_count: usize,
}

impl ScrollGeometry {
    pub fn distance_from_bottom(self) -> f64 {
        self.content_height - (self.offset_y + self.visible_height)
    }
}

/// Outcome of one geometry change (`TranscriptFollow.Decision`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FollowDecision {
    Following { catch_up: bool },
    Holding,
}

/// Pure decision function matching `TranscriptFollow.decide`.
pub fn decide_follow(
    following: bool,
    turn_active: bool,
    old: ScrollGeometry,
    new: ScrollGeometry,
) -> FollowDecision {
    if new.distance_from_bottom() <= BOTTOM_SLACK {
        return FollowDecision::Following { catch_up: false };
    }
    if !following {
        return FollowDecision::Holding;
    }
    if old.offset_y - new.offset_y >= SCROLL_EPSILON {
        return FollowDecision::Holding;
    }
    if new.visible_height < old.visible_height {
        return FollowDecision::Following { catch_up: true };
    }
    if new.content_height > old.content_height {
        let output_arrived = turn_active || new.row_count > old.row_count;
        return if output_arrived {
            FollowDecision::Following { catch_up: true }
        } else {
            FollowDecision::Holding
        };
    }
    FollowDecision::Following { catch_up: false }
}

/// Returns the last `count` non-empty lines of `text` (`AgentChatView.lastLines`).
pub fn last_lines(text: &str, count: usize) -> String {
    let lines: Vec<&str> = text.lines().filter(|l| !l.is_empty()).collect();
    let start = lines.len().saturating_sub(count);
    lines[start..].join("\n")
}

/// Formats reported cost in micro-dollars (`AgentChatView.reportedCost`).
pub fn reported_cost(micros: u32) -> String {
    let dollars = micros / 1_000_000;
    let mut fraction = micros % 1_000_000;
    let mut places = 6usize;
    while places > 2 && fraction.is_multiple_of(10) {
        fraction /= 10;
        places -= 1;
    }
    format!("${dollars}.{fraction:0places$}")
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Speaker {
    You,
    Minga,
    System,
}

/// One display entry inside a speaker turn.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DisplayItem {
    Single {
        msg: Arc<TranscriptMessage>,
        is_last: bool,
    },
    ActivityRail {
        id: u32,
        entries: Vec<Arc<TranscriptMessage>>,
        is_active_phase: bool,
        followed_by_prose: bool,
    },
    MilestoneGroup {
        first_id: u32,
        entry_ids: Vec<u32>,
        labels: Vec<String>,
    },
    TimeDivider {
        anchor_id: u32,
        occurred_at_unix_ms: u64,
    },
    WorkingPlaceholder,
}

/// One visual speaker turn containing contiguous entries of the same speaker.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TurnGroup {
    pub speaker: Speaker,
    pub top_gap: i32,
    pub occurred_at_unix_ms: u64,
    pub turn_number: u32,
    pub usage: Option<Usage>,
    pub footer: Option<ReplyFooter>,
    pub items: Vec<DisplayItem>,
}

/// Segmented transcript output matching Swift `AgentTranscriptSegmentation.Result`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SegmentationResult {
    pub turns: Vec<TurnGroup>,
    pub active_user_id: Option<u32>,
    pub active_user_text: Option<String>,
}

/// Extracts a normalized short milestone label (`AgentChatView.swift:shortMilestoneLabel`),
/// stripping wrapping `"──"` markers and rejecting errors, multi-line strings, or strings over
/// `MILESTONE_MAX_LENGTH` characters.
#[must_use]
pub fn short_milestone_label(text: &str, is_error: bool) -> Option<String> {
    if is_error || text.contains('\n') || text.contains('\r') {
        return None;
    }
    let mut stripped = text.trim();
    while let Some(rest) = stripped.strip_prefix("\u{2500}\u{2500}") {
        stripped = rest.trim();
    }
    while let Some(rest) = stripped.strip_suffix("\u{2500}\u{2500}") {
        stripped = rest.trim();
    }
    if stripped.is_empty() || stripped.chars().count() > metrics::conversation::MILESTONE_MAX_LENGTH
    {
        return None;
    }
    Some(stripped.to_string())
}

fn is_narrative_prose(msg: &TranscriptMessage) -> bool {
    matches!(
        msg.body,
        MessageBody::Assistant { .. }
            | MessageBody::StyledAssistant { .. }
            | MessageBody::AssistantMarkdown { .. }
    )
}

fn needs_immediate_working_placeholder(last_message: Option<&Arc<TranscriptMessage>>) -> bool {
    let Some(last) = last_message else {
        return true;
    };
    match &last.body {
        MessageBody::Assistant { .. }
        | MessageBody::StyledAssistant { .. }
        | MessageBody::AssistantMarkdown { .. }
        | MessageBody::ApprovalToolCall(_) => false,
        MessageBody::Thinking { collapsed, .. } => *collapsed,
        body => {
            if let Some(parts) = extract_tool_parts(body) {
                resolved_state(parts.header) != SpineState::Working
            } else {
                true
            }
        }
    }
}

/// Segments resident messages into activity rails, grouped milestones, unboxed system notices,
/// relative-time gap dividers, speaker turns with folded usage, and an immediate `Working…` placeholder.
pub fn segment_transcript<'a>(
    messages: impl IntoIterator<Item = &'a Arc<TranscriptMessage>>,
    peek_entry_ids: &HashSet<u32>,
    show_working_tail: bool,
) -> SegmentationResult {
    segment_transcript_with_details(messages, &[], peek_entry_ids, show_working_tail)
}

/// Segments resident messages alongside their companion `0xB9` entry timestamps.
pub fn segment_transcript_with_details<'a>(
    messages: impl IntoIterator<Item = &'a Arc<TranscriptMessage>>,
    details: &[Option<Details>],
    peek_entry_ids: &HashSet<u32>,
    show_working_tail: bool,
) -> SegmentationResult {
    segment_transcript_layout(messages, details, peek_entry_ids, show_working_tail, None)
}

fn segment_transcript_layout<'a>(
    messages: impl IntoIterator<Item = &'a Arc<TranscriptMessage>>,
    details: &[Option<Details>],
    peek_entry_ids: &HashSet<u32>,
    show_working_tail: bool,
    mut kickoff_prompt: Option<&[u8]>,
) -> SegmentationResult {
    let entries: Vec<&Arc<TranscriptMessage>> = messages.into_iter().collect();
    let total = entries.len();

    struct RawTurnItem {
        speaker: Speaker,
        anchor_id: u32,
        occurred_at_unix_ms: u64,
        turn_number: u32,
        usage: Option<Usage>,
        footer: Option<ReplyFooter>,
        item: DisplayItem,
    }

    let mut raw: Vec<RawTurnItem> = Vec::new();
    let mut active_user_id: Option<u32> = None;
    let mut active_user_text: Option<String> = None;

    let mut rail_entries: Vec<Arc<TranscriptMessage>> = Vec::new();
    let mut rail_first_id: Option<u32> = None;
    let mut rail_occurred_at_ms: u64 = 0;
    let mut rail_footer: Option<ReplyFooter> = None;
    let mut milestone_first_id: Option<u32> = None;
    let mut milestone_entry_ids: Vec<u32> = Vec::new();
    let mut milestone_labels: Vec<String> = Vec::new();
    let mut last_message: Option<&Arc<TranscriptMessage>> = None;

    let flush_rail = |raw: &mut Vec<RawTurnItem>,
                      rail_entries: &mut Vec<Arc<TranscriptMessage>>,
                      rail_first_id: &mut Option<u32>,
                      rail_occurred_at_ms: &mut u64,
                      rail_footer: &mut Option<ReplyFooter>,
                      followed_by_prose: bool,
                      is_active_phase: bool| {
        if let Some(id) = rail_first_id.take()
            && !rail_entries.is_empty()
        {
            let occurred_at = std::mem::take(rail_occurred_at_ms);
            let footer = rail_footer.take();
            raw.push(RawTurnItem {
                speaker: Speaker::Minga,
                anchor_id: id,
                occurred_at_unix_ms: occurred_at,
                turn_number: 0,
                usage: None,
                item: DisplayItem::ActivityRail {
                    id,
                    entries: std::mem::take(rail_entries),
                    is_active_phase,
                    followed_by_prose,
                },
                footer,
            });
        } else {
            rail_entries.clear();
            *rail_first_id = None;
            *rail_occurred_at_ms = 0;
            *rail_footer = None;
        }
    };

    let flush_milestones = |raw: &mut Vec<RawTurnItem>,
                            milestone_first_id: &mut Option<u32>,
                            milestone_entry_ids: &mut Vec<u32>,
                            milestone_labels: &mut Vec<String>| {
        if let Some(first_id) = milestone_first_id.take()
            && !milestone_labels.is_empty()
        {
            raw.push(RawTurnItem {
                speaker: Speaker::System,
                anchor_id: first_id,
                occurred_at_unix_ms: 0,
                turn_number: 0,
                usage: None,
                item: DisplayItem::MilestoneGroup {
                    first_id,
                    entry_ids: std::mem::take(milestone_entry_ids),
                    labels: std::mem::take(milestone_labels),
                },
                footer: None,
            });
        } else {
            milestone_entry_ids.clear();
            milestone_labels.clear();
            *milestone_first_id = None;
        }
    };

    for (idx, msg) in entries.into_iter().enumerate() {
        if let MessageBody::User { text } = &msg.body
            && kickoff_prompt.take().is_some_and(|prompt| text == prompt)
        {
            continue;
        }
        last_message = Some(msg);
        let entry_detail = details.get(idx).and_then(Option::as_ref);
        let entry_occurred_at_ms = entry_detail.map_or(0, |d| d.occurred_at_unix_ms);
        let entry_turn_number = entry_detail.map_or(0, |d| d.turn_number);
        let entry_footer = reply_footer_of(entry_detail);

        if let MessageBody::User { text } = &msg.body {
            active_user_id = Some(msg.id);
            active_user_text = Some(checked_text(text).into_owned());
        }

        if let MessageBody::Usage(usage) = &msg.body {
            flush_rail(
                &mut raw,
                &mut rail_entries,
                &mut rail_first_id,
                &mut rail_occurred_at_ms,
                &mut rail_footer,
                false,
                false,
            );
            for prev in raw.iter_mut().rev() {
                if prev.speaker == Speaker::Minga {
                    prev.usage = Some(prev.usage.map_or(*usage, |u| add_usage(u, *usage)));
                    break;
                }
                if prev.speaker == Speaker::You {
                    break;
                }
            }
            continue;
        }

        let is_rail_activity = !peek_entry_ids.contains(&msg.id)
            && (matches!(msg.body, MessageBody::Thinking { .. })
                || extract_tool_parts(&msg.body).is_some());

        if is_rail_activity {
            flush_milestones(
                &mut raw,
                &mut milestone_first_id,
                &mut milestone_entry_ids,
                &mut milestone_labels,
            );
            if rail_first_id.is_none() {
                rail_first_id = Some(msg.id);
                rail_occurred_at_ms = entry_occurred_at_ms;
                rail_footer = entry_footer;
            } else {
                if entry_occurred_at_ms > 0 {
                    rail_occurred_at_ms = entry_occurred_at_ms;
                }
                if entry_footer.is_some() {
                    rail_footer = entry_footer;
                }
            }
            rail_entries.push(Arc::clone(msg));
        } else {
            let is_prose = is_narrative_prose(msg);
            flush_rail(
                &mut raw,
                &mut rail_entries,
                &mut rail_first_id,
                &mut rail_occurred_at_ms,
                &mut rail_footer,
                is_prose,
                false,
            );

            match &msg.body {
                MessageBody::System { level, text } => {
                    if let Some(label) =
                        short_milestone_label(&checked_text(text), *level == SystemLevel::Error)
                    {
                        if milestone_first_id.is_none() {
                            milestone_first_id = Some(msg.id);
                        }
                        milestone_entry_ids.push(msg.id);
                        milestone_labels.push(label);
                    } else {
                        flush_milestones(
                            &mut raw,
                            &mut milestone_first_id,
                            &mut milestone_entry_ids,
                            &mut milestone_labels,
                        );
                        raw.push(RawTurnItem {
                            speaker: Speaker::System,
                            anchor_id: msg.id,
                            occurred_at_unix_ms: 0,
                            turn_number: 0,
                            usage: None,
                            footer: None,
                            item: DisplayItem::Single {
                                msg: Arc::clone(msg),
                                is_last: idx + 1 == total,
                            },
                        });
                    }
                }
                _ => {
                    flush_milestones(
                        &mut raw,
                        &mut milestone_first_id,
                        &mut milestone_entry_ids,
                        &mut milestone_labels,
                    );
                    let speaker = if matches!(msg.body, MessageBody::User { .. }) {
                        Speaker::You
                    } else {
                        Speaker::Minga
                    };
                    raw.push(RawTurnItem {
                        speaker,
                        anchor_id: msg.id,
                        occurred_at_unix_ms: entry_occurred_at_ms,
                        turn_number: if speaker == Speaker::You {
                            entry_turn_number
                        } else {
                            0
                        },
                        usage: None,
                        footer: if speaker == Speaker::Minga {
                            entry_footer
                        } else {
                            None
                        },
                        item: DisplayItem::Single {
                            msg: Arc::clone(msg),
                            is_last: idx + 1 == total,
                        },
                    });
                }
            }
        }
    }

    let has_trailing_rail = rail_first_id.is_some();
    flush_rail(
        &mut raw,
        &mut rail_entries,
        &mut rail_first_id,
        &mut rail_occurred_at_ms,
        &mut rail_footer,
        false,
        show_working_tail,
    );
    flush_milestones(
        &mut raw,
        &mut milestone_first_id,
        &mut milestone_entry_ids,
        &mut milestone_labels,
    );

    if show_working_tail && !has_trailing_rail && needs_immediate_working_placeholder(last_message)
    {
        raw.push(RawTurnItem {
            speaker: Speaker::Minga,
            anchor_id: 0,
            occurred_at_unix_ms: 0,
            turn_number: 0,
            usage: None,
            footer: None,
            item: DisplayItem::WorkingPlaceholder,
        });
    }

    // Merge consecutive `Speaker::Minga` items into one visual Minga turn box.
    struct MergedTurn {
        speaker: Speaker,
        anchor_id: u32,
        occurred_at_unix_ms: u64,
        turn_number: u32,
        usage: Option<Usage>,
        footer: Option<ReplyFooter>,
        items: Vec<DisplayItem>,
    }

    let mut raw_turns: Vec<MergedTurn> = Vec::with_capacity(raw.len());
    for entry in raw {
        if entry.speaker == Speaker::Minga
            && let Some(last) = raw_turns.last_mut()
            && last.speaker == Speaker::Minga
        {
            if entry.occurred_at_unix_ms > 0 {
                last.occurred_at_unix_ms = entry.occurred_at_unix_ms;
            }
            if let Some(usage) = entry.usage {
                last.usage = Some(last.usage.map_or(usage, |u| add_usage(u, usage)));
            }
            if entry.footer.is_some() {
                last.footer = entry.footer;
            }
            last.items.push(entry.item);
        } else {
            raw_turns.push(MergedTurn {
                speaker: entry.speaker,
                anchor_id: entry.anchor_id,
                occurred_at_unix_ms: entry.occurred_at_unix_ms,
                turn_number: entry.turn_number,
                usage: entry.usage,
                footer: entry.footer,
                items: vec![entry.item],
            });
        }
    }

    let mut turns = Vec::with_capacity(raw_turns.len());
    let mut has_spoken_minga_since_last_you = false;
    let mut previous_exchange_unix_ms: u64 = 0;

    for (idx, turn) in raw_turns.into_iter().enumerate() {
        let prev_speaker = if idx > 0 {
            turns.last().map(|t: &TurnGroup| t.speaker)
        } else {
            None
        };
        let is_exchange_boundary = (turn.speaker == Speaker::You && idx > 0)
            || (turn.speaker == Speaker::Minga
                && prev_speaker != Some(Speaker::Minga)
                && prev_speaker != Some(Speaker::You)
                && idx > 0);
        let mut inserted_divider = false;
        if is_exchange_boundary
            && should_insert_time_divider(previous_exchange_unix_ms, turn.occurred_at_unix_ms)
        {
            turns.push(TurnGroup {
                speaker: Speaker::System,
                top_gap: metrics::spacing::SECTION as i32,
                occurred_at_unix_ms: turn.occurred_at_unix_ms,
                turn_number: 0,
                usage: None,
                footer: None,
                items: vec![DisplayItem::TimeDivider {
                    anchor_id: turn.anchor_id,
                    occurred_at_unix_ms: turn.occurred_at_unix_ms,
                }],
            });
            inserted_divider = true;
        }

        let top_gap = if inserted_divider {
            metrics::spacing::MD as i32
        } else if idx == 0 {
            0
        } else {
            match turn.speaker {
                Speaker::System | Speaker::Minga => metrics::spacing::MD as i32,
                Speaker::You => {
                    if has_spoken_minga_since_last_you {
                        metrics::spacing::SECTION as i32
                    } else {
                        metrics::spacing::MD as i32
                    }
                }
            }
        };
        match turn.speaker {
            Speaker::You => {
                has_spoken_minga_since_last_you = false;
                previous_exchange_unix_ms = turn.occurred_at_unix_ms;
            }
            Speaker::Minga => {
                has_spoken_minga_since_last_you = true;
                if turn.occurred_at_unix_ms > 0 {
                    previous_exchange_unix_ms = turn.occurred_at_unix_ms;
                }
            }
            Speaker::System => {}
        }
        turns.push(TurnGroup {
            speaker: turn.speaker,
            top_gap,
            occurred_at_unix_ms: turn.occurred_at_unix_ms,
            turn_number: if turn.speaker == Speaker::You {
                turn.turn_number
            } else {
                0
            },
            usage: turn.usage,
            footer: turn.footer,
            items: turn.items,
        });
    }

    SegmentationResult {
        turns,
        active_user_id,
        active_user_text,
    }
}

/// Groups resident messages into speaker turns using default non-active segmentation.
pub fn build_turns<'a>(
    messages: impl IntoIterator<Item = &'a Arc<TranscriptMessage>>,
) -> Vec<TurnGroup> {
    segment_transcript(messages, &HashSet::new(), false).turns
}

#[derive(Clone, PartialEq, Eq)]
struct ItemSnapshot {
    item: DisplayItem,
    epoch: u32,
    rail_folded: bool,
    unacknowledged_attention_id: Option<u32>,
    actions_enabled: bool,
    apply_enabled: bool,
    peek_step: Option<(u16, SubagentPeekStep)>,
    theme_generation: u64,
    message_images_sig: Vec<(String, bool, bool)>,
    error_recovery: Option<GuiAgentChatSendErrorRecovery>,
    details: Option<Details>,
    step_meta: Vec<(u32, ToolStepMeta)>,
}

impl ItemSnapshot {
    fn same_content(&self, other: &ItemSnapshot) -> bool {
        if self.epoch != other.epoch
            || self.rail_folded != other.rail_folded
            || self.unacknowledged_attention_id != other.unacknowledged_attention_id
            || self.actions_enabled != other.actions_enabled
            || self.apply_enabled != other.apply_enabled
            || self.peek_step != other.peek_step
            || self.theme_generation != other.theme_generation
            || self.message_images_sig != other.message_images_sig
            || self.error_recovery != other.error_recovery
            || self.details != other.details
            || self.step_meta != other.step_meta
        {
            return false;
        }
        match (&self.item, &other.item) {
            (
                DisplayItem::Single {
                    msg: a,
                    is_last: la,
                },
                DisplayItem::Single {
                    msg: b,
                    is_last: lb,
                },
            ) => la == lb && (Arc::ptr_eq(a, b) || a == b),
            (
                DisplayItem::ActivityRail {
                    id: ia,
                    entries: ea,
                    is_active_phase: aa,
                    followed_by_prose: pa,
                },
                DisplayItem::ActivityRail {
                    id: ib,
                    entries: eb,
                    is_active_phase: ab,
                    followed_by_prose: pb,
                },
            ) => {
                ia == ib
                    && aa == ab
                    && pa == pb
                    && ea.len() == eb.len()
                    && ea
                        .iter()
                        .zip(eb.iter())
                        .all(|(a, b)| Arc::ptr_eq(a, b) || a == b)
            }
            (
                DisplayItem::MilestoneGroup {
                    first_id: ia,
                    entry_ids: ea,
                    labels: la,
                },
                DisplayItem::MilestoneGroup {
                    first_id: ib,
                    entry_ids: eb,
                    labels: lb,
                },
            ) => ia == ib && ea == eb && la == lb,
            (
                DisplayItem::TimeDivider {
                    anchor_id: ia,
                    occurred_at_unix_ms: ta,
                },
                DisplayItem::TimeDivider {
                    anchor_id: ib,
                    occurred_at_unix_ms: tb,
                },
            ) => ia == ib && ta == tb,
            (DisplayItem::WorkingPlaceholder, DisplayItem::WorkingPlaceholder) => true,
            _ => false,
        }
    }

    fn key(&self) -> ItemKey {
        match &self.item {
            DisplayItem::Single { msg, .. } => ItemKey::Single(msg.id),
            DisplayItem::ActivityRail { id, .. } => ItemKey::ActivityRail(*id),
            DisplayItem::MilestoneGroup { first_id, .. } => ItemKey::MilestoneGroup(*first_id),
            DisplayItem::TimeDivider { anchor_id, .. } => ItemKey::TimeDivider(*anchor_id),
            DisplayItem::WorkingPlaceholder => ItemKey::WorkingPlaceholder,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ItemKey {
    Single(u32),
    ActivityRail(u32),
    MilestoneGroup(u32),
    TimeDivider(u32),
    WorkingPlaceholder,
}

impl ItemKey {
    fn has_nonzero_id(self) -> bool {
        matches!(
            self,
            Self::Single(id)
                | Self::ActivityRail(id)
                | Self::MilestoneGroup(id)
                | Self::TimeDivider(id)
                if id > 0
        )
    }
}

mod turn_box_imp {
    use super::*;

    pub struct TurnBox {
        pub(super) radius: Cell<f32>,
        pub(super) fill_alpha: Cell<f32>,
        pub(super) edge_width: Cell<f32>,
    }

    impl Default for TurnBox {
        fn default() -> Self {
            Self {
                radius: Cell::new(10.0),
                fill_alpha: Cell::new(0.035),
                edge_width: Cell::new(3.0),
            }
        }
    }

    #[glib::object_subclass]
    impl ObjectSubclass for TurnBox {
        const NAME: &'static str = "MingaAgentTurnBox";
        type Type = super::TurnBox;
        type ParentType = gtk::Widget;

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-turn-box");
        }
    }

    impl ObjectImpl for TurnBox {
        fn constructed(&self) {
            self.parent_constructed();
            self.obj().set_layout_manager(Some(gtk::BinLayout::new()));
            self.obj().set_hexpand(true);
        }

        fn dispose(&self) {
            while let Some(child) = self.obj().first_child() {
                child.unparent();
            }
        }
    }

    impl WidgetImpl for TurnBox {
        fn snapshot(&self, snapshot: &gtk::Snapshot) {
            let obj = self.obj();
            let w = obj.width() as f32;
            let h = obj.height() as f32;
            if w > 0.0 && h > 0.0 {
                let r = self.radius.get().min(w / 2.0).min(h / 2.0);
                let bounds = graphene::Rect::new(0.0, 0.0, w, h);
                let rounded = gsk::RoundedRect::from_rect(bounds, r);
                let accent = obj.color();
                let is_backdrop = obj.state_flags().contains(gtk::StateFlags::BACKDROP);
                let alpha = if is_backdrop {
                    self.fill_alpha.get() * 0.5
                } else {
                    self.fill_alpha.get()
                };
                let fill = gdk::RGBA::new(accent.red(), accent.green(), accent.blue(), alpha);

                snapshot.push_rounded_clip(&rounded);
                snapshot.append_color(&fill, &bounds);
                snapshot.append_color(
                    &accent,
                    &graphene::Rect::new(0.0, 0.0, self.edge_width.get(), h),
                );
                snapshot.pop();
            }
            self.parent_snapshot(snapshot);
        }
    }
}

glib::wrapper! {
    pub struct TurnBox(ObjectSubclass<turn_box_imp::TurnBox>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl TurnBox {
    pub fn new(radius: f32, fill_alpha: f32, edge_width: f32, css_class: &str) -> TurnBox {
        let obj: TurnBox = glib::Object::new();
        let imp = obj.imp();
        imp.radius.set(radius);
        imp.fill_alpha.set(fill_alpha);
        imp.edge_width.set(edge_width);
        obj.add_css_class(css_class);
        obj
    }

    pub fn set_child(&self, child: &impl IsA<gtk::Widget>) {
        while let Some(prev) = self.first_child() {
            prev.unparent();
        }
        child.set_parent(self);
    }
}

mod reading_column_imp {
    use super::*;

    pub struct ReadingColumn {
        pub(super) max_width: Cell<i32>,
        pub(super) inset: Cell<i32>,
        pub(super) clamped: Cell<bool>,
    }

    impl Default for ReadingColumn {
        fn default() -> Self {
            Self {
                max_width: Cell::new(metrics::conversation::READING_MAX_WIDTH_PX as i32),
                inset: Cell::new(metrics::spacing::XL as i32),
                clamped: Cell::new(true),
            }
        }
    }

    #[glib::object_subclass]
    impl ObjectSubclass for ReadingColumn {
        const NAME: &'static str = "MingaAgentReadingColumn";
        type Type = super::ReadingColumn;
        type ParentType = gtk::Widget;

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-reading-column");
        }
    }

    impl ObjectImpl for ReadingColumn {
        fn constructed(&self) {
            self.parent_constructed();
            self.obj().set_hexpand(true);
        }

        fn dispose(&self) {
            while let Some(child) = self.obj().first_child() {
                child.unparent();
            }
        }
    }

    impl WidgetImpl for ReadingColumn {
        fn request_mode(&self) -> gtk::SizeRequestMode {
            gtk::SizeRequestMode::HeightForWidth
        }

        fn measure(&self, orientation: gtk::Orientation, for_size: i32) -> (i32, i32, i32, i32) {
            let Some(child) = self.obj().first_child() else {
                return (0, 0, -1, -1);
            };
            if !child.should_layout() {
                return (0, 0, -1, -1);
            }
            if !self.clamped.get() {
                return child.measure(orientation, for_size);
            }
            let pad = self.inset.get().saturating_mul(2);
            let max_w = self.max_width.get().max(1);
            match orientation {
                gtk::Orientation::Horizontal => {
                    let (c_min, c_nat, _, _) = child.measure(gtk::Orientation::Horizontal, -1);
                    let min_w = c_min.saturating_add(pad);
                    let nat_w = c_nat.min(max_w).saturating_add(pad).max(min_w);
                    (min_w, nat_w, -1, -1)
                }
                gtk::Orientation::Vertical => {
                    let inner_w = if for_size < 0 {
                        -1
                    } else {
                        (for_size - pad).clamp(0, max_w)
                    };
                    child.measure(gtk::Orientation::Vertical, inner_w)
                }
                _ => (0, 0, -1, -1),
            }
        }

        fn size_allocate(&self, width: i32, height: i32, baseline: i32) {
            let Some(child) = self.obj().first_child() else {
                return;
            };
            if !child.should_layout() {
                return;
            }
            if !self.clamped.get() {
                let _ = child.measure(gtk::Orientation::Vertical, width.max(0));
                child.size_allocate(&gtk::Allocation::new(0, 0, width, height), baseline);
                return;
            }
            let pad = self.inset.get().saturating_mul(2);
            let max_w = self.max_width.get().max(1);
            let (c_min, _, _, _) = child.measure(gtk::Orientation::Horizontal, -1);
            let inner_w = (width - pad).clamp(0, max_w.max(c_min));
            let x = (width - inner_w) / 2;
            let _ = child.measure(gtk::Orientation::Vertical, inner_w);
            child.size_allocate(&gtk::Allocation::new(x, 0, inner_w, height), baseline);
        }
    }
}

glib::wrapper! {
    /// Centers a conversation child inside the shared `760 px` reading column on wide panes
    /// and expands to full width minus side insets in narrow splits.
    pub struct ReadingColumn(ObjectSubclass<reading_column_imp::ReadingColumn>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl ReadingColumn {
    pub fn new(max_width: i32, inset: i32) -> ReadingColumn {
        let obj: ReadingColumn = glib::Object::new();
        let imp = obj.imp();
        imp.max_width.set(max_width.max(1));
        imp.inset.set(inset.max(0));
        obj
    }

    pub fn set_child(&self, child: &impl IsA<gtk::Widget>) {
        while let Some(prev) = self.first_child() {
            prev.unparent();
        }
        child.set_parent(self);
    }

    pub fn set_clamped(&self, clamped: bool) {
        let imp = self.imp();
        if imp.clamped.get() != clamped {
            imp.clamped.set(clamped);
            self.queue_resize();
        }
    }
}

struct RenderedItem {
    snapshot: ItemSnapshot,
    widget: gtk::Widget,
}

struct RenderedTurn {
    speaker: Speaker,
    top_gap: i32,
    user_entry_id: Option<u32>,
    occurred_at_unix_ms: u64,
    turn_number: u32,
    usage: Option<Usage>,
    footer: Option<ReplyFooter>,
    footer_review_key: String,
    footer_pane_target: Option<(u16, u64)>,
    footer_actions_enabled: bool,
    wrapper: gtk::Widget,
    container: gtk::Box,
    hover_pill: Option<gtk::Label>,
    hover_meta_text: Rc<RefCell<String>>,
    hover_active: Rc<Cell<bool>>,
    footer_widget: Option<gtk::Box>,
    focus_meta_strip: Option<gtk::Box>,
    header_widget: Option<gtk::Widget>,
    items: Vec<RenderedItem>,
}

struct FollowState {
    following: bool,
    last_geometry: Option<ScrollGeometry>,
    turn_active: bool,
    row_count: usize,
    programmatic_scroll: bool,
    scroll_anim_tick: Option<gtk::TickCallbackId>,
}

struct PendingScrollAnchor {
    generation: u64,
    widget: gtk::Widget,
    old_y: f64,
    old_scroll_y: f64,
}

struct PreScrollAnchor {
    old_scroll_y: f64,
    bounds: HashMap<usize, (f64, f64)>,
}

struct PeekStepsState {
    window_id: u16,
    steps: Vec<SubagentPeekStep>,
    by_entry_id: HashMap<u32, SubagentPeekStep>,
}

/// Scrollable transcript surface with turn boxes, activity rails, sticky prompt bar, and Follow output pill.
pub struct TranscriptView {
    root: gtk::Overlay,
    scroller: gtk::ScrolledWindow,
    list_column: ReadingColumn,
    list_box: gtk::Box,
    earlier_btn: gtk::Button,
    sticky_wrap: gtk::Box,
    sticky_bar: gtk::Button,
    sticky_preview: gtk::Label,
    follow_pill: gtk::Button,
    sink: IntentSink,
    self_weak: OnceCell<Weak<TranscriptView>>,
    roles: RefCell<RoleColors>,
    last_roles: RefCell<Option<RoleColors>>,
    theme_generation: Cell<u64>,
    last_theme_generation: Cell<u64>,
    last_transcript: RefCell<Option<HeldTranscript>>,
    last_epoch: Cell<u32>,
    pending_copy_btn: markdown::PendingCopyButton,
    last_turn_active: Cell<bool>,
    last_show_working_tail: Cell<bool>,
    last_actions_enabled: Cell<bool>,
    apply_enabled: Cell<bool>,
    last_apply_enabled: Cell<bool>,
    is_compact: Cell<bool>,
    kickoff_prompt: RefCell<Vec<u8>>,
    rendered_turns: RefCell<Vec<RenderedTurn>>,
    rail_states: Rc<RefCell<HashMap<u32, RailState>>>,
    rail_scroll_states: Rc<RefCell<HashMap<u32, RailScrollState>>>,
    active_user: RefCell<Option<(u32, String)>>,
    approval_hook: RefCell<Option<ApprovalCardHook>>,
    approval_details_hook: RefCell<Option<ApprovalCardDetailsHook>>,
    scratch_move_focus_return: RefCell<Option<Rc<dyn Fn()>>>,
    peek_steps: RefCell<Option<PeekStepsState>>,
    peek_steps_dirty: Cell<bool>,
    send_error_recovery: RefCell<Option<GuiAgentChatSendErrorRecovery>>,
    error_recovery_dirty: Cell<bool>,
    stop_key_hint: RefCell<String>,
    stop_key_hint_dirty: Cell<bool>,
    reply_review_key: RefCell<String>,
    reply_review_key_dirty: Cell<bool>,
    pane_target: Cell<Option<(u16, u64)>>,
    pane_target_dirty: Cell<bool>,
    follow: Rc<RefCell<FollowState>>,
    pending_scroll_anchor: RefCell<Option<PendingScrollAnchor>>,
    pending_anchor_gen: Cell<u64>,
    pending_catch_up: Rc<Cell<bool>>,
    pill_hide_timer: Rc<RefCell<Option<glib::SourceId>>>,
    reference_now_unix_ms: Rc<Cell<Option<u64>>>,
    last_rail_toggle_gen: Cell<Option<u32>>,
    last_scroll_gen: Cell<Option<u32>>,
    anchor_debounce_timer: Rc<RefCell<Option<glib::SourceId>>>,
    anchor_generation: Rc<Cell<u64>>,
    last_reported_anchor: Cell<Option<(u32, u32, i32)>>,
    focus_state: Cell<TranscriptFocusState>,
    last_scrolled_focus: Cell<TranscriptFocusState>,
    input_focused: Cell<bool>,
    pre_focus_scroll_y: Cell<Option<f64>>,
    asset_cache: RefCell<Option<(AssetCache, u64)>>,
    preview_popover: Rc<image_preview::ImagePreviewPopover>,
}

impl TranscriptView {
    pub fn new(sink: IntentSink) -> Rc<TranscriptView> {
        let root = gtk::Overlay::builder().hexpand(true).vexpand(true).build();

        let list_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .valign(gtk::Align::End)
            .vexpand(true)
            .css_classes(["minga-agent-transcript-list"])
            .build();

        let earlier_btn = gtk::Button::builder()
            .label("Browse earlier messages")
            .halign(gtk::Align::Center)
            .focus_on_click(false)
            .can_focus(false)
            .visible(false)
            .margin_bottom(metrics::spacing::MD as i32)
            .css_classes(["minga-agent-earlier-btn"])
            .build();
        earlier_btn.set_cursor_from_name(Some("pointer"));
        {
            let sink_earlier = sink.clone();
            earlier_btn.connect_clicked(move |_| {
                sink_earlier.action(GuiAction::ExecuteCommand {
                    name: b"agent_retained_history".to_vec(),
                });
            });
        }
        list_box.append(&earlier_btn);

        let list_column = ReadingColumn::new(
            metrics::conversation::READING_MAX_WIDTH_PX as i32,
            metrics::spacing::XL as i32,
        );
        list_column.set_child(&list_box);

        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .hexpand(true)
            .vexpand(true)
            .child(&list_column)
            .build();
        if let Some(vp) = scroller.child().and_downcast::<gtk::Viewport>() {
            vp.set_scroll_to_focus(false);
        }
        root.set_child(Some(&scroller));

        // Sticky prompt anchor bar (pinned to top when active user prompt scrolls offscreen).
        let sticky_preview = gtk::Label::builder()
            .xalign(0.0)
            .hexpand(true)
            .single_line_mode(true)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .css_classes(["minga-text-body", "minga-agent-sticky-preview"])
            .build();

        let sticky_jump = gtk::Label::builder()
            .label("Jump to prompt \u{2191}")
            .single_line_mode(true)
            .valign(gtk::Align::Center)
            .css_classes(["minga-agent-sticky-jump"])
            .build();

        let sticky_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .hexpand(true)
            .build();
        sticky_row.append(&sticky_preview);
        sticky_row.append(&sticky_jump);

        let sticky_bar = gtk::Button::builder()
            .child(&sticky_row)
            .hexpand(true)
            .focus_on_click(false)
            .can_focus(false)
            .css_classes(["minga-agent-sticky-bar"])
            .build();
        sticky_bar.set_cursor_from_name(Some("pointer"));
        sticky_bar.update_property(&[gtk::accessible::Property::Label("Jump to prompt")]);

        let sticky_column = ReadingColumn::new(
            metrics::conversation::READING_MAX_WIDTH_PX as i32,
            metrics::spacing::XL as i32,
        );
        sticky_column.set_child(&sticky_bar);

        let sticky_border = gtk::Box::builder()
            .hexpand(true)
            .css_classes(["minga-agent-sticky-border"])
            .build();

        let sticky_wrap = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .halign(gtk::Align::Fill)
            .valign(gtk::Align::Start)
            .visible(false)
            .css_classes(["minga-agent-sticky-wrap"])
            .build();
        sticky_wrap.append(&sticky_column);
        sticky_wrap.append(&sticky_border);
        root.add_overlay(&sticky_wrap);

        let pill_content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .build();
        pill_content.append(&build_arrow_down_icon());
        let pill_lbl = gtk::Label::builder().label("Follow output").build();
        pill_content.append(&pill_lbl);

        let follow_pill = gtk::Button::builder()
            .child(&pill_content)
            .halign(gtk::Align::Center)
            .valign(gtk::Align::End)
            .margin_bottom(metrics::spacing::LG as i32)
            .focus_on_click(false)
            .can_focus(false)
            .can_target(false)
            .visible(false)
            .css_classes(["minga-agent-follow-pill"])
            .build();
        follow_pill.set_cursor_from_name(Some("pointer"));
        follow_pill.update_property(&[gtk::accessible::Property::Label("Follow output")]);
        root.add_overlay(&follow_pill);
        let preview_popover = image_preview::ImagePreviewPopover::new(&root);

        let view = Rc::new(TranscriptView {
            root,
            scroller,
            list_column,
            list_box,
            earlier_btn,
            sticky_wrap,
            sticky_bar,
            sticky_preview,
            follow_pill,
            sink,
            self_weak: OnceCell::new(),
            roles: RefCell::new(RoleColors::default()),
            last_roles: RefCell::new(None),
            theme_generation: Cell::new(0),
            last_theme_generation: Cell::new(0),
            last_transcript: RefCell::new(None),
            last_epoch: Cell::new(0),
            pending_copy_btn: Rc::new(RefCell::new(None)),
            last_turn_active: Cell::new(false),
            last_show_working_tail: Cell::new(false),
            last_actions_enabled: Cell::new(true),
            apply_enabled: Cell::new(true),
            last_apply_enabled: Cell::new(true),
            is_compact: Cell::new(false),
            kickoff_prompt: RefCell::new(Vec::new()),
            rendered_turns: RefCell::new(Vec::new()),
            rail_states: Rc::new(RefCell::new(HashMap::new())),
            rail_scroll_states: Rc::new(RefCell::new(HashMap::new())),
            active_user: RefCell::new(None),
            approval_hook: RefCell::new(None),
            approval_details_hook: RefCell::new(None),
            scratch_move_focus_return: RefCell::new(None),
            peek_steps: RefCell::new(None),
            peek_steps_dirty: Cell::new(false),
            send_error_recovery: RefCell::new(None),
            error_recovery_dirty: Cell::new(false),
            stop_key_hint: RefCell::new(String::new()),
            stop_key_hint_dirty: Cell::new(false),
            reply_review_key: RefCell::new(String::new()),
            reply_review_key_dirty: Cell::new(false),
            pane_target: Cell::new(None),
            pane_target_dirty: Cell::new(false),
            follow: Rc::new(RefCell::new(FollowState {
                following: true,
                last_geometry: None,
                turn_active: false,
                row_count: 0,
                programmatic_scroll: false,
                scroll_anim_tick: None,
            })),
            pending_scroll_anchor: RefCell::new(None),
            pending_anchor_gen: Cell::new(0),
            pending_catch_up: Rc::new(Cell::new(false)),
            pill_hide_timer: Rc::new(RefCell::new(None)),
            reference_now_unix_ms: Rc::new(Cell::new(None)),
            last_rail_toggle_gen: Cell::new(None),
            last_scroll_gen: Cell::new(None),
            anchor_debounce_timer: Rc::new(RefCell::new(None)),
            anchor_generation: Rc::new(Cell::new(0)),
            last_reported_anchor: Cell::new(None),
            focus_state: Cell::new(TranscriptFocusState::default()),
            last_scrolled_focus: Cell::new(TranscriptFocusState::default()),
            input_focused: Cell::new(false),
            pre_focus_scroll_y: Cell::new(None),
            asset_cache: RefCell::new(None),
            preview_popover,
        });

        let _ = view.self_weak.set(Rc::downgrade(&view));
        view.connect_follow_signals();
        view.connect_sticky_signals();
        view
    }

    pub fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    pub fn preview_popover(&self) -> &Rc<image_preview::ImagePreviewPopover> {
        &self.preview_popover
    }

    pub fn set_approval_hook(&self, hook: ApprovalCardHook) {
        *self.approval_hook.borrow_mut() = Some(hook);
    }

    pub fn set_approval_details_hook(&self, hook: ApprovalCardDetailsHook) {
        *self.approval_details_hook.borrow_mut() = Some(hook);
    }

    /// Installs a callback that returns keyboard focus to the chat composer when the scratch notice button activates from the keyboard.
    pub fn set_scratch_move_focus_return(&self, callback: Rc<dyn Fn()>) {
        *self.scratch_move_focus_return.borrow_mut() = Some(callback);
    }

    /// Connects the shared asset cache so sent user messages render inline image capsules and refresh when thumbnails finish decoding.
    pub fn set_asset_cache(self: &Rc<Self>, cache: AssetCache) {
        self.preview_popover.bind_cache(cache.clone());
        let weak = Rc::downgrade(self);
        let id = cache.connect_changed(move |_| {
            if let Some(view) = weak.upgrade()
                && let Some(transcript) = view.last_transcript.borrow().clone()
            {
                let pre_anchor = view.capture_pre_scroll_anchor();
                view.reconcile_turns(
                    &transcript,
                    view.last_turn_active.get(),
                    view.last_show_working_tail.get(),
                    view.last_actions_enabled.get(),
                    pre_anchor,
                );
            }
        });
        if let Some((old_cache, old_id)) = self.asset_cache.borrow_mut().replace((cache, id)) {
            old_cache.disconnect_changed(old_id);
        }
        if let Some(transcript) = self.last_transcript.borrow().clone() {
            let pre_anchor = self.capture_pre_scroll_anchor();
            self.reconcile_turns(
                &transcript,
                self.last_turn_active.get(),
                self.last_show_working_tail.get(),
                self.last_actions_enabled.get(),
                pre_anchor,
            );
        }
    }

    /// Injects a fixed clock for relative-time dividers (for deterministic tests and snapshots),
    /// disabling the 60-second live refresh timer while set.
    pub fn set_reference_now_unix_ms(&self, now_ms: Option<u64>) {
        self.reference_now_unix_ms.set(now_ms);
    }

    /// Updates whether the composer owns keyboard input, clearing any saved manual scroll restore point.
    pub fn set_input_focused(&self, focused: bool) {
        if focused {
            self.pre_focus_scroll_y.set(None);
        }
        self.input_focused.set(focused);
    }

    /// Updates role colors for inline code spans across transcript messages and the sticky bar.
    pub fn set_theme(&self, roles: &RoleColors) {
        if self.last_roles.borrow().as_ref() == Some(roles) {
            return;
        }
        *self.last_roles.borrow_mut() = Some(roles.clone());
        *self.roles.borrow_mut() = roles.clone();
        self.theme_generation
            .set(self.theme_generation.get().saturating_add(1));
        self.refresh_sticky_preview_text();
        if let Some(view) = self.self_weak.get().and_then(Weak::upgrade)
            && let Some(transcript) = view.last_transcript.borrow().clone()
        {
            let pre_anchor = view.capture_pre_scroll_anchor();
            view.reconcile_turns(
                &transcript,
                view.last_turn_active.get(),
                view.last_show_working_tail.get(),
                view.last_actions_enabled.get(),
                pre_anchor,
            );
            view.last_theme_generation.set(view.theme_generation.get());
        }
    }

    /// A child reader also shows this exact prompt in Brief. Other messages stay in activity.
    pub(super) fn set_kickoff_prompt(&self, prompt: &[u8]) {
        let mut current = self.kickoff_prompt.borrow_mut();
        if current.as_slice() != prompt {
            current.clear();
            current.extend_from_slice(prompt);
        }
    }

    /// Configures this transcript for embedding inside a compact pane such as Subagent Peek.
    pub fn set_compact(&self, compact: bool) {
        self.is_compact.set(compact);
        if compact {
            self.sticky_wrap.set_visible(false);
            self.list_column.set_clamped(false);
            self.list_box.set_valign(gtk::Align::Start);
            self.list_box
                .remove_css_class("minga-agent-transcript-list");
            self.list_box
                .add_css_class("minga-agent-transcript-embedded");
        } else {
            self.list_column.set_clamped(true);
            self.list_box.set_valign(gtk::Align::End);
            self.list_box
                .remove_css_class("minga-agent-transcript-embedded");
            self.list_box.add_css_class("minga-agent-transcript-list");
            self.update_sticky_bar();
        }
    }

    /// Updates subagent activity offers from the active `GuiSubagentPeek`.
    pub fn set_peek_steps(&self, peek: Option<&GuiSubagentPeek>) {
        let next = peek
            .filter(|p| !p.steps.is_empty())
            .map(|p| (p.parent_window_id, p.steps.as_slice()));
        let unchanged = match (&*self.peek_steps.borrow(), next) {
            (None, None) => true,
            (Some(prev), Some((next_win, next_steps))) => {
                prev.window_id == next_win && prev.steps.as_slice() == next_steps
            }
            _ => false,
        };
        if unchanged {
            return;
        }
        *self.peek_steps.borrow_mut() = next.map(|(win, steps)| {
            let mut by_entry_id = HashMap::with_capacity(steps.len());
            for step in steps {
                by_entry_id.insert(step.entry_id, step.clone());
            }
            PeekStepsState {
                window_id: win,
                steps: steps.to_vec(),
                by_entry_id,
            }
        });
        self.peek_steps_dirty.set(true);
    }

    /// Updates the active send-error recovery offer (section 0x1D, v157, #6515).
    /// Leaves the transcript clean when unchanged so focused recovery buttons never lose focus during live updates.
    /// Updates whether code-card Apply actions are allowed (false for read-only previews).
    pub fn set_apply_enabled(&self, enabled: bool) {
        self.apply_enabled.set(enabled);
    }

    pub fn set_send_error_recovery(&self, recovery: Option<&GuiAgentChatSendErrorRecovery>) {
        let next = recovery.cloned();
        if *self.send_error_recovery.borrow() == next {
            return;
        }
        *self.send_error_recovery.borrow_mut() = next;
        self.error_recovery_dirty.set(true);
    }

    /// Updates the active conversation's advertised Stop key hint (`chat.stop_key_hint`).
    /// Running tool stop hints render only while the active scope advertises a stop shortcut.
    pub fn set_stop_key_hint(&self, hint: &str) {
        if *self.stop_key_hint.borrow() == hint {
            return;
        }
        *self.stop_key_hint.borrow_mut() = hint.to_string();
        self.stop_key_hint_dirty.set(true);
    }

    /// Updates the active conversation's advertised Review shortcut (`chat.reply_review_key`).
    pub fn set_reply_review_key(&self, key: &str) {
        if *self.reply_review_key.borrow() == key {
            return;
        }
        *self.reply_review_key.borrow_mut() = key.to_string();
        self.reply_review_key_dirty.set(true);
    }

    /// Updates the committed conversation pane target captured by reply Review footer buttons.
    pub fn set_pane_target(&self, target: Option<&GuiAgentChatPaneTarget>) {
        let valid = target
            .filter(|t| t.window_id > 0 && t.generation > 0)
            .map(|t| (t.window_id, t.generation));
        if self.pane_target.get() == valid {
            return;
        }
        self.pane_target.set(valid);
        self.pane_target_dirty.set(true);
    }

    pub fn is_following(&self) -> bool {
        self.follow.borrow().following
    }

    pub fn follow_pill_visible(&self) -> bool {
        self.follow_pill.is_visible() && !self.follow.borrow().following
    }

    pub fn sticky_bar_visible(&self) -> bool {
        self.sticky_wrap.is_visible()
    }

    /// Returns the selected text inside the currently focused visible label belonging to this transcript.
    pub fn selected_text(&self, focused: Option<&gtk::Widget>) -> Option<String> {
        let w = focused?;
        let lbl = w.downcast_ref::<gtk::Label>()?;
        if !lbl.is_visible() || !lbl.is_ancestor(&self.list_box) {
            return None;
        }
        label_selected_text(lbl)
    }

    /// Shows `"Copied"` feedback on the code-card Copy button waiting for a clipboard write effect.
    pub fn confirm_pending_copy(&self) -> bool {
        markdown::confirm_pending_copy(&self.pending_copy_btn)
    }

    pub fn scroll_adjustment(&self) -> gtk::Adjustment {
        self.scroller.vadjustment()
    }

    fn connect_sticky_signals(self: &Rc<Self>) {
        let weak = Rc::downgrade(self);
        self.sticky_bar.connect_clicked(move |_| {
            if let Some(view) = weak.upgrade() {
                view.jump_to_active_prompt();
            }
        });
    }

    fn jump_to_active_prompt(&self) {
        let Some(active_id) = self.active_user.borrow().as_ref().map(|(id, _)| *id) else {
            return;
        };
        let target_widget = self
            .rendered_turns
            .borrow()
            .iter()
            .find(|t| t.user_entry_id == Some(active_id))
            .map(|t| t.wrapper.clone());
        let Some(wrapper) = target_widget else {
            return;
        };
        let origin = graphene::Point::new(0.0, 0.0);
        if let Some(pt) = wrapper.compute_point(&self.list_box, &origin) {
            let vadj = self.scroller.vadjustment();
            let max_val = (vadj.upper() - vadj.page_size()).max(0.0);
            vadj.set_value(f64::from(pt.y()).clamp(0.0, max_val));
        }
    }

    fn refresh_sticky_preview_text(&self) {
        let borrowed = self.active_user.borrow();
        let Some((_, ref text)) = *borrowed else {
            return;
        };
        let preview = sticky_prompt_preview(text);
        self.sticky_preview.set_text(preview);
        inline_code::apply_inline_code(&self.sticky_preview, preview, &self.roles.borrow());
    }

    fn update_sticky_bar(&self) {
        if self.is_compact.get() {
            self.sticky_wrap.set_visible(false);
            return;
        }
        let active_id = match &*self.active_user.borrow() {
            Some((id, _)) => *id,
            None => {
                self.sticky_wrap.set_visible(false);
                return;
            }
        };
        let vadj = self.scroller.vadjustment();
        if vadj.upper() <= vadj.page_size() + 1.0 {
            self.sticky_wrap.set_visible(false);
            return;
        }
        let wrapper = self
            .rendered_turns
            .borrow()
            .iter()
            .find(|t| t.user_entry_id == Some(active_id))
            .map(|t| t.wrapper.clone());
        let Some(wrapper) = wrapper else {
            self.sticky_wrap.set_visible(false);
            return;
        };
        let height = wrapper.height();
        if height <= 0 {
            self.sticky_wrap.set_visible(false);
            return;
        }
        let origin = graphene::Point::new(0.0, 0.0);
        let past_top = wrapper
            .compute_point(&self.list_box, &origin)
            .is_some_and(|pt| f64::from(pt.y()) + f64::from(height) < vadj.value());
        self.sticky_wrap.set_visible(past_top);
    }

    fn connect_follow_signals(self: &Rc<Self>) {
        let weak = Rc::downgrade(self);
        self.follow_pill.connect_clicked(move |_| {
            if let Some(view) = weak.upgrade() {
                view.resume_follow();
            }
        });

        let vadj = self.scroller.vadjustment();
        let weak = Rc::downgrade(self);
        vadj.connect_value_changed(move |_| {
            if let Some(view) = weak.upgrade() {
                if !view.follow.borrow().programmatic_scroll {
                    view.preview_popover.dismiss();
                    if view.last_scrolled_focus.get().entry_id > 0 {
                        view.pre_focus_scroll_y.set(None);
                    }
                }
                view.on_scroll_geometry_changed();
            }
        });
        let weak = Rc::downgrade(self);
        vadj.connect_changed(move |_| {
            if let Some(view) = weak.upgrade() {
                view.on_scroll_geometry_changed();
            }
        });
    }

    /// Simulates a user scroll/geometry change in tests or responds to live `vadjustment` updates.
    fn on_scroll_geometry_changed(self: &Rc<Self>) {
        if !self.follow.borrow().programmatic_scroll && self.try_apply_pending_scroll_anchor(true) {
            return;
        }
        self.update_sticky_bar();
        let vadj = self.scroller.vadjustment();
        let visible_height = vadj.page_size().round();
        if visible_height <= 0.0 {
            return;
        }
        let new_geo = ScrollGeometry {
            offset_y: vadj.value().round(),
            visible_height,
            content_height: vadj.upper().round(),
            row_count: self.follow.borrow().row_count,
        };

        let (decision, was_following) = {
            let mut state = self.follow.borrow_mut();
            if state.programmatic_scroll {
                state.last_geometry = Some(new_geo);
                return;
            }
            let old = state.last_geometry.unwrap_or(new_geo);
            state.last_geometry = Some(new_geo);
            let was = state.following;
            let dec = decide_follow(state.following, state.turn_active, old, new_geo);
            (dec, was)
        };

        match decision {
            FollowDecision::Following { catch_up } => {
                if !was_following {
                    self.set_following(true);
                }
                if catch_up {
                    self.schedule_scroll_to_bottom();
                }
            }
            FollowDecision::Holding => {
                if was_following {
                    self.set_following(false);
                } else {
                    self.schedule_debounced_anchor_report();
                }
            }
        }
    }

    /// Public helper so tests can drive follow state transitions deterministically.
    pub fn apply_geometry_for_test(self: &Rc<Self>, geo: ScrollGeometry) -> FollowDecision {
        let (decision, was_following) = {
            let mut state = self.follow.borrow_mut();
            let old = state.last_geometry.unwrap_or(geo);
            state.last_geometry = Some(geo);
            let was = state.following;
            let dec = decide_follow(state.following, state.turn_active, old, geo);
            (dec, was)
        };
        match decision {
            FollowDecision::Following { .. } => {
                if !was_following {
                    self.set_following(true);
                }
            }
            FollowDecision::Holding => {
                if was_following {
                    self.set_following(false);
                } else {
                    self.schedule_debounced_anchor_report();
                }
            }
        }
        decision
    }

    pub fn resume_follow(self: &Rc<Self>) {
        self.pre_focus_scroll_y.set(None);
        self.follow.borrow_mut().last_geometry = None;
        self.set_following(true);
        self.schedule_scroll_to_bottom();
    }

    fn set_following(&self, following: bool) {
        let changed = {
            let mut state = self.follow.borrow_mut();
            if state.following == following {
                return;
            }
            state.following = following;
            if !following && let Some(tick) = state.scroll_anim_tick.take() {
                tick.remove();
            }
            true
        };
        if !changed {
            return;
        }
        self.update_follow_pill(!following);
        if following {
            *self.pending_scroll_anchor.borrow_mut() = None;
            self.cancel_pending_anchor_report();
            self.last_reported_anchor.set(None);
            self.sink.action(GuiAction::ChatReturnedToBottom);
        } else {
            self.sink.action(GuiAction::ChatScrolledAwayFromBottom);
            self.report_visible_anchor_now();
        }
    }

    fn cancel_pending_anchor_report(&self) {
        self.anchor_generation
            .set(self.anchor_generation.get().wrapping_add(1));
        if let Some(timer) = self.anchor_debounce_timer.borrow_mut().take() {
            timer.remove();
        }
    }

    fn schedule_debounced_anchor_report(self: &Rc<Self>) {
        if self.is_following() {
            return;
        }
        self.cancel_pending_anchor_report();
        let expected_gen = self.anchor_generation.get();
        let weak = Rc::downgrade(self);
        let timer_slot = Rc::clone(&self.anchor_debounce_timer);
        let id = glib::timeout_add_local_once(
            std::time::Duration::from_millis(ANCHOR_DEBOUNCE_MS),
            move || {
                *timer_slot.borrow_mut() = None;
                let Some(view) = weak.upgrade() else {
                    return;
                };
                if view.anchor_generation.get() != expected_gen || view.is_following() {
                    return;
                }
                view.report_visible_anchor_now();
            },
        );
        *self.anchor_debounce_timer.borrow_mut() = Some(id);
    }

    fn report_visible_anchor_now(&self) {
        if self.is_following() {
            return;
        }
        let Some(epoch) = self
            .last_transcript
            .borrow()
            .as_ref()
            .map(HeldTranscript::epoch)
        else {
            return;
        };
        let vadj = self.scroller.vadjustment();
        let viewport_height = vadj.page_size();
        if viewport_height <= 0.0 {
            return;
        }
        let bounds = self.collect_navigable_item_bounds();
        let Some((entry_id, block_index)) =
            select_center_navigable_item(&bounds, vadj.value(), viewport_height)
        else {
            return;
        };
        let report = (epoch, entry_id, block_index);
        if self.last_reported_anchor.get() == Some(report) {
            return;
        }
        self.last_reported_anchor.set(Some(report));
        self.sink.action(GuiAction::ChatVisibleAnchor {
            epoch,
            entry_id,
            block_index,
        });
    }

    fn collect_navigable_item_bounds(&self) -> Vec<NavigableItemBounds> {
        let origin = graphene::Point::new(0.0, 0.0);
        let rendered = self.rendered_turns.borrow();
        let mut bounds = Vec::new();
        for turn in rendered.iter() {
            if turn.speaker == Speaker::You
                && let Some(entry_id) = turn.user_entry_id
                && entry_id > 0
                && let Some(pt) = turn.wrapper.compute_point(&self.list_box, &origin)
            {
                let top_y = f64::from(pt.y());
                let h = f64::from(turn.wrapper.height()).max(0.0);
                bounds.push(NavigableItemBounds {
                    entry_id,
                    block_index: -1,
                    top_y,
                    bottom_y: top_y + h,
                });
            } else if turn.speaker == Speaker::Minga {
                for item in &turn.items {
                    match &item.snapshot.item {
                        DisplayItem::ActivityRail { id, .. } if *id > 0 => {
                            if let Some(pt) = item.widget.compute_point(&self.list_box, &origin) {
                                let top_y = f64::from(pt.y());
                                let h = f64::from(item.widget.height()).max(0.0);
                                bounds.push(NavigableItemBounds {
                                    entry_id: *id,
                                    block_index: -1,
                                    top_y,
                                    bottom_y: top_y + h,
                                });
                            }
                        }
                        DisplayItem::Single { msg, .. } if msg.id > 0 => match &msg.body {
                            MessageBody::Assistant { .. }
                            | MessageBody::AssistantMarkdown { .. }
                            | MessageBody::StyledAssistant { .. } => {
                                if let Some(pt) = item.widget.compute_point(&self.list_box, &origin)
                                {
                                    let top_y = f64::from(pt.y());
                                    let h = f64::from(item.widget.height()).max(0.0);
                                    bounds.push(NavigableItemBounds {
                                        entry_id: msg.id,
                                        block_index: -1,
                                        top_y,
                                        bottom_y: top_y + h,
                                    });
                                }
                                let mut code_cards = Vec::new();
                                collect_descendants_with_class(
                                    &item.widget,
                                    "minga-agent-code-card",
                                    &mut code_cards,
                                );
                                for (idx, card) in code_cards.into_iter().enumerate() {
                                    if let Ok(block_index) = i32::try_from(idx)
                                        && let Some(pt) =
                                            card.compute_point(&self.list_box, &origin)
                                    {
                                        let top_y = f64::from(pt.y());
                                        let h = f64::from(card.height()).max(0.0);
                                        bounds.push(NavigableItemBounds {
                                            entry_id: msg.id,
                                            block_index,
                                            top_y,
                                            bottom_y: top_y + h,
                                        });
                                    }
                                }
                            }
                            _ => {}
                        },
                        _ => {}
                    }
                }
            }
        }
        bounds
    }

    fn scroll_to_offset_now(&self, target: f64) {
        let vadj = self.scroller.vadjustment();
        let max_val = (vadj.upper() - vadj.page_size()).max(0.0);
        let clamped = target.clamp(0.0, max_val);
        let mut state = self.follow.borrow_mut();
        if let Some(tick) = state.scroll_anim_tick.take() {
            tick.remove();
        }
        state.programmatic_scroll = true;
        drop(state);
        vadj.set_value(clamped);
        self.follow.borrow_mut().programmatic_scroll = false;
    }

    fn capture_pre_scroll_anchor(&self) -> Option<PreScrollAnchor> {
        if self.is_following() {
            return None;
        }
        let old_scroll_y = self.scroller.vadjustment().value();
        let bounds: HashMap<usize, (f64, f64)> = self
            .rendered_turns
            .borrow()
            .iter()
            .flat_map(|t| t.items.iter())
            .filter_map(|item| {
                item.widget.compute_bounds(&self.list_box).map(|b| {
                    (
                        item.widget.as_ptr() as usize,
                        (f64::from(b.y()), f64::from(b.height())),
                    )
                })
            })
            .collect();
        Some(PreScrollAnchor {
            old_scroll_y,
            bounds,
        })
    }

    fn try_apply_pending_scroll_anchor(self: &Rc<Self>, from_scroll_signal: bool) -> bool {
        let Some((expected_gen, widget, old_y, old_scroll_y)) = self
            .pending_scroll_anchor
            .borrow()
            .as_ref()
            .map(|a| (a.generation, a.widget.clone(), a.old_y, a.old_scroll_y))
        else {
            return false;
        };

        if self.is_following() || self.pending_anchor_gen.get() != expected_gen {
            *self.pending_scroll_anchor.borrow_mut() = None;
            return false;
        }

        let Some(new_y) = widget
            .compute_bounds(&self.list_box)
            .map(|b| f64::from(b.y()))
        else {
            *self.pending_scroll_anchor.borrow_mut() = None;
            return false;
        };

        let delta = new_y - old_y;
        let vadj = self.scroller.vadjustment();
        if delta.abs() > 0.5 {
            *self.pending_scroll_anchor.borrow_mut() = None;
            let target = (old_scroll_y + delta).max(0.0);
            self.scroll_to_offset_now(target);
            let visible_height = vadj.page_size().round();
            if visible_height > 0.0 {
                let mut state = self.follow.borrow_mut();
                state.last_geometry = Some(ScrollGeometry {
                    offset_y: vadj.value().round(),
                    visible_height,
                    content_height: vadj.upper().round(),
                    row_count: state.row_count,
                });
            }
            self.update_sticky_bar();
            self.schedule_debounced_anchor_report();
            return true;
        }

        if !from_scroll_signal || (vadj.value() - old_scroll_y).abs() > 0.5 {
            *self.pending_scroll_anchor.borrow_mut() = None;
        }
        false
    }

    fn scroll_by_half_page(self: &Rc<Self>, direction: f64) {
        let vadj = self.scroller.vadjustment();
        let page = vadj.page_size();
        if page <= 0.0 {
            return;
        }
        let max_val = (vadj.upper() - page).max(0.0);
        let current = vadj.value();
        let target = (current + page * 0.5 * direction).clamp(0.0, max_val);
        if (target - current).abs() < 0.5 {
            return;
        }
        if half_page_reaches_bottom(direction, target, max_val) {
            self.set_following(true);
            self.scroll_to_offset_now(target);
        } else {
            self.set_following(false);
            self.scroll_to_offset_now(target);
            self.schedule_debounced_anchor_report();
        }
    }

    fn update_follow_pill(&self, show: bool) {
        if let Some(timer) = self.pill_hide_timer.borrow_mut().take() {
            timer.remove();
        }
        let reduce = style::motion::reduce_motion();
        if reduce {
            self.follow_pill.add_css_class("minga-agent-follow-instant");
        } else {
            self.follow_pill
                .remove_css_class("minga-agent-follow-instant");
        }
        self.follow_pill.set_can_target(show);
        if show {
            self.follow_pill.set_visible(true);
            if reduce {
                self.follow_pill.add_css_class("minga-agent-follow-visible");
            } else {
                let pill = self.follow_pill.clone();
                let follow = Rc::clone(&self.follow);
                glib::idle_add_local_once(move || {
                    if !follow.borrow().following {
                        pill.add_css_class("minga-agent-follow-visible");
                    }
                });
            }
        } else {
            self.follow_pill
                .remove_css_class("minga-agent-follow-visible");
            if !self.follow_pill.is_visible() {
                return;
            }
            if reduce {
                self.follow_pill.set_visible(false);
            } else {
                let pill = self.follow_pill.clone();
                let follow = Rc::clone(&self.follow);
                let timer_slot = Rc::clone(&self.pill_hide_timer);
                let id = glib::timeout_add_local_once(
                    std::time::Duration::from_millis(u64::from(PILL_FADE_MS)),
                    move || {
                        *timer_slot.borrow_mut() = None;
                        if follow.borrow().following {
                            pill.set_visible(false);
                        }
                    },
                );
                *self.pill_hide_timer.borrow_mut() = Some(id);
            }
        }
    }

    fn schedule_scroll_to_bottom(self: &Rc<Self>) {
        if self.pending_catch_up.replace(true) {
            return;
        }
        let weak = Rc::downgrade(self);
        glib::idle_add_local_once(move || {
            if let Some(view) = weak.upgrade() {
                view.pending_catch_up.set(false);
                if view.is_following() {
                    view.scroll_to_bottom_now();
                }
            }
        });
    }

    fn scroll_to_bottom_now(self: &Rc<Self>) {
        let vadj = self.scroller.vadjustment();
        let target = (vadj.upper() - vadj.page_size()).max(0.0);
        let current = vadj.value();
        if (target - current).abs() < 0.5 {
            return;
        }

        if let Some(tick) = self.follow.borrow_mut().scroll_anim_tick.take() {
            tick.remove();
        }

        if style::motion::reduce_motion() || !self.scroller.is_mapped() {
            let mut state = self.follow.borrow_mut();
            state.programmatic_scroll = true;
            drop(state);
            vadj.set_value(target);
            self.follow.borrow_mut().programmatic_scroll = false;
            return;
        }

        let start_val = current;
        let start_us: Rc<Cell<Option<i64>>> = Rc::new(Cell::new(None));
        let follow = Rc::clone(&self.follow);
        let tick = self.scroller.add_tick_callback(move |scroller, clock| {
            let vadj = scroller.vadjustment();
            let now_target = (vadj.upper() - vadj.page_size()).max(0.0);
            let now_us = clock.frame_time();
            let t0 = match start_us.get() {
                Some(t) => t,
                None => {
                    start_us.set(Some(now_us));
                    now_us
                }
            };
            let elapsed = now_us - t0;
            let progress = if style::motion::reduce_motion() || elapsed >= SCROLL_DURATION_US {
                1.0
            } else {
                (elapsed as f64 / SCROLL_DURATION_US as f64).clamp(0.0, 1.0)
            };
            // Cubic ease-out matching SwiftUI `.easeOut(duration: 0.15)`.
            let eased = 1.0 - (1.0 - progress).powi(3);
            let next_val = start_val + (now_target - start_val) * eased;

            {
                let mut state = follow.borrow_mut();
                if !state.following {
                    state.scroll_anim_tick = None;
                    return glib::ControlFlow::Break;
                }
                state.programmatic_scroll = true;
            }
            vadj.set_value(next_val);
            {
                let mut state = follow.borrow_mut();
                state.programmatic_scroll = false;
                if progress >= 1.0 {
                    state.scroll_anim_tick = None;
                    return glib::ControlFlow::Break;
                }
            }
            glib::ControlFlow::Continue
        });
        self.follow.borrow_mut().scroll_anim_tick = Some(tick);
    }

    /// Updates the transcript widgets incrementally from `transcript`.
    pub fn update(
        self: &Rc<Self>,
        transcript: &HeldTranscript,
        turn_active: bool,
        show_working_tail: bool,
        actions_enabled: bool,
    ) {
        let epoch_changed = self
            .last_transcript
            .borrow()
            .as_ref()
            .is_some_and(|prev| prev.epoch() != transcript.epoch());

        if epoch_changed {
            self.rail_states.borrow_mut().clear();
            self.rail_scroll_states.borrow_mut().clear();
            self.last_rail_toggle_gen.set(None);
            self.last_scroll_gen.set(None);
            self.cancel_pending_anchor_report();
            self.last_reported_anchor.set(None);
            self.last_scrolled_focus
                .set(TranscriptFocusState::default());
            self.pre_focus_scroll_y.set(None);
            {
                let mut state = self.follow.borrow_mut();
                state.following = true;
                state.last_geometry = None;
                if let Some(tick) = state.scroll_anim_tick.take() {
                    tick.remove();
                }
            }
            self.update_follow_pill(false);
        }

        let current_apply_enabled = self.apply_enabled.get();
        let current_theme_gen = self.theme_generation.get();
        let same = !epoch_changed
            && !self.peek_steps_dirty.get()
            && !self.error_recovery_dirty.get()
            && !self.stop_key_hint_dirty.get()
            && !self.reply_review_key_dirty.get()
            && !self.pane_target_dirty.get()
            && self.last_theme_generation.get() == current_theme_gen
            && self.last_turn_active.get() == turn_active
            && self.last_show_working_tail.get() == show_working_tail
            && self.last_actions_enabled.get() == actions_enabled
            && self.last_apply_enabled.get() == current_apply_enabled
            && self
                .last_transcript
                .borrow()
                .as_ref()
                .is_some_and(|prev| prev == transcript);
        if same {
            return;
        }
        self.peek_steps_dirty.set(false);
        self.error_recovery_dirty.set(false);
        self.stop_key_hint_dirty.set(false);
        self.reply_review_key_dirty.set(false);
        self.pane_target_dirty.set(false);
        self.last_theme_generation.set(current_theme_gen);

        let prev_count = self
            .last_transcript
            .borrow()
            .as_ref()
            .map_or(0, |t| t.messages().len());
        let new_count = transcript.messages().len();
        *self.last_transcript.borrow_mut() = Some(transcript.clone());
        self.last_epoch.set(transcript.epoch());
        self.last_turn_active.set(turn_active);
        self.last_show_working_tail.set(show_working_tail);
        self.last_actions_enabled.set(actions_enabled);
        self.last_apply_enabled.set(current_apply_enabled);

        {
            let mut state = self.follow.borrow_mut();
            state.turn_active = turn_active;
            state.row_count = new_count;
        }

        let pre_anchor = self.capture_pre_scroll_anchor();

        self.earlier_btn
            .set_visible(transcript.truncated() && actions_enabled);

        self.reconcile_turns(
            transcript,
            turn_active,
            show_working_tail,
            actions_enabled,
            pre_anchor,
        );

        if self.is_following() && (new_count > prev_count || turn_active || epoch_changed) {
            self.schedule_scroll_to_bottom();
        }
    }

    fn reconcile_turns(
        self: &Rc<Self>,
        transcript: &HeldTranscript,
        _turn_active: bool,
        show_working_tail: bool,
        actions_enabled: bool,
        pre_anchor: Option<PreScrollAnchor>,
    ) {
        let peek_steps = self.peek_steps.borrow();
        let active_error_recovery = self.send_error_recovery.borrow();
        let peek_ids: HashSet<u32> = peek_steps
            .as_ref()
            .map(|state| state.by_entry_id.keys().copied().collect())
            .unwrap_or_default();
        let details_slice: Vec<Option<Details>> = transcript.details().iter().cloned().collect();
        let active_stop_hint = self.stop_key_hint.borrow().clone();
        let active_review_key = self.reply_review_key.borrow().clone();
        let active_pane_target = self.pane_target.get();
        let reference_now = self.reference_now_unix_ms.get();
        let mut details_by_id: HashMap<u32, Details> = HashMap::new();
        let mut step_meta_by_id: HashMap<u32, ToolStepMeta> = HashMap::new();
        for (msg, detail_opt) in transcript.messages().iter().zip(details_slice.iter()) {
            let detail = detail_opt.as_ref();
            if let Some(d) = detail {
                details_by_id.insert(msg.id, Arc::clone(d));
            }
            let diff_counts = extract_diff_counts(detail.map(Arc::as_ref));
            let started_at_unix_ms = detail.map_or(0, |d| d.started_at_unix_ms);
            let is_running = extract_tool_parts(&msg.body)
                .is_some_and(|parts| resolved_state(parts.header) == SpineState::Working);
            let stop_key = if active_stop_hint.is_empty() {
                String::new()
            } else if let Some(d) = detail {
                let key = checked_text(&d.stop_key);
                if !key.is_empty() {
                    key.into_owned()
                } else if is_running {
                    active_stop_hint.clone()
                } else {
                    String::new()
                }
            } else if is_running {
                active_stop_hint.clone()
            } else {
                String::new()
            };
            if diff_counts.is_some() || started_at_unix_ms > 0 || !stop_key.is_empty() {
                step_meta_by_id.insert(
                    msg.id,
                    ToolStepMeta {
                        diff_counts,
                        started_at_unix_ms,
                        stop_key,
                        reference_now_unix_ms: reference_now,
                    },
                );
            }
        }
        let kickoff = self.kickoff_prompt.borrow();
        let seg = segment_transcript_layout(
            transcript.messages(),
            &details_slice,
            &peek_ids,
            show_working_tail,
            (!transcript.truncated() && !kickoff.is_empty()).then_some(kickoff.as_slice()),
        );
        let turns = seg.turns;
        let next_active_user = seg.active_user_id.zip(seg.active_user_text);
        if *self.active_user.borrow() != next_active_user {
            *self.active_user.borrow_mut() = next_active_user;
            self.refresh_sticky_preview_text();
        }

        let theme_generation = self.theme_generation.get();
        let epoch = transcript.epoch();
        let cache_for_sig = self.asset_cache.borrow().as_ref().map(|(c, _)| c.clone());
        let mut rail_states = self.rail_states.borrow_mut();
        let mut rail_scroll_states = self.rail_scroll_states.borrow_mut();
        let mut rendered = self.rendered_turns.borrow_mut();

        let prior_rail_entries: Vec<(u32, Vec<u32>)> = rendered
            .iter()
            .flat_map(|t| t.items.iter())
            .filter_map(|ri| match &ri.snapshot.item {
                DisplayItem::ActivityRail { id, entries, .. } => Some((
                    *id,
                    entries.iter().filter(|e| e.id > 0).map(|e| e.id).collect(),
                )),
                _ => None,
            })
            .collect();

        let mut make_snapshot = |item: DisplayItem| -> ItemSnapshot {
            let (rail_folded, unacknowledged_attention_id) = match &item {
                DisplayItem::ActivityRail {
                    id,
                    entries,
                    is_active_phase,
                    followed_by_prose,
                } => {
                    if !rail_states.contains_key(id)
                        && let Some((old_id, _)) =
                            prior_rail_entries.iter().find(|(old_id, ids)| {
                                old_id != id
                                    && ids.iter().any(|oid| entries.iter().any(|e| e.id == *oid))
                            })
                    {
                        if let Some(prev_state) = rail_states.remove(old_id) {
                            rail_states.insert(*id, prev_state);
                        }
                        if let Some(prev_scroll) = rail_scroll_states.remove(old_id) {
                            rail_scroll_states.insert(*id, prev_scroll);
                        }
                    }
                    let analysis =
                        RailAnalysis::inspect(entries, *is_active_phase, *followed_by_prose);
                    let st = rail_states.entry(*id).or_insert_with(|| RailState {
                        user_fold_override: None,
                        acknowledged_attention_ids: std::collections::BTreeSet::new(),
                        was_working: analysis.is_working,
                    });
                    let (folded, attn_id) = analysis.resolve_folded(st, !entries.is_empty());
                    if attn_id.is_some() {
                        st.user_fold_override = None;
                    }
                    st.was_working = analysis.is_working;
                    (folded, attn_id)
                }
                DisplayItem::WorkingPlaceholder => (true, None),
                DisplayItem::Single { .. }
                | DisplayItem::MilestoneGroup { .. }
                | DisplayItem::TimeDivider { .. } => (false, None),
            };
            let peek_step = match (&item, peek_steps.as_ref()) {
                (DisplayItem::Single { msg, .. }, Some(state)) => state
                    .by_entry_id
                    .get(&msg.id)
                    .map(|step| (state.window_id, step.clone())),
                _ => None,
            };
            let message_images_sig = match (&item, cache_for_sig.as_ref()) {
                (DisplayItem::Single { msg, .. }, Some(cache))
                    if matches!(
                        msg.body,
                        MessageBody::User { .. } | MessageBody::UserSentNow { .. }
                    ) =>
                {
                    cache
                        .message_images(MessageImageSurface::Transcript, u64::from(msg.id))
                        .into_iter()
                        .map(|img| {
                            let decoded = img.available && cache.image(&img.sha256).is_some();
                            (img.sha256, img.available, decoded)
                        })
                        .collect()
                }
                _ => Vec::new(),
            };
            let error_recovery = match (&item, active_error_recovery.as_ref()) {
                (DisplayItem::Single { msg, .. }, Some(recovery))
                    if recovery.message_id == msg.id =>
                {
                    Some(recovery.clone())
                }
                _ => None,
            };
            let item_details = match &item {
                DisplayItem::Single { msg, .. } => details_by_id.get(&msg.id).cloned(),
                DisplayItem::ActivityRail { .. }
                | DisplayItem::MilestoneGroup { .. }
                | DisplayItem::TimeDivider { .. }
                | DisplayItem::WorkingPlaceholder => None,
            };
            let step_meta = match &item {
                DisplayItem::ActivityRail { entries, .. } => entries
                    .iter()
                    .filter_map(|entry| {
                        step_meta_by_id
                            .get(&entry.id)
                            .map(|meta| (entry.id, meta.clone()))
                    })
                    .collect(),
                DisplayItem::Single { msg, .. } => step_meta_by_id
                    .get(&msg.id)
                    .map(|meta| vec![(msg.id, meta.clone())])
                    .unwrap_or_default(),
                DisplayItem::MilestoneGroup { .. }
                | DisplayItem::TimeDivider { .. }
                | DisplayItem::WorkingPlaceholder => Vec::new(),
            };
            ItemSnapshot {
                item,
                epoch,
                rail_folded,
                unacknowledged_attention_id,
                actions_enabled,
                apply_enabled: self.apply_enabled.get(),
                peek_step,
                theme_generation,
                message_images_sig,
                error_recovery,
                details: item_details,
                step_meta,
            }
        };

        struct TurnSnapshot {
            speaker: Speaker,
            top_gap: i32,
            user_entry_id: Option<u32>,
            occurred_at_unix_ms: u64,
            turn_number: u32,
            usage: Option<Usage>,
            footer: Option<ReplyFooter>,
            items: Vec<ItemSnapshot>,
        }

        let new_snapshots: Vec<TurnSnapshot> = turns
            .into_iter()
            .map(|t| {
                let user_entry_id = if t.speaker == Speaker::You {
                    t.items.first().and_then(|item| match item {
                        DisplayItem::Single { msg, .. } => Some(msg.id),
                        _ => None,
                    })
                } else {
                    None
                };
                let snaps = t.items.into_iter().map(&mut make_snapshot).collect();
                TurnSnapshot {
                    speaker: t.speaker,
                    top_gap: t.top_gap,
                    user_entry_id,
                    occurred_at_unix_ms: t.occurred_at_unix_ms,
                    turn_number: t.turn_number,
                    usage: t.usage,
                    footer: t.footer,
                    items: snaps,
                }
            })
            .collect();
        drop(rail_states);
        drop(rail_scroll_states);

        let item_snapshots_share_identity = |old: &ItemSnapshot, new: &ItemSnapshot| -> bool {
            let nk = new.key();
            if nk.has_nonzero_id() && old.key() == nk {
                return true;
            }
            if let (
                DisplayItem::ActivityRail {
                    entries: old_entries,
                    ..
                },
                DisplayItem::ActivityRail {
                    entries: new_entries,
                    ..
                },
            ) = (&old.item, &new.item)
            {
                return new_entries
                    .iter()
                    .any(|ne| ne.id > 0 && old_entries.iter().any(|oe| oe.id == ne.id));
            }
            false
        };

        // Reconcile turns by stable turn/message identity so `trim_front > 0` evicts only leading widgets without tearing down surviving turn widgets or wiping text selection.
        let mut old_turns: Vec<Option<RenderedTurn>> = rendered.drain(..).map(Some).collect();
        let mut search_from = 0usize;
        let mut next_rendered: Vec<RenderedTurn> = Vec::with_capacity(new_snapshots.len());
        let mut surviving_wrappers: Vec<gtk::Widget> = Vec::with_capacity(new_snapshots.len());

        let turns_match_identity = |old: &RenderedTurn, new: &TurnSnapshot| -> bool {
            if old.speaker != new.speaker {
                return false;
            }
            if old.user_entry_id.is_some() && old.user_entry_id == new.user_entry_id {
                return true;
            }
            let has_shared_id = new.items.iter().any(|ni| {
                old.items
                    .iter()
                    .any(|oi| item_snapshots_share_identity(&oi.snapshot, ni))
            });
            if has_shared_id {
                return true;
            }
            old.items.len() == 1
                && new.items.len() == 1
                && old.items[0].snapshot.key() == ItemKey::WorkingPlaceholder
                && new.items[0].key() == ItemKey::WorkingPlaceholder
        };

        for new_turn in new_snapshots {
            let match_idx = (search_from..old_turns.len()).find(|&idx| {
                old_turns[idx]
                    .as_ref()
                    .is_some_and(|old| turns_match_identity(old, &new_turn))
            });

            if let Some(idx) = match_idx {
                for slot in &mut old_turns[search_from..idx] {
                    if let Some(removed) = slot.take() {
                        self.list_box.remove(&removed.wrapper);
                    }
                }
                if let Some(mut turn) = old_turns[idx].take() {
                    if turn.top_gap != new_turn.top_gap {
                        turn.top_gap = new_turn.top_gap;
                        turn.wrapper.set_margin_top(new_turn.top_gap);
                    }
                    if turn.occurred_at_unix_ms != new_turn.occurred_at_unix_ms
                        || turn.turn_number != new_turn.turn_number
                        || turn.usage != new_turn.usage
                    {
                        turn.occurred_at_unix_ms = new_turn.occurred_at_unix_ms;
                        turn.turn_number = new_turn.turn_number;
                        turn.usage = new_turn.usage;
                        if turn.speaker != Speaker::System {
                            let hover_usage = if turn.speaker == Speaker::Minga {
                                turn.usage
                            } else {
                                None
                            };
                            let next_text = format_hover_metadata_for_turn(
                                if turn.speaker == Speaker::You {
                                    turn.turn_number
                                } else {
                                    0
                                },
                                turn.occurred_at_unix_ms,
                                hover_usage,
                            )
                            .unwrap_or_default();
                            *turn.hover_meta_text.borrow_mut() = next_text.clone();
                            if let Some(ref pill) = turn.hover_pill {
                                pill.set_label(&next_text);
                                pill.set_visible(turn.hover_active.get() && !next_text.is_empty());
                            }
                            turn.container.update_property(&[
                                gtk::accessible::Property::Description(&next_text),
                            ]);
                        }
                    }
                    surviving_wrappers.extend(self.reconcile_turn_items(&mut turn, new_turn.items));
                    if turn.speaker == Speaker::Minga
                        && (turn.footer != new_turn.footer
                            || turn.footer_review_key != active_review_key
                            || turn.footer_pane_target != active_pane_target
                            || turn.footer_actions_enabled != actions_enabled)
                    {
                        if let Some(old_footer) = turn.footer_widget.take() {
                            turn.container.remove(&old_footer);
                        }
                        turn.footer = new_turn.footer;
                        turn.footer_review_key.clone_from(&active_review_key);
                        turn.footer_pane_target = active_pane_target;
                        turn.footer_actions_enabled = actions_enabled;
                        if let Some(ref footer) = turn.footer {
                            let widget = build_reply_footer_widget(
                                footer,
                                &active_review_key,
                                active_pane_target,
                                actions_enabled,
                                &self.sink,
                            );
                            if let Some(ref strip) = turn.focus_meta_strip {
                                widget.insert_before(&turn.container, Some(strip));
                            } else {
                                turn.container.append(&widget);
                            }
                            turn.footer_widget = Some(widget);
                        }
                    }
                    next_rendered.push(turn);
                }
                search_from = idx + 1;
            } else {
                let turn = self.build_turn_widget(
                    new_turn.speaker,
                    new_turn.top_gap,
                    new_turn.user_entry_id,
                    new_turn.occurred_at_unix_ms,
                    new_turn.turn_number,
                    new_turn.usage,
                    new_turn.footer,
                    &active_review_key,
                    active_pane_target,
                    actions_enabled,
                    new_turn.items,
                );
                let after_widget = next_rendered
                    .last()
                    .map(|t| t.wrapper.clone())
                    .unwrap_or_else(|| self.earlier_btn.clone().upcast());
                turn.wrapper
                    .insert_after(&self.list_box, Some(&after_widget));
                next_rendered.push(turn);
            }
        }

        for slot in &mut old_turns[search_from..] {
            if let Some(removed) = slot.take() {
                self.list_box.remove(&removed.wrapper);
            }
        }
        *rendered = next_rendered;
        drop(rendered);

        if let Some(PreScrollAnchor {
            old_scroll_y,
            bounds: pre_bounds,
        }) = pre_anchor
            && !self.is_following()
        {
            let keep_existing = self
                .pending_scroll_anchor
                .borrow()
                .as_ref()
                .is_some_and(|existing| surviving_wrappers.iter().any(|w| w == &existing.widget));
            if !keep_existing {
                let candidate = surviving_wrappers
                    .iter()
                    .filter_map(|w| {
                        pre_bounds
                            .get(&(w.as_ptr() as usize))
                            .map(|&(y, h)| (w, y, h))
                    })
                    .find(|&(_, y, h)| y + h >= old_scroll_y - 1.0)
                    .or_else(|| {
                        surviving_wrappers.iter().rev().find_map(|w| {
                            pre_bounds
                                .get(&(w.as_ptr() as usize))
                                .map(|&(y, h)| (w, y, h))
                        })
                    });

                if let Some((widget, old_y, _)) = candidate {
                    let next_gen = self.pending_anchor_gen.get().wrapping_add(1);
                    self.pending_anchor_gen.set(next_gen);
                    *self.pending_scroll_anchor.borrow_mut() = Some(PendingScrollAnchor {
                        generation: next_gen,
                        widget: widget.clone(),
                        old_y,
                        old_scroll_y,
                    });
                    let weak = Rc::downgrade(self);
                    let post_layout = Cell::new(false);
                    self.list_box.add_tick_callback(move |_, _| {
                        let Some(view) = weak.upgrade() else {
                            return glib::ControlFlow::Break;
                        };
                        if view.pending_anchor_gen.get() != next_gen {
                            return glib::ControlFlow::Break;
                        }
                        if !post_layout.get() {
                            post_layout.set(true);
                            return glib::ControlFlow::Continue;
                        }
                        view.try_apply_pending_scroll_anchor(false);
                        glib::ControlFlow::Break
                    });
                } else {
                    *self.pending_scroll_anchor.borrow_mut() = None;
                }
            }
        }

        self.apply_focus_in_place(self.focus_state.get());
        self.update_sticky_bar();
    }

    /// Applies section `0x1B` (`transcript_focus`) in place: updates the per-conversation
    /// `rail_toggle_gen` and `scroll_gen` baselines, toggles the target rail or executes the
    /// latest one-shot scroll command on strictly increasing generations, updates focus
    /// classes/metadata/hints without rebuilding live turn widgets, and scrolls a newly focused
    /// item into view (pausing auto-follow).
    pub fn apply_transcript_focus(
        self: &Rc<Self>,
        focused_entry_id: u32,
        focused_block_index: i32,
        rail_toggle_entry_id: u32,
        rail_toggle_gen: u32,
        scroll_cmd: u8,
        scroll_gen: u32,
    ) {
        let mut baseline = self.last_rail_toggle_gen.get();
        let toggle_target =
            next_rail_toggle_target(&mut baseline, rail_toggle_gen, rail_toggle_entry_id);
        self.last_rail_toggle_gen.set(baseline);

        if let Some(target_rail_id) = toggle_target {
            let toggle_info = self.find_rail_toggle_info(target_rail_id);
            if let Some((folded, attention_ids)) = toggle_info {
                self.handle_rail_action(
                    target_rail_id,
                    RailUiAction::ToggleFold {
                        folded: !folded,
                        acknowledged_attention_ids: attention_ids,
                    },
                );
            }
        }

        let mut scroll_baseline = self.last_scroll_gen.get();
        let pending_scroll = next_scroll_command(&mut scroll_baseline, scroll_gen, scroll_cmd);
        self.last_scroll_gen.set(scroll_baseline);

        let next_focus = TranscriptFocusState {
            entry_id: focused_entry_id,
            block_index: focused_block_index,
        };
        self.focus_state.set(next_focus);
        self.apply_focus_in_place(next_focus);

        if let Some(cmd) = pending_scroll {
            self.pre_focus_scroll_y.set(None);
            match cmd {
                ScrollCommand::PageDown => self.scroll_by_half_page(1.0),
                ScrollCommand::PageUp => self.scroll_by_half_page(-1.0),
                ScrollCommand::Bottom => {
                    self.set_following(true);
                    self.scroll_to_bottom_now();
                }
                ScrollCommand::Top => {
                    self.set_following(false);
                    self.scroll_to_offset_now(0.0);
                    self.schedule_debounced_anchor_report();
                }
            }
            self.last_scrolled_focus.set(next_focus);
        } else if next_focus.entry_id == 0 {
            let prev_scrolled = self.last_scrolled_focus.get();
            self.last_scrolled_focus
                .set(TranscriptFocusState::default());
            if prev_scrolled.entry_id > 0 && !self.input_focused.get() {
                if let Some(saved_y) = self.pre_focus_scroll_y.take() {
                    self.set_following(false);
                    self.scroll_to_offset_now(saved_y);
                    self.schedule_debounced_anchor_report();
                }
            } else {
                self.pre_focus_scroll_y.set(None);
            }
        } else if next_focus != self.last_scrolled_focus.get() {
            let prev_scrolled = self.last_scrolled_focus.get();
            if prev_scrolled.entry_id == 0 && !self.input_focused.get() && !self.is_following() {
                self.pre_focus_scroll_y
                    .set(Some(self.scroller.vadjustment().value()));
            }
            if next_focus.block_index < 0 && self.is_latest_focus_target(next_focus) {
                if self.is_following() {
                    self.last_scrolled_focus.set(next_focus);
                } else {
                    self.set_following(true);
                    self.scroll_to_bottom_now();
                    if self.scroller.vadjustment().upper() > 0.0 {
                        self.last_scrolled_focus.set(next_focus);
                    }
                }
            } else {
                self.set_following(false);
                if self.scroll_to_focused_item(next_focus) {
                    self.last_scrolled_focus.set(next_focus);
                    self.schedule_post_layout_focus_scroll(next_focus);
                }
            }
        }
    }

    fn is_latest_focus_target(&self, focus: TranscriptFocusState) -> bool {
        let rendered = self.rendered_turns.borrow();
        let latest = rendered.iter().rev().find_map(|turn| {
            turn.items
                .iter()
                .rev()
                .find_map(|item| match &item.snapshot.item {
                    DisplayItem::ActivityRail { id, .. } if *id > 0 => Some(TranscriptFocusState {
                        entry_id: *id,
                        block_index: -1,
                    }),
                    DisplayItem::Single { msg, .. } if msg.id > 0 => match &msg.body {
                        MessageBody::User { .. } | MessageBody::UserSentNow { .. } => {
                            Some(TranscriptFocusState {
                                entry_id: msg.id,
                                block_index: -1,
                            })
                        }
                        MessageBody::Assistant { .. }
                        | MessageBody::AssistantMarkdown { .. }
                        | MessageBody::StyledAssistant { .. } => {
                            let count = count_code_blocks_in_body(&msg.body);
                            let block_index = if count > 0 {
                                i32::try_from(count - 1).unwrap_or(-1)
                            } else {
                                -1
                            };
                            Some(TranscriptFocusState {
                                entry_id: msg.id,
                                block_index,
                            })
                        }
                        _ => None,
                    },
                    _ => None,
                })
        });
        latest == Some(focus)
    }

    fn find_rail_toggle_info(&self, target_rail_id: u32) -> Option<(bool, Vec<u32>)> {
        let rendered = self.rendered_turns.borrow();
        for turn in rendered.iter() {
            for item in &turn.items {
                if let DisplayItem::ActivityRail {
                    id,
                    entries,
                    is_active_phase,
                    followed_by_prose,
                } = &item.snapshot.item
                    && *id == target_rail_id
                {
                    let analysis =
                        RailAnalysis::inspect(entries, *is_active_phase, *followed_by_prose);
                    return Some((
                        item.snapshot.rail_folded,
                        analysis.attention_entry_ids.clone(),
                    ));
                }
            }
        }
        None
    }

    fn apply_focus_in_place(&self, focus: TranscriptFocusState) {
        let epoch = self.last_epoch.get();
        let actions_enabled = self.last_actions_enabled.get();
        let rendered = self.rendered_turns.borrow();
        for turn in rendered.iter() {
            let mut turn_has_whole_focus = false;
            let mut turn_focus_meta = String::new();
            let mut turn_focus_actions: Vec<markdown::FocusMetaAction> = Vec::new();

            if turn.speaker == Speaker::You {
                let user_focused = focus.entry_id > 0
                    && focus.block_index == -1
                    && turn.user_entry_id == Some(focus.entry_id);
                set_css_class(&turn.container, "minga-agent-item-focused", user_focused);
                if user_focused {
                    let entry_id = turn.user_entry_id.unwrap_or(0);
                    turn_has_whole_focus = true;
                    turn_focus_meta = format_focus_metadata_line_for_turn(
                        turn.turn_number,
                        turn.occurred_at_unix_ms,
                        None,
                        &[],
                    );
                    turn_focus_actions = vec![
                        markdown::FocusMetaAction {
                            label: "Y copy",
                            accessible_name: "Copy message",
                            command: format!("agent_copy_message:{epoch}:{entry_id}"),
                            enabled: actions_enabled && entry_id > 0,
                        },
                        markdown::FocusMetaAction {
                            label: "i compose",
                            accessible_name: "Compose",
                            command: "agent_focus_input".to_string(),
                            enabled: actions_enabled,
                        },
                    ];
                }
            } else if turn.speaker == Speaker::Minga {
                for item in &turn.items {
                    match &item.snapshot.item {
                        DisplayItem::ActivityRail { id, .. } => {
                            let rail_focused = focus.entry_id > 0
                                && focus.block_index == -1
                                && *id == focus.entry_id;
                            set_css_class(&item.widget, "minga-agent-item-focused", rail_focused);
                            if let Some(hint) = find_descendant_with_class(
                                &item.widget,
                                "minga-agent-rail-focus-hint",
                            )
                            .and_then(|w| w.downcast::<gtk::Label>().ok())
                            {
                                hint.set_label(rail_focus_hint_text(item.snapshot.rail_folded));
                                hint.set_visible(rail_focused);
                            }
                        }
                        DisplayItem::Single { msg, .. } => {
                            let is_msg_match = focus.entry_id > 0 && msg.id == focus.entry_id;
                            let reply_focused = is_msg_match && focus.block_index == -1;
                            set_css_class(&item.widget, "minga-agent-reply-focused", reply_focused);
                            if reply_focused {
                                turn_has_whole_focus = true;
                                let has_code = message_has_code_blocks(&msg.body);
                                turn_focus_meta = format_focus_metadata_line(
                                    turn.occurred_at_unix_ms,
                                    turn.usage,
                                    &[],
                                );
                                let mut list = vec![markdown::FocusMetaAction {
                                    label: "Y copy",
                                    accessible_name: "Copy reply",
                                    command: format!("agent_copy_message:{epoch}:{}", msg.id),
                                    enabled: actions_enabled && msg.id > 0,
                                }];
                                if has_code {
                                    list.push(markdown::FocusMetaAction {
                                        label: "y copy code",
                                        accessible_name: "Copy code block",
                                        command: format!(
                                            "agent_copy_code_block:{epoch}:{}:0",
                                            msg.id
                                        ),
                                        enabled: actions_enabled && msg.id > 0,
                                    });
                                }
                                list.push(markdown::FocusMetaAction {
                                    label: "i compose",
                                    accessible_name: "Compose",
                                    command: "agent_focus_input".to_string(),
                                    enabled: actions_enabled,
                                });
                                turn_focus_actions = list;
                            }

                            let mut code_cards = Vec::new();
                            collect_descendants_with_class(
                                &item.widget,
                                "minga-agent-code-card",
                                &mut code_cards,
                            );
                            for (idx, card) in code_cards.into_iter().enumerate() {
                                let code_focused = is_msg_match
                                    && focus.block_index >= 0
                                    && usize::try_from(focus.block_index).ok() == Some(idx);
                                set_css_class(&card, "minga-agent-item-focused", code_focused);
                                if let Some(strip) =
                                    find_descendant_with_class(&card, "minga-agent-focus-meta")
                                        .and_then(|w| w.downcast::<gtk::Box>().ok())
                                {
                                    if code_focused {
                                        let meta_text = format_focus_metadata_line(
                                            turn.occurred_at_unix_ms,
                                            turn.usage,
                                            &[],
                                        );
                                        let mut actions = vec![markdown::FocusMetaAction {
                                            label: "y copy code",
                                            accessible_name: "Copy code block",
                                            command: format!(
                                                "agent_copy_code_block:{epoch}:{}:{idx}",
                                                msg.id
                                            ),
                                            enabled: actions_enabled && msg.id > 0,
                                        }];
                                        if self.apply_enabled.get() {
                                            let can_apply = actions_enabled
                                                && msg.id > 0
                                                && find_descendant_with_class(
                                                    &card,
                                                    "minga-agent-code-streaming",
                                                )
                                                .is_none_or(|w| !w.is_visible());
                                            actions.push(markdown::FocusMetaAction {
                                                label: "ga apply",
                                                accessible_name: "Apply code block",
                                                command: format!(
                                                    "agent_apply_code_block:{epoch}:{}:{idx}",
                                                    msg.id
                                                ),
                                                enabled: can_apply,
                                            });
                                        }
                                        actions.push(markdown::FocusMetaAction {
                                            label: "Y copy reply",
                                            accessible_name: "Copy reply",
                                            command: format!(
                                                "agent_copy_message:{epoch}:{}",
                                                msg.id
                                            ),
                                            enabled: actions_enabled && msg.id > 0,
                                        });
                                        actions.push(markdown::FocusMetaAction {
                                            label: "i compose",
                                            accessible_name: "Compose",
                                            command: "agent_focus_input".to_string(),
                                            enabled: actions_enabled,
                                        });
                                        markdown::set_focus_meta_strip(
                                            &strip, &meta_text, &actions, &self.sink, None,
                                        );
                                    } else {
                                        strip.set_visible(false);
                                    }
                                }
                            }
                        }
                        DisplayItem::MilestoneGroup { .. }
                        | DisplayItem::TimeDivider { .. }
                        | DisplayItem::WorkingPlaceholder => {}
                    }
                }
            } else if turn.speaker == Speaker::System {
                for item in &turn.items {
                    let system_focused = match &item.snapshot.item {
                        DisplayItem::Single { msg, .. } => {
                            focus.entry_id > 0
                                && focus.block_index == -1
                                && msg.id == focus.entry_id
                        }
                        DisplayItem::MilestoneGroup { entry_ids, .. } => {
                            focus.entry_id > 0
                                && focus.block_index == -1
                                && entry_ids.contains(&focus.entry_id)
                        }
                        _ => false,
                    };
                    set_css_class(&item.widget, "minga-agent-reply-focused", system_focused);
                }
            }

            if let Some(ref strip) = turn.focus_meta_strip {
                if turn_has_whole_focus
                    && (!turn_focus_meta.is_empty() || !turn_focus_actions.is_empty())
                {
                    markdown::set_focus_meta_strip(
                        strip,
                        &turn_focus_meta,
                        &turn_focus_actions,
                        &self.sink,
                        None,
                    );
                } else {
                    strip.set_visible(false);
                }
            }
        }
    }

    fn scroll_to_focused_item(&self, focus: TranscriptFocusState) -> bool {
        let Some(widget) = self.find_focused_widget(focus) else {
            return false;
        };
        // Compute in the scrolled content coordinate space so CSS padding on `list_box` does not shift focused items downward by the top padding height, and use `compute_bounds` so card borders and padding are included in the centered box.
        let scroll_content = self
            .scroller
            .child()
            .and_then(|child| child.downcast::<gtk::Viewport>().ok())
            .and_then(|vp| vp.child());
        let target_widget = scroll_content
            .as_ref()
            .unwrap_or_else(|| self.list_box.upcast_ref());
        let Some(bounds) = widget.compute_bounds(target_widget) else {
            return false;
        };
        let vadj = self.scroller.vadjustment();
        let page = vadj.page_size();
        let max_val = (vadj.upper() - page).max(0.0);
        let h = f64::from(bounds.height());
        let center_pad = ((page - h) * 0.5).max(0.0);
        let target = (f64::from(bounds.y()) - center_pad).clamp(0.0, max_val);
        let mut state = self.follow.borrow_mut();
        state.programmatic_scroll = true;
        drop(state);
        vadj.set_value(target);
        self.follow.borrow_mut().programmatic_scroll = false;
        true
    }

    fn schedule_post_layout_focus_scroll(self: &Rc<Self>, focus: TranscriptFocusState) {
        let Some(clock) = self.scroller.frame_clock() else {
            return;
        };
        let weak = Rc::downgrade(self);
        let initial_y = self.scroller.vadjustment().value();
        let handler: Rc<RefCell<Option<glib::SignalHandlerId>>> = Rc::new(RefCell::new(None));
        let handler_ref = Rc::clone(&handler);
        let id = clock.connect_after_paint(move |clock| {
            if let Some(sig) = handler_ref.borrow_mut().take() {
                clock.disconnect(sig);
            }
            if let Some(view) = weak.upgrade()
                && view.focus_state.get() == focus
                && view.last_scrolled_focus.get() == focus
                && !view.is_following()
                && (view.scroller.vadjustment().value() - initial_y).abs() <= 1.0
            {
                view.scroll_to_focused_item(focus);
            }
        });
        *handler.borrow_mut() = Some(id);
        clock.request_phase(gdk::FrameClockPhase::PAINT);
    }

    fn find_focused_widget(&self, focus: TranscriptFocusState) -> Option<gtk::Widget> {
        let rendered = self.rendered_turns.borrow();
        for turn in rendered.iter() {
            if turn.speaker == Speaker::You && turn.user_entry_id == Some(focus.entry_id) {
                return Some(turn.wrapper.clone());
            }
            for item in &turn.items {
                match &item.snapshot.item {
                    DisplayItem::ActivityRail { id, .. } if *id == focus.entry_id => {
                        return Some(item.widget.clone());
                    }
                    DisplayItem::MilestoneGroup { entry_ids, .. }
                        if entry_ids.contains(&focus.entry_id) =>
                    {
                        return Some(item.widget.clone());
                    }
                    DisplayItem::Single { msg, .. } if msg.id == focus.entry_id => {
                        if focus.block_index >= 0 {
                            let mut code_cards = Vec::new();
                            collect_descendants_with_class(
                                &item.widget,
                                "minga-agent-code-card",
                                &mut code_cards,
                            );
                            if let Ok(idx) = usize::try_from(focus.block_index)
                                && let Some(card) = code_cards.get(idx)
                            {
                                return Some(card.clone());
                            }
                        }
                        return Some(item.widget.clone());
                    }
                    _ => {}
                }
            }
        }
        None
    }

    fn reconcile_turn_items(
        self: &Rc<Self>,
        turn: &mut RenderedTurn,
        new_items: Vec<ItemSnapshot>,
    ) -> Vec<gtk::Widget> {
        let mut old_items: Vec<Option<RenderedItem>> = turn.items.drain(..).map(Some).collect();
        let mut search_from = 0usize;
        let mut next_items: Vec<RenderedItem> = Vec::with_capacity(new_items.len());
        let mut surviving_widgets: Vec<gtk::Widget> = Vec::with_capacity(new_items.len());

        for snap in new_items {
            let new_key = snap.key();
            let match_idx = (search_from..old_items.len()).find(|&idx| {
                old_items[idx].as_ref().is_some_and(|old| {
                    if old.snapshot.key() == new_key {
                        return true;
                    }
                    if let (
                        DisplayItem::ActivityRail {
                            entries: old_entries,
                            ..
                        },
                        DisplayItem::ActivityRail {
                            entries: new_entries,
                            ..
                        },
                    ) = (&old.snapshot.item, &snap.item)
                    {
                        return new_entries
                            .iter()
                            .any(|ne| ne.id > 0 && old_entries.iter().any(|oe| oe.id == ne.id));
                    }
                    false
                })
            });

            if let Some(idx) = match_idx {
                for slot in &mut old_items[search_from..idx] {
                    if let Some(removed) = slot.take() {
                        turn.container.remove(&removed.widget);
                    }
                }
                if let Some(mut rendered_item) = old_items[idx].take() {
                    if !rendered_item.snapshot.same_content(&snap) {
                        if self.update_item_widget_in_place(
                            &rendered_item.widget,
                            &rendered_item.snapshot,
                            &snap,
                        ) {
                            rendered_item.snapshot = snap;
                            surviving_widgets.push(rendered_item.widget.clone());
                        } else {
                            let restore_rail_focus =
                                matches!(snap.item, DisplayItem::ActivityRail { .. })
                                    && find_rail_toggle_button(&rendered_item.widget)
                                        .is_some_and(|btn| btn.has_focus() || btn.is_focus());
                            let new_widget = self.build_item_widget(&snap);
                            new_widget.insert_after(&turn.container, Some(&rendered_item.widget));
                            turn.container.remove(&rendered_item.widget);
                            if restore_rail_focus
                                && let Some(new_btn) = find_rail_toggle_button(&new_widget)
                            {
                                new_btn.grab_focus();
                            }
                            rendered_item = RenderedItem {
                                snapshot: snap,
                                widget: new_widget,
                            };
                        }
                    } else {
                        surviving_widgets.push(rendered_item.widget.clone());
                    }
                    next_items.push(rendered_item);
                }
                search_from = idx + 1;
            } else {
                let new_widget = self.build_item_widget(&snap);
                if let Some(prev) = next_items.last() {
                    new_widget.insert_after(&turn.container, Some(&prev.widget));
                } else if let Some(ref header) = turn.header_widget {
                    new_widget.insert_after(&turn.container, Some(header));
                } else {
                    turn.container.prepend(&new_widget);
                }
                next_items.push(RenderedItem {
                    snapshot: snap,
                    widget: new_widget,
                });
            }
        }

        for slot in &mut old_items[search_from..] {
            if let Some(removed) = slot.take() {
                turn.container.remove(&removed.widget);
            }
        }
        turn.items = next_items;
        surviving_widgets
    }

    fn update_item_widget_in_place(
        self: &Rc<Self>,
        widget: &gtk::Widget,
        old_snap: &ItemSnapshot,
        new_snap: &ItemSnapshot,
    ) -> bool {
        if old_snap.epoch != new_snap.epoch
            || old_snap.theme_generation != new_snap.theme_generation
            || old_snap.actions_enabled != new_snap.actions_enabled
            || old_snap.apply_enabled != new_snap.apply_enabled
            || old_snap.peek_step != new_snap.peek_step
            || old_snap.error_recovery != new_snap.error_recovery
            || old_snap.message_images_sig != new_snap.message_images_sig
        {
            return false;
        }
        if let (
            DisplayItem::ActivityRail {
                entries: old_entries,
                is_active_phase: old_active,
                followed_by_prose: old_prose,
                ..
            },
            DisplayItem::ActivityRail {
                id: new_id,
                entries: new_entries,
                is_active_phase: new_active,
                followed_by_prose: new_prose,
            },
        ) = (&old_snap.item, &new_snap.item)
        {
            let weak = Rc::downgrade(self);
            let on_ui_action: Rc<dyn Fn(u32, RailUiAction)> = Rc::new(move |rail_id, action| {
                if let Some(view) = weak.upgrade() {
                    view.handle_rail_action(rail_id, action);
                }
            });
            let old_step_meta: HashMap<u32, ToolStepMeta> =
                old_snap.step_meta.iter().cloned().collect();
            let new_step_meta: HashMap<u32, ToolStepMeta> =
                new_snap.step_meta.iter().cloned().collect();
            return try_update_activity_rail_in_place(
                widget,
                old_entries,
                *old_active,
                *old_prose,
                old_snap.rail_folded,
                &old_step_meta,
                *new_id,
                new_entries,
                *new_active,
                *new_prose,
                new_snap.rail_folded,
                new_snap.unacknowledged_attention_id,
                new_snap.actions_enabled,
                &new_step_meta,
                &self.sink,
                &self.rail_scroll_states,
                on_ui_action,
            );
        }
        let (DisplayItem::Single { msg: old_msg, .. }, DisplayItem::Single { msg: new_msg, .. }) =
            (&old_snap.item, &new_snap.item)
        else {
            return false;
        };
        match (&old_msg.body, &new_msg.body) {
            (MessageBody::Assistant { .. }, MessageBody::Assistant { text }) => {
                let Some(lbl) = widget.downcast_ref::<gtk::Label>() else {
                    return false;
                };
                let s = checked_text(text);
                markdown::update_label_preserving_selection(lbl, |l| l.set_label(s.as_ref()));
                true
            }
            (
                MessageBody::StyledAssistant { lines: old_lines },
                MessageBody::StyledAssistant { lines: new_lines },
            ) => {
                let Some(vbox) = widget.downcast_ref::<gtk::Box>() else {
                    return false;
                };
                let code_bg = Some(
                    self.roles
                        .borrow()
                        .get(minga_model::design_tokens::ColorRole::SurfaceBar),
                );
                markdown::reconcile_styled_lines_box(
                    vbox,
                    old_lines,
                    new_lines,
                    metrics::TypeStep::Title,
                    false,
                    true,
                    true,
                    code_bg,
                );
                true
            }
            (
                MessageBody::AssistantMarkdown { blocks: old_blocks },
                MessageBody::AssistantMarkdown { blocks: new_blocks },
            ) => {
                let Some(vbox) = widget.downcast_ref::<gtk::Box>() else {
                    return false;
                };
                let code_bg = Some(
                    self.roles
                        .borrow()
                        .get(minga_model::design_tokens::ColorRole::SurfaceBar),
                );
                let code_ctx = markdown::CodeBlockContext {
                    epoch: self.last_epoch.get(),
                    entry_id: new_msg.id,
                    actions_enabled: new_snap.actions_enabled,
                    apply_enabled: new_snap.apply_enabled,
                    sink: self.sink.clone(),
                    pending_copy_btn: Some(Rc::clone(&self.pending_copy_btn)),
                };
                markdown::reconcile_markdown_blocks_box_with_actions(
                    vbox,
                    old_blocks,
                    new_blocks,
                    code_bg,
                    Some(&code_ctx),
                );
                true
            }
            _ => false,
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn build_turn_widget(
        self: &Rc<Self>,
        speaker: Speaker,
        top_gap: i32,
        user_entry_id: Option<u32>,
        occurred_at_unix_ms: u64,
        turn_number: u32,
        usage: Option<Usage>,
        footer: Option<ReplyFooter>,
        review_key: &str,
        pane_target: Option<(u16, u64)>,
        actions_enabled: bool,
        items: Vec<ItemSnapshot>,
    ) -> RenderedTurn {
        if speaker == Speaker::System {
            let container = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(metrics::spacing::XS as i32)
                .hexpand(true)
                .margin_top(top_gap)
                .css_classes(["minga-agent-turn-system"])
                .build();
            let mut rendered_items = Vec::with_capacity(items.len());
            for snap in items {
                let widget = self.build_item_widget(&snap);
                container.append(&widget);
                rendered_items.push(RenderedItem {
                    snapshot: snap,
                    widget,
                });
            }
            return RenderedTurn {
                speaker,
                top_gap,
                user_entry_id: None,
                occurred_at_unix_ms,
                turn_number: 0,
                usage: None,
                footer: None,
                footer_review_key: String::new(),
                footer_pane_target: None,
                footer_actions_enabled: actions_enabled,
                wrapper: container.clone().upcast(),
                container,
                hover_pill: None,
                hover_meta_text: Rc::new(RefCell::new(String::new())),
                hover_active: Rc::new(Cell::new(false)),
                footer_widget: None,
                focus_meta_strip: None,
                header_widget: None,
                items: rendered_items,
            };
        }

        let (turn_class, a11y_label) = match speaker {
            Speaker::You => ("minga-agent-turn-you", "You"),
            Speaker::Minga | Speaker::System => ("minga-agent-turn-minga", "Minga"),
        };
        let container = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing((metrics::spacing::XS + metrics::spacing::PIXEL) as i32)
            .hexpand(true)
            .css_classes([turn_class])
            .build();
        container.set_accessible_role(gtk::AccessibleRole::Group);

        let mut rendered_items = Vec::with_capacity(items.len());
        for snap in items {
            let widget = self.build_item_widget(&snap);
            container.append(&widget);
            rendered_items.push(RenderedItem {
                snapshot: snap,
                widget,
            });
        }

        let footer_widget = if speaker == Speaker::Minga {
            footer.as_ref().map(|f| {
                build_reply_footer_widget(f, review_key, pane_target, actions_enabled, &self.sink)
            })
        } else {
            None
        };
        if let Some(ref fw) = footer_widget {
            container.append(fw);
        }

        let focus_meta_strip = markdown::build_focus_meta_strip();
        container.append(&focus_meta_strip);

        let hover_usage = if speaker == Speaker::Minga {
            usage
        } else {
            None
        };
        let meta_text = format_hover_metadata_for_turn(
            if speaker == Speaker::You {
                turn_number
            } else {
                0
            },
            occurred_at_unix_ms,
            hover_usage,
        )
        .unwrap_or_default();
        container.update_property(&[
            gtk::accessible::Property::Label(a11y_label),
            gtk::accessible::Property::Description(&meta_text),
        ]);

        let overlay = gtk::Overlay::builder()
            .hexpand(true)
            .margin_top(top_gap)
            .build();
        overlay.set_child(Some(&container));

        let pill = gtk::Label::builder()
            .label(&meta_text)
            .halign(gtk::Align::End)
            .valign(gtk::Align::End)
            .can_target(false)
            .visible(false)
            .accessible_role(gtk::AccessibleRole::Presentation)
            .css_classes(["minga-agent-hover-meta"])
            .build();
        overlay.add_overlay(&pill);

        let hover_meta_text = Rc::new(RefCell::new(meta_text));
        let hover_active = Rc::new(Cell::new(false));
        let motion = gtk::EventControllerMotion::new();
        {
            let pill_enter = pill.clone();
            let meta_enter = Rc::clone(&hover_meta_text);
            let active_enter = Rc::clone(&hover_active);
            motion.connect_enter(move |_, _, _| {
                active_enter.set(true);
                pill_enter.set_visible(!meta_enter.borrow().is_empty());
            });
        }
        {
            let pill_leave = pill.clone();
            let active_leave = Rc::clone(&hover_active);
            motion.connect_leave(move |_| {
                active_leave.set(false);
                pill_leave.set_visible(false);
            });
        }
        overlay.add_controller(motion);

        RenderedTurn {
            speaker,
            top_gap,
            user_entry_id,
            occurred_at_unix_ms,
            turn_number: if speaker == Speaker::You {
                turn_number
            } else {
                0
            },
            usage,
            footer: if speaker == Speaker::Minga {
                footer
            } else {
                None
            },
            footer_review_key: review_key.to_string(),
            footer_pane_target: pane_target,
            footer_actions_enabled: actions_enabled,
            wrapper: overlay.upcast(),
            container,
            hover_pill: Some(pill),
            hover_meta_text,
            hover_active,
            footer_widget,
            focus_meta_strip: Some(focus_meta_strip),
            header_widget: None,
            items: rendered_items,
        }
    }

    fn build_item_widget(self: &Rc<Self>, snap: &ItemSnapshot) -> gtk::Widget {
        match &snap.item {
            DisplayItem::ActivityRail {
                id,
                entries,
                is_active_phase,
                followed_by_prose,
            } => {
                let weak = Rc::downgrade(self);
                let on_ui_action: Rc<dyn Fn(u32, RailUiAction)> =
                    Rc::new(move |rail_id, action| {
                        if let Some(view) = weak.upgrade() {
                            view.handle_rail_action(rail_id, action);
                        }
                    });
                let step_meta: HashMap<u32, ToolStepMeta> =
                    snap.step_meta.iter().cloned().collect();
                render_activity_rail_with_meta(
                    *id,
                    entries,
                    *is_active_phase,
                    *followed_by_prose,
                    snap.rail_folded,
                    snap.unacknowledged_attention_id,
                    snap.actions_enabled,
                    &step_meta,
                    &self.sink,
                    &self.rail_scroll_states,
                    on_ui_action,
                )
                .upcast()
            }
            DisplayItem::WorkingPlaceholder => {
                let noop: Rc<dyn Fn(u32, RailUiAction)> = Rc::new(|_, _| {});
                render_activity_rail(
                    0,
                    &[],
                    true,
                    false,
                    true,
                    None,
                    snap.actions_enabled,
                    &self.sink,
                    &self.rail_scroll_states,
                    noop,
                )
                .upcast()
            }
            DisplayItem::MilestoneGroup { labels, .. } => build_milestone_group(labels).upcast(),
            DisplayItem::TimeDivider {
                occurred_at_unix_ms,
                ..
            } => {
                build_time_divider(*occurred_at_unix_ms, self.reference_now_unix_ms.get()).upcast()
            }
            DisplayItem::Single { msg, .. } => {
                if let Some((window_id, step)) = &snap.peek_step {
                    build_subagent_step_row(*window_id, step, msg, snap.actions_enabled, &self.sink)
                } else {
                    let meta = snap.step_meta.first().map(|(_, m)| m);
                    let details = snap.details.as_deref();
                    self.build_message_widget(msg, snap.actions_enabled, meta, details)
                }
            }
        }
    }

    fn handle_rail_action(self: &Rc<Self>, rail_id: u32, action: RailUiAction) {
        {
            let mut states = self.rail_states.borrow_mut();
            let entry = states.entry(rail_id).or_default();
            let RailUiAction::ToggleFold {
                folded,
                acknowledged_attention_ids,
            } = action;
            entry.user_fold_override = Some(folded);
            entry
                .acknowledged_attention_ids
                .extend(acknowledged_attention_ids);
        }
        if let Some(transcript) = self.last_transcript.borrow().clone() {
            let pre_anchor = self.capture_pre_scroll_anchor();
            self.reconcile_turns(
                &transcript,
                self.last_turn_active.get(),
                self.last_show_working_tail.get(),
                self.last_actions_enabled.get(),
                pre_anchor,
            );
        }
    }

    fn build_message_widget(
        &self,
        msg: &TranscriptMessage,
        actions_enabled: bool,
        step_meta: Option<&ToolStepMeta>,
        details: Option<&AgentTranscriptEntryDetails>,
    ) -> gtk::Widget {
        match &msg.body {
            MessageBody::User { text } => {
                let s = checked_text(text);
                if let Some(cache) = self.asset_cache.borrow().as_ref().map(|(c, _)| c.clone()) {
                    let images =
                        cache.message_images(MessageImageSurface::Transcript, u64::from(msg.id));
                    if !images.is_empty() {
                        let widget = image_preview::build_inline_message_widget(
                            s.as_ref(),
                            &images,
                            MessageImageSurface::Transcript,
                            u64::from(msg.id),
                            false,
                            &["minga-agent-user-text"],
                            &cache,
                            &self.preview_popover,
                            &self.sink,
                        );
                        widget.update_property(&[gtk::accessible::Property::Label(&format!(
                            "You: {s}"
                        ))]);
                        return widget;
                    }
                }
                let lbl = gtk::Label::builder()
                    .label(s.as_ref())
                    .xalign(0.0)
                    .hexpand(true)
                    .wrap(true)
                    .wrap_mode(gtk::pango::WrapMode::WordChar)
                    .selectable(true)
                    .css_classes(["minga-agent-user-text"])
                    .build();
                inline_code::apply_inline_code(&lbl, s.as_ref(), &self.roles.borrow());
                lbl.update_property(&[gtk::accessible::Property::Label(&format!("You: {s}"))]);
                lbl.upcast()
            }
            MessageBody::UserSentNow { text } => {
                let s = checked_text(text);
                let images_and_cache = self
                    .asset_cache
                    .borrow()
                    .as_ref()
                    .map(|(c, _)| c.clone())
                    .and_then(|cache| {
                        let images = cache
                            .message_images(MessageImageSurface::Transcript, u64::from(msg.id));
                        (!images.is_empty()).then_some((images, cache))
                    });
                build_sent_now_box(
                    &s,
                    &self.roles.borrow(),
                    u64::from(msg.id),
                    images_and_cache
                        .as_ref()
                        .map(|(imgs, c)| (imgs.as_slice(), c)),
                    &self.preview_popover,
                    &self.sink,
                )
                .upcast()
            }
            MessageBody::Assistant { text } => {
                let s = checked_text(text);
                let lbl = gtk::Label::builder()
                    .label(s.as_ref())
                    .xalign(0.0)
                    .hexpand(true)
                    .wrap(true)
                    .wrap_mode(gtk::pango::WrapMode::WordChar)
                    .selectable(true)
                    .css_classes(["minga-agent-prose"])
                    .build();
                lbl.upcast()
            }
            MessageBody::StyledAssistant { lines } => markdown::render_styled_lines_with_softening(
                lines,
                metrics::TypeStep::Title,
                false,
                true,
                true,
                Some(
                    self.roles
                        .borrow()
                        .get(minga_model::design_tokens::ColorRole::SurfaceBar),
                ),
            )
            .upcast(),
            MessageBody::AssistantMarkdown { blocks } => {
                let code_ctx = markdown::CodeBlockContext {
                    epoch: self.last_epoch.get(),
                    entry_id: msg.id,
                    actions_enabled,
                    apply_enabled: self.apply_enabled.get(),
                    sink: self.sink.clone(),
                    pending_copy_btn: Some(Rc::clone(&self.pending_copy_btn)),
                };
                markdown::render_markdown_blocks_with_actions(
                    blocks,
                    Some(
                        self.roles
                            .borrow()
                            .get(minga_model::design_tokens::ColorRole::SurfaceBar),
                    ),
                    Some(&code_ctx),
                )
                .upcast()
            }
            MessageBody::ApprovalToolCall(card) => {
                if let Some(hook) = self.approval_details_hook.borrow().as_ref() {
                    hook(msg.id, card, details, actions_enabled, &self.sink)
                } else if let Some(hook) = self.approval_hook.borrow().as_ref() {
                    hook(msg.id, card, actions_enabled, &self.sink)
                } else {
                    render_approval_fallback(msg.id, card, actions_enabled, &self.sink).upcast()
                }
            }
            MessageBody::System { level, text } => {
                let recovery = self
                    .send_error_recovery
                    .borrow()
                    .as_ref()
                    .filter(|r| *level == SystemLevel::Error && r.message_id == msg.id)
                    .cloned();
                build_system_message(
                    *level,
                    &checked_text(text),
                    actions_enabled,
                    &self.sink,
                    self.scratch_move_focus_return.borrow().clone(),
                    recovery.as_ref(),
                )
                .upcast()
            }
            MessageBody::Usage(_) => gtk::Box::new(gtk::Orientation::Vertical, 0).upcast(),
            other => {
                if let Some(parts) = extract_tool_parts(other) {
                    let default_meta = ToolStepMeta::default();
                    let meta = step_meta.unwrap_or(&default_meta);
                    render_tool_card_in_rail_with_meta(
                        msg.id,
                        &parts,
                        actions_enabled,
                        false,
                        meta,
                        &self.sink,
                    )
                    .upcast()
                } else {
                    gtk::Box::new(gtk::Orientation::Vertical, 0).upcast()
                }
            }
        }
    }

    pub fn clear(&self) {
        self.preview_popover.dismiss();
        *self.last_transcript.borrow_mut() = None;
        self.rail_states.borrow_mut().clear();
        self.rail_scroll_states.borrow_mut().clear();
        self.last_rail_toggle_gen.set(None);
        self.last_scroll_gen.set(None);
        self.cancel_pending_anchor_report();
        self.last_reported_anchor.set(None);
        self.focus_state.set(TranscriptFocusState::default());
        self.last_scrolled_focus
            .set(TranscriptFocusState::default());
        self.pre_focus_scroll_y.set(None);
        *self.active_user.borrow_mut() = None;
        self.sticky_wrap.set_visible(false);
        let mut rendered = self.rendered_turns.borrow_mut();
        for turn in rendered.drain(..) {
            self.list_box.remove(&turn.wrapper);
        }
        self.earlier_btn.set_visible(false);
        let mut state = self.follow.borrow_mut();
        state.following = true;
        state.last_geometry = None;
        state.row_count = 0;
        if let Some(tick) = state.scroll_anim_tick.take() {
            tick.remove();
        }
        drop(state);
        self.update_follow_pill(false);
    }

    pub fn turn_count(&self) -> usize {
        self.rendered_turns.borrow().len()
    }

    pub fn list_box(&self) -> &gtk::Box {
        &self.list_box
    }

    /// Returns the live, visible, sensitive scratch-folder `Move to Project…` button when present.
    pub fn scratch_move_button(&self) -> Option<gtk::Button> {
        if !self.root.is_visible() {
            return None;
        }
        find_descendant_with_class(self.list_box.upcast_ref(), "minga-agent-scratch-move-btn")
            .and_then(|w| w.downcast::<gtk::Button>().ok())
            .filter(|b| b.is_visible() && b.is_sensitive())
    }

    /// Returns the live, visible, sensitive send-error recovery button when present.
    pub fn error_recovery_button(&self) -> Option<gtk::Button> {
        if !self.root.is_visible() {
            return None;
        }
        find_descendant_with_class(self.list_box.upcast_ref(), "minga-agent-error-recovery-btn")
            .and_then(|w| w.downcast::<gtk::Button>().ok())
            .filter(|b| b.is_visible() && b.is_sensitive())
    }
}

impl Drop for TranscriptView {
    fn drop(&mut self) {
        if let Some((cache, id)) = self.asset_cache.borrow_mut().take() {
            cache.disconnect_changed(id);
        }
    }
}

fn set_css_class(widget: &impl IsA<gtk::Widget>, class: &str, active: bool) {
    if active {
        if !widget.has_css_class(class) {
            widget.add_css_class(class);
        }
    } else if widget.has_css_class(class) {
        widget.remove_css_class(class);
    }
}

fn find_descendant_with_class(root: &gtk::Widget, class: &str) -> Option<gtk::Widget> {
    if root.has_css_class(class) {
        return Some(root.clone());
    }
    let mut child = root.first_child();
    while let Some(c) = child {
        if let Some(found) = find_descendant_with_class(&c, class) {
            return Some(found);
        }
        child = c.next_sibling();
    }
    None
}

fn collect_descendants_with_class(root: &gtk::Widget, class: &str, out: &mut Vec<gtk::Widget>) {
    if root.has_css_class(class) {
        out.push(root.clone());
    }
    let mut child = root.first_child();
    while let Some(c) = child {
        collect_descendants_with_class(&c, class, out);
        child = c.next_sibling();
    }
}

fn count_fenced_code_blocks(text: &str) -> usize {
    let mut count = 0usize;
    let mut open = false;
    for line in text.split('\n') {
        if line.trim_start().starts_with("```") {
            if open {
                open = false;
            } else {
                open = true;
                count += 1;
            }
        }
    }
    count
}

fn count_code_blocks_in_body(body: &MessageBody) -> usize {
    match body {
        MessageBody::AssistantMarkdown { blocks } => blocks
            .iter()
            .filter(|b| {
                matches!(
                    b.content,
                    minga_wire::hand::agent_conversation::MarkdownContent::CodeBlock { .. }
                )
            })
            .count(),
        MessageBody::Assistant { text } => count_fenced_code_blocks(&checked_text(text)),
        _ => 0,
    }
}

fn message_has_code_blocks(body: &MessageBody) -> bool {
    count_code_blocks_in_body(body) > 0
}

fn find_rail_toggle_button(root: &gtk::Widget) -> Option<gtk::Button> {
    if let Ok(btn) = root.clone().downcast::<gtk::Button>()
        && btn.has_css_class("minga-agent-rail-toggle-btn")
    {
        return Some(btn);
    }
    let mut child = root.first_child();
    while let Some(c) = child {
        if let Some(found) = find_rail_toggle_button(&c) {
            return Some(found);
        }
        child = c.next_sibling();
    }
    None
}

fn sticky_prompt_preview(text: &str) -> &str {
    text.lines()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .unwrap_or(text)
}

fn build_milestone_group(labels: &[String]) -> gtk::Box {
    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::MD as i32)
        .hexpand(true)
        .valign(gtk::Align::Center)
        .css_classes(["minga-agent-milestone-row"])
        .build();

    let left_rule = gtk::Box::builder()
        .width_request(metrics::spacing::LG as i32)
        .hexpand(true)
        .valign(gtk::Align::Center)
        .css_classes(["minga-agent-milestone-rule"])
        .build();
    row.append(&left_rule);

    let text = labels.join(" \u{00b7} ");
    let lbl = gtk::Label::builder()
        .label(&text)
        .justify(gtk::Justification::Center)
        .wrap(true)
        .wrap_mode(gtk::pango::WrapMode::WordChar)
        .selectable(true)
        .css_classes(["minga-text-small", "minga-muted"])
        .build();
    row.append(&lbl);

    let right_rule = gtk::Box::builder()
        .width_request(metrics::spacing::LG as i32)
        .hexpand(true)
        .valign(gtk::Align::Center)
        .css_classes(["minga-agent-milestone-rule"])
        .build();
    row.append(&right_rule);

    row
}

fn build_time_divider(occurred_at_unix_ms: u64, reference_now_unix_ms: Option<u64>) -> gtk::Box {
    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::MD as i32)
        .hexpand(true)
        .valign(gtk::Align::Center)
        .css_classes(["minga-agent-time-divider"])
        .build();

    let left_rule = gtk::Box::builder()
        .width_request(metrics::spacing::LG as i32)
        .hexpand(true)
        .valign(gtk::Align::Center)
        .css_classes(["minga-agent-milestone-rule"])
        .build();
    row.append(&left_rule);

    let now_ms = reference_now_unix_ms.unwrap_or_else(current_unix_ms);
    let text = format_relative_time_label(occurred_at_unix_ms, now_ms).unwrap_or_default();
    let lbl = gtk::Label::builder()
        .label(&text)
        .single_line_mode(true)
        .css_classes(["minga-agent-time-divider-label"])
        .build();
    row.append(&lbl);

    let right_rule = gtk::Box::builder()
        .width_request(metrics::spacing::LG as i32)
        .hexpand(true)
        .valign(gtk::Align::Center)
        .css_classes(["minga-agent-milestone-rule"])
        .build();
    row.append(&right_rule);

    if should_schedule_divider_refresh(
        STORYBOARD_MODE.load(Ordering::Relaxed),
        reference_now_unix_ms,
    ) {
        let weak_lbl = lbl.downgrade();
        glib::timeout_add_seconds_local(60, move || {
            let Some(lbl) = weak_lbl.upgrade() else {
                return glib::ControlFlow::Break;
            };
            if let Some(updated) =
                format_relative_time_label(occurred_at_unix_ms, current_unix_ms())
            {
                lbl.set_label(&updated);
            }
            glib::ControlFlow::Continue
        });
    }

    row
}

fn build_reply_footer_widget(
    footer: &ReplyFooter,
    review_key: &str,
    pane_target: Option<(u16, u64)>,
    actions_enabled: bool,
    sink: &IntentSink,
) -> gtk::Box {
    let chip = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::XS as i32)
        .halign(gtk::Align::Start)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Group)
        .css_classes(["minga-agent-reply-footer"])
        .build();

    match footer {
        ReplyFooter::Waiting { label } => {
            chip.add_css_class("minga-agent-reply-footer-waiting");
            let mark = build_state_mark(SpineState::NeedsYou, MARK_SIZE_PX);
            mark.set_accessible_role(gtk::AccessibleRole::Presentation);
            chip.append(&mark);
            let lbl = gtk::Label::builder()
                .label(label)
                .single_line_mode(true)
                .ellipsize(gtk::pango::EllipsizeMode::End)
                .css_classes(["minga-agent-reply-footer-label"])
                .build();
            chip.append(&lbl);
            chip.update_property(&[gtk::accessible::Property::Label(label)]);
        }
        ReplyFooter::Changed { label, duration } => {
            let summary_lbl = gtk::Label::builder()
                .label(label)
                .single_line_mode(true)
                .ellipsize(gtk::pango::EllipsizeMode::End)
                .valign(gtk::Align::Center)
                .css_classes(["minga-agent-reply-footer-label"])
                .build();
            chip.append(&summary_lbl);

            let sep1 = gtk::Label::builder()
                .label("\u{00b7}")
                .single_line_mode(true)
                .valign(gtk::Align::Center)
                .accessible_role(gtk::AccessibleRole::Presentation)
                .css_classes(["minga-agent-reply-footer-sep"])
                .build();
            chip.append(&sep1);

            let btn_content = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .valign(gtk::Align::Center)
                .build();
            if !review_key.is_empty() {
                let key_lbl = gtk::Label::builder()
                    .label(review_key)
                    .single_line_mode(true)
                    .valign(gtk::Align::Center)
                    .css_classes(["minga-agent-reply-review-key", "monospace"])
                    .build();
                btn_content.append(&key_lbl);
            }
            let review_lbl = gtk::Label::builder()
                .label("review")
                .single_line_mode(true)
                .valign(gtk::Align::Center)
                .css_classes(["minga-agent-reply-review-word"])
                .build();
            btn_content.append(&review_lbl);

            let review_btn = gtk::Button::builder()
                .child(&btn_content)
                .valign(gtk::Align::Center)
                .focus_on_click(false)
                .can_focus(false)
                .sensitive(actions_enabled && pane_target.is_some())
                .css_classes(["minga-agent-reply-review-btn"])
                .build();
            review_btn.set_cursor_from_name(Some("pointer"));
            let a11y_btn = if review_key.is_empty() {
                "Review changes".to_string()
            } else {
                format!("Review changes ({review_key})")
            };
            review_btn.update_property(&[gtk::accessible::Property::Label(&a11y_btn)]);
            if !review_key.is_empty() {
                review_btn.set_tooltip_text(Some(review_key));
            }
            let sink_review = sink.clone();
            review_btn.connect_clicked(move |_| {
                if let Some((window_id, generation)) = pane_target {
                    sink_review.action(GuiAction::ExecuteCommand {
                        name: format!("task_review_open:{window_id}:{generation}").into_bytes(),
                    });
                }
            });
            chip.append(&review_btn);

            if !duration.is_empty() {
                let sep2 = gtk::Label::builder()
                    .label("\u{00b7}")
                    .single_line_mode(true)
                    .valign(gtk::Align::Center)
                    .accessible_role(gtk::AccessibleRole::Presentation)
                    .css_classes(["minga-agent-reply-footer-sep"])
                    .build();
                chip.append(&sep2);
                let dur_lbl = gtk::Label::builder()
                    .label(duration)
                    .single_line_mode(true)
                    .valign(gtk::Align::Center)
                    .css_classes(["minga-agent-reply-footer-duration", "monospace"])
                    .build();
                chip.append(&dur_lbl);
            }

            let chip_a11y = if duration.is_empty() {
                label.clone()
            } else {
                format!("{label}, {duration}")
            };
            chip.update_property(&[gtk::accessible::Property::Label(&chip_a11y)]);
        }
    }

    chip
}

fn build_sent_now_box(
    text: &str,
    roles: &RoleColors,
    message_id: u64,
    inline_images: Option<(&[MessageImageAttachment], &AssetCache)>,
    preview_popover: &Rc<image_preview::ImagePreviewPopover>,
    sink: &IntentSink,
) -> gtk::Box {
    let box_root = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::XS as i32)
        .hexpand(true)
        .margin_top(metrics::spacing::XS as i32)
        .margin_bottom(metrics::spacing::XS as i32)
        .css_classes(["minga-agent-sent-now"])
        .build();

    let header = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::SM as i32)
        .build();
    let you_lbl = gtk::Label::builder()
        .label("You")
        .css_classes(["minga-agent-sent-now-you"])
        .build();
    let spacer = gtk::Box::builder().hexpand(true).build();
    let badge_lbl = gtk::Label::builder()
        .label("\u{2191} sent now")
        .css_classes(["minga-agent-sent-now-badge"])
        .build();
    header.append(&you_lbl);
    header.append(&spacer);
    header.append(&badge_lbl);
    box_root.append(&header);

    if let Some((images, cache)) = inline_images {
        box_root.append(&image_preview::build_inline_message_widget(
            text,
            images,
            MessageImageSurface::Transcript,
            message_id,
            false,
            &["minga-agent-user-text"],
            cache,
            preview_popover,
            sink,
        ));
    } else {
        let body = gtk::Label::builder()
            .label(text)
            .xalign(0.0)
            .hexpand(true)
            .wrap(true)
            .wrap_mode(gtk::pango::WrapMode::WordChar)
            .selectable(true)
            .css_classes(["minga-agent-user-text"])
            .build();
        inline_code::apply_inline_code(&body, text, roles);
        box_root.append(&body);
    }

    box_root.update_property(&[gtk::accessible::Property::Label(&format!(
        "You, sent now: {text}"
    ))]);
    box_root
}

pub(super) fn build_brain_icon() -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(MARK_SIZE_PX)
        .content_height(MARK_SIZE_PX)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .build();
    area.set_draw_func(|widget, cr, width, height| {
        let rgba = widget.color();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let _ = cr.save();
        cr.scale(f64::from(width) / 16.0, f64::from(height) / 16.0);
        cr.set_line_width(1.4);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        // Minimal two-hemisphere brain silhouette inside 12x12 mark box.
        cr.arc(
            5.5,
            6.2,
            3.0,
            std::f64::consts::FRAC_PI_2,
            1.5 * std::f64::consts::PI,
        );
        cr.arc(
            6.0,
            10.0,
            2.2,
            std::f64::consts::PI * 0.85,
            std::f64::consts::FRAC_PI_2,
        );
        let _ = cr.stroke();
        cr.arc_negative(
            10.5,
            6.2,
            3.0,
            std::f64::consts::FRAC_PI_2,
            1.5 * std::f64::consts::PI,
        );
        cr.arc_negative(
            10.0,
            10.0,
            2.2,
            std::f64::consts::PI * 0.15,
            std::f64::consts::FRAC_PI_2,
        );
        let _ = cr.stroke();
        cr.move_to(8.0, 3.2);
        cr.line_to(8.0, 12.2);
        let _ = cr.stroke();
        let _ = cr.restore();
    });
    area
}

/// Exact copy from `MingaAgent.WorkingFolder.notice({:scratch, _})` so the notice exposes a direct Move to Project action.
pub const SCRATCH_FOLDER_NOTICE: &str =
    "Minga is working in a scratch folder. Move it to a project anytime with SPC m p.";

/// Returns whether `text` is the BEAM's scratch-folder notice.
pub fn is_scratch_folder_notice(text: &str) -> bool {
    text == SCRATCH_FOLDER_NOTICE
}

fn send_error_recovery_action_id(kind: AgentSendErrorRecoveryKind) -> Option<&'static [u8]> {
    match kind {
        AgentSendErrorRecoveryKind::None => None,
        AgentSendErrorRecoveryKind::Retry => Some(b"retry"),
        AgentSendErrorRecoveryKind::SignIn => Some(b"sign_in"),
        AgentSendErrorRecoveryKind::ChooseModel => Some(b"choose_model"),
        AgentSendErrorRecoveryKind::OpenMessages => Some(b"open_messages"),
    }
}

fn build_system_message(
    level: SystemLevel,
    text: &str,
    actions_enabled: bool,
    sink: &IntentSink,
    on_scratch_activate_focus_return: Option<Rc<dyn Fn()>>,
    error_recovery: Option<&GuiAgentChatSendErrorRecovery>,
) -> gtk::Box {
    let is_error = level == SystemLevel::Error;
    let info_row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::SM as i32)
        .hexpand(true)
        .build();

    let icon = build_system_icon(is_error);
    icon.set_valign(gtk::Align::Start);
    icon.set_margin_top(2);
    info_row.append(&icon);

    let lbl = gtk::Label::builder()
        .label(text)
        .xalign(0.0)
        .wrap(true)
        .wrap_mode(gtk::pango::WrapMode::WordChar)
        .selectable(true)
        .hexpand(true)
        .build();
    info_row.append(&lbl);

    if !is_error && is_scratch_folder_notice(text) {
        let wrap = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::XS as i32)
            .hexpand(true)
            .css_classes(["minga-agent-system"])
            .build();
        wrap.append(&info_row);

        let btn = gtk::Button::builder()
            .label("Move to Project…")
            .halign(gtk::Align::Start)
            .can_focus(true)
            .focus_on_click(false)
            .sensitive(actions_enabled)
            .tooltip_text("Move chat to project (SPC m p)")
            .css_classes(["minga-agent-earlier-btn", "minga-agent-scratch-move-btn"])
            .build();
        btn.set_cursor_from_name(Some("pointer"));
        btn.update_property(&[gtk::accessible::Property::Label("Move to Project")]);
        let sink = sink.clone();
        btn.connect_clicked(move |button| {
            sink.action(GuiAction::ExecuteCommand {
                name: b"agent_move_to_project".to_vec(),
            });
            if button.has_focus()
                && let Some(restore) = &on_scratch_activate_focus_return
            {
                restore();
            }
        });
        wrap.append(&btn);
        wrap
    } else if is_error && let Some(recovery) = error_recovery {
        let wrap = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .css_classes(["minga-agent-system-error"])
            .build();
        wrap.append(&info_row);

        let pending = recovery.pending != 0;
        let label = checked_text(&recovery.action_label);
        let action_id = send_error_recovery_action_id(recovery.kind);
        let actionable = actions_enabled && !pending && action_id.is_some();

        let btn = gtk::Button::builder()
            .halign(gtk::Align::Start)
            .can_focus(true)
            .focus_on_click(false)
            .sensitive(actionable)
            .css_classes(["minga-agent-error-recovery-btn"])
            .build();
        let inner = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .build();
        if pending {
            let spinner = gtk::Spinner::builder()
                .spinning(true)
                .width_request(12)
                .height_request(12)
                .build();
            inner.append(&spinner);
        }
        let text_label = gtk::Label::builder().label(label.as_ref()).build();
        inner.append(&text_label);
        btn.set_child(Some(&inner));
        if actionable {
            btn.set_cursor_from_name(Some("pointer"));
        }
        btn.update_property(&[gtk::accessible::Property::Label(label.as_ref())]);
        if let Some(action_bytes) = action_id {
            let sink = sink.clone();
            let offer = recovery.offer;
            let row_id = u64::from(recovery.message_id);
            let focus_return = on_scratch_activate_focus_return;
            btn.connect_clicked(move |button| {
                sink.action(GuiAction::SurfaceAction {
                    surface_id: SURFACE_AGENT_ERROR_RECOVERY,
                    offer,
                    action_id: action_bytes.to_vec(),
                    row_id,
                });
                if button.has_focus()
                    && let Some(restore) = &focus_return
                {
                    restore();
                }
            });
        }
        wrap.append(&btn);
        wrap
    } else {
        info_row.add_css_class(if is_error {
            "minga-agent-system-error"
        } else {
            "minga-agent-system"
        });
        info_row
    }
}

fn build_system_icon(is_error: bool) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(12)
        .content_height(12)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .build();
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
        cr.set_line_width(1.5);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        if is_error {
            cr.translate(8.0, 8.0);
            cr.rotate(std::f64::consts::FRAC_PI_4);
            cr.rectangle(-4.5, -4.5, 9.0, 9.0);
            let _ = cr.fill();
        } else {
            cr.arc(8.0, 8.0, 6.0, 0.0, std::f64::consts::TAU);
            let _ = cr.stroke();
            cr.move_to(8.0, 7.2);
            cr.line_to(8.0, 11.4);
            let _ = cr.stroke();
            cr.arc(8.0, 4.8, 0.75, 0.0, std::f64::consts::TAU);
            let _ = cr.fill();
        }
        let _ = cr.restore();
    });
    area
}

fn build_arrow_down_icon() -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(12)
        .content_height(12)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .build();
    area.set_draw_func(|widget, cr, width, height| {
        let rgba = widget.color();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let _ = cr.save();
        cr.scale(f64::from(width) / 16.0, f64::from(height) / 16.0);
        cr.set_line_width(1.6);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        cr.move_to(8.0, 2.5);
        cr.line_to(8.0, 13.0);
        cr.move_to(3.5, 8.8);
        cr.line_to(8.0, 13.2);
        cr.line_to(12.5, 8.8);
        let _ = cr.stroke();
        let _ = cr.restore();
    });
    area
}

fn build_subagent_step_row(
    window_id: u16,
    step: &SubagentPeekStep,
    msg: &TranscriptMessage,
    actions_enabled: bool,
    sink: &IntentSink,
) -> gtk::Widget {
    let role = extract_tool_parts(&msg.body)
        .filter(|parts| parts.header.name == b"task")
        .map(|parts| checked_text(&parts.header.summary))
        .unwrap_or_default();
    let label_text = checked_text(&step.label);
    let report_text = checked_text(&step.report);
    let mut details = report_text.split(" · ");
    let word = details.next().unwrap_or_default();
    let spine = SpineState::ALL
        .iter()
        .find(|state| state.token().word == word);
    let details = if spine.is_some() {
        details
    } else {
        report_text.split(" · ")
    };
    let mut progress = None;
    let mut exceptions = Vec::new();
    for detail in details {
        if detail.ends_with(" reports in") {
            progress = Some(detail);
        } else if detail.ends_with(" failed") || detail.ends_with(" stopped") {
            exceptions.push(detail);
        }
    }

    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::SM as i32)
        .hexpand(true)
        .css_classes(["minga-agent-started-row"])
        .build();

    let btn_content = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::SM as i32)
        .valign(gtk::Align::Center)
        .build();
    if !role.is_empty() {
        btn_content.append(
            &gtk::Label::builder()
                .label(role.as_ref())
                .css_classes(["minga-text-small", "minga-muted"])
                .build(),
        );
    }
    btn_content.append(
        &gtk::Label::builder()
            .label(label_text.as_ref())
            .xalign(0.0)
            .hexpand(true)
            .single_line_mode(true)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .css_classes(["minga-text-body"])
            .build(),
    );
    if let Some(progress) = progress {
        btn_content.append(
            &gtk::Label::builder()
                .label(progress)
                .single_line_mode(true)
                .ellipsize(gtk::pango::EllipsizeMode::End)
                .css_classes(["minga-text-small", "minga-muted"])
                .build(),
        );
    }
    if let Some(&spine) = spine {
        btn_content.append(&build_state_mark(spine, MARK_SIZE_PX));
        btn_content.append(
            &gtk::Label::builder()
                .label(word)
                .css_classes(["minga-text-small"])
                .build(),
        );
    }

    if !step.token.is_empty() {
        btn_content.append(&gtk::Image::from_icon_name("go-next-symbolic"));
    }
    let content = gtk::Box::new(
        gtk::Orientation::Vertical,
        metrics::spacing::HAIRLINE as i32,
    );
    content.append(&btn_content);
    if !exceptions.is_empty() {
        content.append(
            &gtk::Label::builder()
                .label(exceptions.join(" · "))
                .halign(gtk::Align::End)
                .css_classes(["minga-text-small", "minga-muted"])
                .build(),
        );
    }

    let accessible = [role.as_ref(), label_text.as_ref(), report_text.as_ref()]
        .into_iter()
        .filter(|text| !text.is_empty())
        .collect::<Vec<_>>()
        .join(", ");
    if step.token.is_empty() {
        content.set_tooltip_text(Some(&accessible));
        row.append(&content);
        return row.upcast();
    }

    let btn = gtk::Button::builder()
        .child(&content)
        .hexpand(true)
        .focus_on_click(false)
        .can_focus(false)
        .sensitive(actions_enabled)
        .css_classes(["minga-agent-started-btn"])
        .build();
    btn.set_cursor_from_name(Some("pointer"));
    btn.set_tooltip_text(Some(&format!("Inspect: {accessible}")));
    btn.update_property(&[gtk::accessible::Property::Label(&accessible)]);
    let target = step.token.clone();
    let sink_click = sink.clone();
    btn.connect_clicked(move |_| {
        sink_click.action(GuiAction::SubagentPeekAction(SubagentPeekAction::Started {
            window_id,
            target: target.clone(),
        }));
    });
    row.append(&btn);
    row.upcast()
}

/// Copies selected text from the currently focused transcript label onto `clipboard`, returning `true` when handled natively so `CmdCopy` stays reserved for the editor and composer.
pub fn copy_selected_transcript_text(
    transcripts: &[&Rc<TranscriptView>],
    focused: Option<&gtk::Widget>,
    clipboard: &gdk::Clipboard,
) -> bool {
    for transcript in transcripts {
        if let Some(text) = transcript.selected_text(focused) {
            clipboard.set_text(&text);
            return true;
        }
    }
    false
}

fn label_selected_text(lbl: &gtk::Label) -> Option<String> {
    let (start, end) = lbl.selection_bounds()?;
    let lo = start.min(end).max(0) as usize;
    let hi = start.max(end).max(0) as usize;
    if lo == hi {
        return None;
    }
    let text: String = lbl.text().chars().skip(lo).take(hi - lo).collect();
    (!text.is_empty()).then_some(text)
}

#[cfg(test)]
mod tests {
    use minga_model::{Frame, FrameEnd, Model};
    use minga_reference::build::theme;
    use minga_reference::frame::Frame as ReferenceFrame;
    use minga_wire::Command;
    use minga_wire::hand::agent_conversation::{
        AutoApproval, PreviewKind, ToolCall, ToolCallFooter, ToolCallHeader, ToolStatus,
        Transcript, TranscriptUpdate,
    };

    use super::*;

    fn geo(
        offset_y: f64,
        visible_height: f64,
        content_height: f64,
        row_count: usize,
    ) -> ScrollGeometry {
        ScrollGeometry {
            offset_y,
            visible_height,
            content_height,
            row_count,
        }
    }

    #[test]
    fn follow_decision_holds_on_upward_scroll_and_resumes_at_bottom() {
        // Streaming growth keeps following.
        let a = geo(100.0, 400.0, 500.0, 2);
        let b = geo(100.0, 400.0, 620.0, 2);
        assert_eq!(
            decide_follow(true, true, a, b),
            FollowDecision::Following { catch_up: true }
        );

        // Upward scroll by >= 1 px outside BOTTOM_SLACK pauses follow.
        let c = geo(340.0, 400.0, 800.0, 3);
        let d = geo(339.0, 400.0, 800.0, 3);
        assert_eq!(decide_follow(true, true, c, d), FollowDecision::Holding);

        // Expanding a tool while idle holds position.
        let e = geo(100.0, 400.0, 600.0, 3);
        let f = geo(100.0, 400.0, 720.0, 3);
        assert_eq!(decide_follow(true, false, e, f), FollowDecision::Holding);

        // Scrolling back within BOTTOM_SLACK resumes follow.
        let g = geo(360.0, 400.0, 800.0, 3);
        assert_eq!(
            decide_follow(false, true, d, g),
            FollowDecision::Following { catch_up: false }
        );
    }

    fn make_tool(id: u32, name: &[u8], status: ToolStatus) -> TranscriptMessage {
        TranscriptMessage {
            id,
            body: MessageBody::ToolCall(ToolCall {
                header: ToolCallHeader {
                    status,
                    error: status == ToolStatus::Error,
                    collapsed: true,
                    duration_ms: 120,
                    name: name.to_vec(),
                    summary: Vec::new(),
                    state: 6,
                    step: format!("Step {id}").into_bytes(),
                },
                result: Vec::new(),
                footer: ToolCallFooter {
                    auto_approved: AutoApproval::No,
                    preview_kind: PreviewKind::Args,
                    preview_lines: Vec::new(),
                },
            }),
        }
    }

    #[test]
    fn segment_transcript_builds_activity_rails_milestones_and_working_tail() {
        let mut model = Model::new();
        let messages = vec![
            TranscriptMessage {
                id: 1,
                body: MessageBody::User {
                    text: b"first".to_vec(),
                },
            },
            TranscriptMessage {
                id: 2,
                body: MessageBody::Assistant {
                    text: b"answer".to_vec(),
                },
            },
            make_tool(3, b"read_file", ToolStatus::Complete),
            make_tool(4, b"grep", ToolStatus::Complete),
            make_tool(5, b"bash", ToolStatus::Complete),
            TranscriptMessage {
                id: 6,
                body: MessageBody::System {
                    level: SystemLevel::Info,
                    text: "\u{2500}\u{2500} Switched to claude-sonnet-4-6 \u{2500}\u{2500}"
                        .as_bytes()
                        .to_vec(),
                },
            },
            TranscriptMessage {
                id: 7,
                body: MessageBody::System {
                    level: SystemLevel::Info,
                    text: b"Model changed cleanly".to_vec(),
                },
            },
            TranscriptMessage {
                id: 8,
                body: MessageBody::User {
                    text: b"second".to_vec(),
                },
            },
        ];
        let rf = ReferenceFrame::committed(
            1,
            1,
            0,
            vec![
                theme(1),
                Command::GuiAgentTranscript(Transcript {
                    epoch: 1,
                    truncated: false,
                    update: TranscriptUpdate::FullReplace,
                    messages,
                }),
            ],
        );
        let minga_reference::FrameEnd::Commit(commit) = rf.end() else {
            unreachable!()
        };
        model.apply(&Frame {
            begin: rf.begin(),
            commands: rf.commands(),
            end: FrameEnd::Commit(commit),
        });

        let seg = segment_transcript(
            model.committed().conversation().transcript().messages(),
            &HashSet::new(),
            true,
        );
        assert_eq!(seg.active_user_id, Some(8));
        assert_eq!(seg.active_user_text.as_deref(), Some("second"));
        assert_eq!(seg.turns.len(), 5);
        assert_eq!(seg.turns[0].speaker, Speaker::You);
        assert_eq!(seg.turns[0].top_gap, 0);
        assert_eq!(seg.turns[1].speaker, Speaker::Minga);
        assert_eq!(seg.turns[1].top_gap, metrics::spacing::MD as i32);
        assert_eq!(seg.turns[1].items.len(), 2); // assistant, ActivityRail(read+grep+bash)
        assert!(matches!(
            &seg.turns[1].items[1],
            DisplayItem::ActivityRail { id: 3, entries, is_active_phase: false, followed_by_prose: false }
                if entries.len() == 3
        ));
        assert_eq!(seg.turns[2].speaker, Speaker::System);
        assert!(matches!(
            &seg.turns[2].items[0],
            DisplayItem::MilestoneGroup { first_id: 6, entry_ids, labels }
                if entry_ids == &[6, 7]
                    && labels == &["Switched to claude-sonnet-4-6".to_string(), "Model changed cleanly".to_string()]
        ));
        assert_eq!(seg.turns[3].speaker, Speaker::You);
        assert_eq!(seg.turns[3].top_gap, metrics::spacing::SECTION as i32);
        assert_eq!(seg.turns[4].speaker, Speaker::Minga);
        assert!(matches!(
            seg.turns[4].items.as_slice(),
            [DisplayItem::WorkingPlaceholder]
        ));
    }

    #[test]
    fn absent_kickoff_does_not_hide_the_first_follow_up() {
        let messages = [Arc::new(TranscriptMessage {
            id: 1,
            body: MessageBody::User {
                text: b"Inspect one more file".to_vec(),
            },
        })];
        let shown = segment_transcript_layout(
            &messages,
            &[],
            &HashSet::new(),
            false,
            Some(b"Review the original task"),
        );
        assert_eq!(shown.active_user_id, Some(1));
        assert_eq!(shown.turns[0].speaker, Speaker::You);
    }

    #[test]
    fn segment_transcript_excludes_peek_steps_and_keeps_long_or_error_system_unboxed() {
        let mut long_text = "x".repeat(metrics::conversation::MILESTONE_MAX_LENGTH + 5);
        long_text.push('!');
        let msgs: Vec<Arc<TranscriptMessage>> = vec![
            Arc::new(make_tool(42, b"subagent", ToolStatus::Running)),
            Arc::new(TranscriptMessage {
                id: 43,
                body: MessageBody::System {
                    level: SystemLevel::Info,
                    text: long_text.into_bytes(),
                },
            }),
            Arc::new(TranscriptMessage {
                id: 44,
                body: MessageBody::System {
                    level: SystemLevel::Error,
                    text: b"Boom".to_vec(),
                },
            }),
        ];
        let peek_ids = HashSet::from([42]);
        let seg = segment_transcript(msgs.iter(), &peek_ids, false);
        assert_eq!(seg.turns.len(), 3);
        assert!(matches!(
            seg.turns[0].items.as_slice(),
            [DisplayItem::Single { msg, .. }] if msg.id == 42
        ));
        assert_eq!(seg.turns[1].speaker, Speaker::System);
        assert!(matches!(
            seg.turns[1].items.as_slice(),
            [DisplayItem::Single { msg, .. }] if msg.id == 43
        ));
        assert_eq!(seg.turns[2].speaker, Speaker::System);
        assert!(matches!(
            seg.turns[2].items.as_slice(),
            [DisplayItem::Single { msg, .. }] if msg.id == 44
        ));
    }

    #[test]
    fn scratch_folder_notice_matches_exact_copy_and_exceeds_milestone_cap() {
        assert!(is_scratch_folder_notice(SCRATCH_FOLDER_NOTICE));
        assert!(
            SCRATCH_FOLDER_NOTICE.chars().count() > metrics::conversation::MILESTONE_MAX_LENGTH
        );
        assert!(!is_scratch_folder_notice(
            "Minga is working in ~/notes. No project was detected there."
        ));
        assert!(!is_scratch_folder_notice("Session started"));
    }

    #[test]
    fn short_milestone_label_strips_dashes_and_rejects_errors_and_multiline() {
        assert_eq!(
            short_milestone_label("  ── Done editing ──  ", false).as_deref(),
            Some("Done editing")
        );
        assert_eq!(short_milestone_label("Oops", true), None);
        assert_eq!(short_milestone_label("line1\nline2", false), None);
        assert_eq!(short_milestone_label("──  ──", false), None);
    }

    #[test]
    fn segment_transcript_keeps_consecutive_ungrouped_reads_in_order_without_regrouping() {
        let msgs: Vec<Arc<TranscriptMessage>> = vec![
            Arc::new(make_tool(10, b"read_file", ToolStatus::Complete)),
            Arc::new(make_tool(11, b"read_file", ToolStatus::Complete)),
            Arc::new(make_tool(12, b"read_file", ToolStatus::Complete)),
        ];
        let seg = segment_transcript(msgs.iter(), &HashSet::new(), false);
        assert_eq!(seg.turns.len(), 1);
        assert_eq!(seg.turns[0].items.len(), 1);
        let DisplayItem::ActivityRail { entries, .. } = &seg.turns[0].items[0] else {
            panic!("expected ActivityRail");
        };
        let ids: Vec<u32> = entries.iter().map(|e| e.id).collect();
        assert_eq!(ids, vec![10, 11, 12]);
    }

    #[test]
    fn last_lines_and_reported_cost_match_macos() {
        assert_eq!(last_lines("a\n\nb\nc\nd\n", 3), "b\nc\nd");
        assert_eq!(reported_cost(45000), "$0.045");
        assert_eq!(reported_cost(1_200_000), "$1.20");
    }

    #[test]
    fn time_gap_rules_and_formatting_match_macos() {
        let base: u64 = 1_766_260_800_000;
        let fifteen_min = 15 * 60 * 1_000;

        assert!(!should_insert_time_divider_with_days(
            base,
            base + fifteen_min,
            (2026, 12, 20),
            (2026, 12, 20),
        ));
        assert!(should_insert_time_divider_with_days(
            base,
            base + fifteen_min + 1,
            (2026, 12, 20),
            (2026, 12, 20),
        ));
        assert!(should_insert_time_divider_with_days(
            base,
            base + 60_000,
            (2026, 12, 20),
            (2026, 12, 21),
        ));
        assert!(!should_insert_time_divider_with_days(
            0,
            base,
            (1970, 1, 1),
            (2026, 12, 20),
        ));
        assert!(!should_insert_time_divider_with_days(
            base,
            0,
            (2026, 12, 20),
            (1970, 1, 1),
        ));
        assert!(!should_insert_time_divider_with_days(
            base + 60_000,
            base,
            (2026, 12, 21),
            (2026, 12, 20),
        ));

        assert_eq!(
            format_relative_time_parts(30, true, false, "4:12 PM", "Dec 18"),
            "Just now"
        );
        assert_eq!(
            format_relative_time_parts(18 * 60, true, false, "4:12 PM", "Dec 18"),
            "18m ago"
        );
        assert_eq!(
            format_relative_time_parts(2 * 3_600, true, false, "4:12 PM", "Dec 18"),
            "2h ago"
        );
        assert_eq!(
            format_relative_time_parts(10 * 3_600, false, true, "4:12 PM", "Dec 18"),
            "Yesterday, 4:12 PM"
        );
        assert_eq!(
            format_relative_time_parts(72 * 3_600, false, false, "4:12 PM", "Dec 18"),
            "Dec 18"
        );

        assert_eq!(format_token_count(571_654), "571,654");
        assert_eq!(format_token_count(2_458), "2,458");
        assert_eq!(format_hover_metadata(0, None), None);
        let usage = Usage {
            input: 571_654,
            output: 2_458,
            cache_read: 0,
            cache_write: 0,
            cost_micros: 45_000,
        };
        let meta = format_hover_metadata(0, Some(usage)).expect("usage metadata");
        assert_eq!(meta, "\u{2191} 571,654 \u{2193} 2,458 \u{00b7} $0.045");
        assert_eq!(format_hover_metadata_for_turn(0, 0, None), None);
        assert_eq!(
            format_hover_metadata_for_turn(3, 0, None),
            Some("Turn 3".to_string())
        );
        let with_time = format_hover_metadata_for_turn(2, 1_766_260_800_000, None)
            .expect("turn and timestamp metadata");
        assert!(with_time.starts_with("Turn 2 \u{00b7} "));
        let focus_line = format_focus_metadata_line_for_turn(4, 0, None, &["Y copy", "i compose"]);
        assert_eq!(focus_line, "Turn 4 \u{00b7} Y copy \u{00b7} i compose");
    }

    #[test]
    fn segment_transcript_carries_turn_number_on_user_prompts_only() {
        let user_one = Arc::new(TranscriptMessage {
            id: 1,
            body: MessageBody::User {
                text: b"first".to_vec(),
            },
        });
        let sent_now = Arc::new(TranscriptMessage {
            id: 2,
            body: MessageBody::UserSentNow {
                text: b"queued".to_vec(),
            },
        });
        let reply = Arc::new(TranscriptMessage {
            id: 3,
            body: MessageBody::Assistant {
                text: b"done".to_vec(),
            },
        });
        let user_two = Arc::new(TranscriptMessage {
            id: 4,
            body: MessageBody::User {
                text: b"second".to_vec(),
            },
        });
        let details = vec![
            Some(Arc::new(AgentTranscriptEntryDetails {
                id: 1,
                turn_number: 1,
                ..AgentTranscriptEntryDetails::default()
            })),
            Some(Arc::new(AgentTranscriptEntryDetails {
                id: 2,
                turn_number: 99,
                ..AgentTranscriptEntryDetails::default()
            })),
            Some(Arc::new(AgentTranscriptEntryDetails {
                id: 3,
                turn_number: 88,
                ..AgentTranscriptEntryDetails::default()
            })),
            Some(Arc::new(AgentTranscriptEntryDetails {
                id: 4,
                turn_number: 2,
                ..AgentTranscriptEntryDetails::default()
            })),
        ];
        let result = segment_transcript_with_details(
            [&user_one, &sent_now, &reply, &user_two],
            &details,
            &HashSet::new(),
            false,
        );
        let turns = result.turns;
        assert_eq!(turns.len(), 3);
        assert_eq!(turns[0].speaker, Speaker::You);
        assert_eq!(turns[0].turn_number, 1);
        assert_eq!(turns[1].speaker, Speaker::Minga);
        assert_eq!(turns[1].turn_number, 0);
        assert_eq!(turns[2].speaker, Speaker::You);
        assert_eq!(turns[2].turn_number, 2);
    }

    #[test]
    fn segment_transcript_folds_usage_into_closing_minga_turn_and_adds_gap_dividers() {
        let base: u64 = 1_766_260_800_000;
        let msg_u1 = Arc::new(TranscriptMessage {
            id: 1,
            body: MessageBody::User {
                text: b"hi".to_vec(),
            },
        });
        let msg_a1 = Arc::new(TranscriptMessage {
            id: 2,
            body: MessageBody::Assistant {
                text: b"hello".to_vec(),
            },
        });
        let usage = Usage {
            input: 100,
            output: 25,
            cache_read: 0,
            cache_write: 0,
            cost_micros: 12_000,
        };
        let msg_usage = Arc::new(TranscriptMessage {
            id: 3,
            body: MessageBody::Usage(usage),
        });
        let msg_u2 = Arc::new(TranscriptMessage {
            id: 4,
            body: MessageBody::User {
                text: b"back later".to_vec(),
            },
        });
        let detail_with_ts = |ms: u64| {
            Some(Arc::new(AgentTranscriptEntryDetails {
                occurred_at_unix_ms: ms,
                ..AgentTranscriptEntryDetails::default()
            }))
        };
        let msgs = [msg_u1, msg_a1, msg_usage, msg_u2];
        let details = vec![
            detail_with_ts(base),
            detail_with_ts(base + 5_000),
            None,
            detail_with_ts(base + 18 * 60 * 1_000),
        ];
        let seg = segment_transcript_with_details(msgs.iter(), &details, &HashSet::new(), false);
        assert_eq!(seg.turns.len(), 4);
        assert_eq!(seg.turns[0].speaker, Speaker::You);
        assert_eq!(seg.turns[1].speaker, Speaker::Minga);
        assert_eq!(seg.turns[1].usage, Some(usage));
        assert_eq!(seg.turns[1].items.len(), 1);
        assert_eq!(seg.turns[2].speaker, Speaker::System);
        assert!(matches!(
            seg.turns[2].items.as_slice(),
            [DisplayItem::TimeDivider { anchor_id: 4, occurred_at_unix_ms }]
                if *occurred_at_unix_ms == base + 18 * 60 * 1_000
        ));
        assert_eq!(seg.turns[3].speaker, Speaker::You);
    }

    #[test]
    fn divider_refresh_ignores_reduce_motion_and_respects_storyboard_or_clock() {
        assert!(should_schedule_divider_refresh(false, None));
        assert!(!should_schedule_divider_refresh(true, None));
        assert!(!should_schedule_divider_refresh(false, Some(1_000)));
        assert!(!should_schedule_divider_refresh(true, Some(1_000)));
    }

    #[test]
    fn rail_toggle_baseline_and_focus_metadata_formatting() {
        let mut baseline = None;
        // First observed value only establishes the baseline and never toggles.
        assert_eq!(next_rail_toggle_target(&mut baseline, 3, 17), None);
        assert_eq!(baseline, Some(3));
        // Repeated or lower generation never toggles.
        assert_eq!(next_rail_toggle_target(&mut baseline, 3, 17), None);
        assert_eq!(next_rail_toggle_target(&mut baseline, 2, 17), None);
        // Strictly increasing generation toggles non-zero target rail.
        assert_eq!(next_rail_toggle_target(&mut baseline, 4, 17), Some(17));
        assert_eq!(baseline, Some(4));
        // Zero entry id advances baseline without toggling.
        assert_eq!(next_rail_toggle_target(&mut baseline, 5, 0), None);
        assert_eq!(baseline, Some(5));

        assert_eq!(rail_focus_hint_text(true), "\u{21a9} / za expand");
        assert_eq!(rail_focus_hint_text(false), "\u{21a9} / za fold");

        let usage = Usage {
            input: 1200,
            output: 345,
            cache_read: 0,
            cache_write: 0,
            cost_micros: 0,
        };
        let line = format_focus_metadata_line(0, Some(usage), &["Y copy", "i compose"]);
        assert_eq!(
            line,
            "\u{2191} 1,200 \u{2193} 345 \u{00b7} Y copy \u{00b7} i compose"
        );
    }

    #[test]
    fn count_fenced_code_blocks_handles_adjacent_blocks() {
        let text = "```elixir\n:one\n```\n```elixir\n:two\n```";
        assert_eq!(count_fenced_code_blocks(text), 2);
        assert_eq!(count_fenced_code_blocks("plain reply"), 0);
    }

    #[test]
    fn scroll_command_baseline_coalescing_and_reset() {
        let mut baseline = None;
        // First observed value establishes baseline without scrolling.
        assert_eq!(next_scroll_command(&mut baseline, 4, 1), None);
        assert_eq!(baseline, Some(4));
        // Equal or lower generation does not execute.
        assert_eq!(next_scroll_command(&mut baseline, 4, 1), None);
        assert_eq!(next_scroll_command(&mut baseline, 3, 2), None);
        // Coalesced jump (gen + 2) executes the latest command once and advances baseline.
        assert_eq!(
            next_scroll_command(&mut baseline, 6, 3),
            Some(ScrollCommand::Bottom)
        );
        assert_eq!(baseline, Some(6));
        assert_eq!(next_scroll_command(&mut baseline, 6, 3), None);
        // Unknown or none command byte advances baseline without executing.
        assert_eq!(next_scroll_command(&mut baseline, 7, 0), None);
        assert_eq!(baseline, Some(7));
        assert_eq!(next_scroll_command(&mut baseline, 8, 99), None);
        assert_eq!(baseline, Some(8));
        // Resetting baseline on epoch change makes the next observation a baseline again.
        baseline = None;
        assert_eq!(next_scroll_command(&mut baseline, 20, 4), None);
        assert_eq!(baseline, Some(20));
        assert_eq!(
            next_scroll_command(&mut baseline, 21, 4),
            Some(ScrollCommand::Top)
        );
    }

    #[test]
    fn select_center_navigable_item_prefers_code_block_over_reply_and_handles_gaps() {
        let items = [
            NavigableItemBounds {
                entry_id: 1,
                block_index: -1,
                top_y: 0.0,
                bottom_y: 80.0,
            },
            NavigableItemBounds {
                entry_id: 2,
                block_index: -1,
                top_y: 120.0,
                bottom_y: 520.0,
            },
            NavigableItemBounds {
                entry_id: 2,
                block_index: 0,
                top_y: 180.0,
                bottom_y: 260.0,
            },
            NavigableItemBounds {
                entry_id: 2,
                block_index: 1,
                top_y: 340.0,
                bottom_y: 440.0,
            },
        ];
        // Center at 220 intersects both reply 2 and code block 0; prefer code block 0.
        assert_eq!(
            select_center_navigable_item(&items, 120.0, 200.0),
            Some((2, 0))
        );
        // Center at 300 intersects only reply 2 (between code blocks).
        assert_eq!(
            select_center_navigable_item(&items, 200.0, 200.0),
            Some((2, -1))
        );
        // Center at 100 lands in gap between entry 1 (max 80) and entry 2 (min 120); tie prefers nearest.
        assert_eq!(
            select_center_navigable_item(&items, 0.0, 190.0),
            Some((1, -1))
        );
        assert_eq!(
            select_center_navigable_item(&items, 10.0, 200.0),
            Some((2, -1))
        );
        // Empty items or zero height returns None.
        assert_eq!(select_center_navigable_item(&[], 0.0, 200.0), None);
        assert_eq!(select_center_navigable_item(&items, 0.0, 0.0), None);
    }

    #[test]
    fn debounced_anchor_cancels_on_epoch_change_or_return_to_bottom() {
        assert!(should_emit_debounced_anchor(5, 5, false));
        // Epoch change or clear bumped generation.
        assert!(!should_emit_debounced_anchor(5, 6, false));
        // Returned to bottom before timer fired.
        assert!(!should_emit_debounced_anchor(5, 5, true));
    }

    #[test]
    fn half_page_scroll_reaches_bottom_only_when_paging_down_into_slack() {
        // Paging down to the exact bottom or within BOTTOM_SLACK re-pins.
        assert!(half_page_reaches_bottom(1.0, 500.0, 500.0));
        assert!(half_page_reaches_bottom(1.0, 450.0, 500.0));
        // Paging down above BOTTOM_SLACK stays unpinned.
        assert!(!half_page_reaches_bottom(1.0, 449.5, 500.0));
        // Paging up never re-pins even if still within BOTTOM_SLACK.
        assert!(!half_page_reaches_bottom(-1.0, 480.0, 500.0));
    }

    #[test]
    fn reply_footer_of_decodes_waiting_changed_and_ignores_unknown() {
        let none_detail = Arc::new(AgentTranscriptEntryDetails::default());
        assert_eq!(reply_footer_of(None), None);
        assert_eq!(reply_footer_of(Some(&none_detail)), None);

        let waiting = Arc::new(AgentTranscriptEntryDetails {
            footer_kind: 1,
            footer_label: b"Waiting for approval".to_vec(),
            ..Default::default()
        });
        assert_eq!(
            reply_footer_of(Some(&waiting)),
            Some(ReplyFooter::Waiting {
                label: "Waiting for approval".to_string()
            })
        );

        let changed = Arc::new(AgentTranscriptEntryDetails {
            footer_kind: 2,
            footer_label: b"2 files changed".to_vec(),
            footer_duration: b"18 s".to_vec(),
            ..Default::default()
        });
        assert_eq!(
            reply_footer_of(Some(&changed)),
            Some(ReplyFooter::Changed {
                label: "2 files changed".to_string(),
                duration: "18 s".to_string(),
            })
        );

        let unknown = Arc::new(AgentTranscriptEntryDetails {
            footer_kind: 99,
            footer_label: b"future".to_vec(),
            ..Default::default()
        });
        assert_eq!(reply_footer_of(Some(&unknown)), None);
    }

    #[test]
    fn segment_transcript_with_details_preserves_footer_on_tool_only_rail() {
        let msg_u = Arc::new(TranscriptMessage {
            id: 1,
            body: MessageBody::User {
                text: b"Fix it".to_vec(),
            },
        });
        let msg_tool = Arc::new(TranscriptMessage {
            id: 2,
            body: MessageBody::ToolCall(ToolCall {
                header: ToolCallHeader {
                    status: ToolStatus::Complete,
                    error: false,
                    collapsed: true,
                    duration_ms: 800,
                    name: b"edit_file".to_vec(),
                    summary: b"lib/foo.ex".to_vec(),
                    state: 6,
                    step: b"Edited lib/foo.ex".to_vec(),
                },
                result: Vec::new(),
                footer: ToolCallFooter {
                    auto_approved: AutoApproval::No,
                    preview_kind: PreviewKind::Args,
                    preview_lines: Vec::new(),
                },
            }),
        });
        let details = vec![
            None,
            Some(Arc::new(AgentTranscriptEntryDetails {
                id: 2,
                has_diff: 1,
                lines_added: 3,
                lines_removed: 1,
                footer_kind: 2,
                footer_label: b"1 file changed".to_vec(),
                footer_duration: b"4 s".to_vec(),
                ..Default::default()
            })),
        ];
        let seg =
            segment_transcript_with_details(&[msg_u, msg_tool], &details, &HashSet::new(), false);
        let minga_turn = seg
            .turns
            .iter()
            .find(|t| t.speaker == Speaker::Minga)
            .expect("minga turn for tool-only reply");
        assert!(matches!(
            minga_turn.items.as_slice(),
            [DisplayItem::ActivityRail { .. }]
        ));
        assert_eq!(
            minga_turn.footer,
            Some(ReplyFooter::Changed {
                label: "1 file changed".to_string(),
                duration: "4 s".to_string(),
            })
        );
    }
}
