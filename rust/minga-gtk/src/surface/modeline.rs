//! The modeline (`gui_status_bar`, `gui_search_state`; `docs/design/surfaces.md`, "Modeline"; `docs/design/anatomy.md`, "Modeline segments").
//!
//! Renders format 4 modeline segments (`0x0B`), drop-rank fitting (`ModelineFit` in `macos/Sources/Views/EditorChrome/ModelineSegmentView.swift`), compact fallbacks, `More ›` inspection, center status (macro recording, echo message, clickable `message_actions`), `pending_keys` badge, state marks (`docs/design/marks.md`), all 15 segment icons, and Review / ReviewConflict controls (`0x10`, `0x11`, `0x12`), plus the connecting state before the first `gui_status_bar` arrives.

use std::cell::{Cell, RefCell};
use std::collections::BTreeSet;
use std::f64::consts::{FRAC_PI_2, PI, TAU};
use std::rc::Rc;

use gtk::prelude::*;
use gtk::{cairo, glib, pango};
use gtk4 as gtk;
use minga_model::design_tokens::{ColorRole, SpineState, StateShape};
use minga_model::model::Theme;
use minga_wire::generated::enums::{PopoverBlockKind, PopoverCardSurface, PopoverTone};
use minga_wire::generated::messages::GuiPopoverCard;
use minga_wire::hand::gui_status_bar::{GuiStatusBar, MODELINE_FORMAT_3, MODELINE_FORMAT_4};
use minga_wire::outbound::{GuiAction, SemanticActivation};

use super::{IntentSink, Presented, Surface, SurfaceKind};
use crate::editor::theme::rgb24;
use crate::style::metrics::{TypeStep, radius, spacing};
use crate::style::{self, Rgb, RoleColors};

/// `gui_theme` slot IDs for the modeline (`docs/GUI_PROTOCOL.md`, "Theme Color Slots";
/// `macos/Packages/MingaProtocol/Sources/MingaProtocol/GUIColorSlots.swift:42-51`;
/// `macos/Sources/Views/Shared/ThemeColors.swift:285-294`).
pub mod slot {
    pub const MODELINE_BAR_BG: u8 = 0x30;
    pub const MODELINE_BAR_FG: u8 = 0x31;
    pub const MODELINE_INFO_BG: u8 = 0x32;
    pub const MODELINE_INFO_FG: u8 = 0x33;
    pub const MODE_NORMAL_BG: u8 = 0x34;
    pub const MODE_NORMAL_FG: u8 = 0x35;
    pub const MODE_INSERT_BG: u8 = 0x36;
    pub const MODE_INSERT_FG: u8 = 0x37;
    pub const MODE_VISUAL_BG: u8 = 0x38;
    pub const MODE_VISUAL_FG: u8 = 0x39;
}

/// Side of the square box a state mark or icon sits in (`ModelineSegmentView.markSize`, 12 px).
const MARK_SIZE: f64 = TypeStep::Body.px() as f64;
/// Side of a state mark inside that box (`ModelineSegmentView.stateMarkSize`, 10 px).
const STATE_MARK_SIZE: f64 = TypeStep::Caption.px() as f64;
/// Side of a compact review button (`EmptyStateMetrics.actionPitch`, 24 px).
const REVIEW_ICON_BUTTON_SIZE: i32 = 24;
/// Exact hit width of the compact icon-only connected MCP modeline control.
const MCP_ICON_HIT_WIDTH: f64 = 24.0;
/// Surface id for the anchored MCP status popover (`gui_popover_card`, 0xBC).
const MCP_POPOVER_SURFACE_ID: u8 = 132;
/// Fallback layout width before the widget has been mapped and allocated.
const INITIAL_WIDTH: f64 = 1200.0;

/// One decoded format 3/4 segment, converted to UTF-8 for layout and display.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Segment {
    pub kind: String,
    pub fg: u32,
    pub bg: u32,
    pub attrs: u8,
    pub text: String,
    pub command: String,
    pub drop: u8,
    pub state: Option<SpineState>,
    pub compact: Option<String>,
    pub key: String,
    pub label: String,
    pub icon: String,
    pub detail: String,
}

impl Segment {
    fn from_wire(raw: &minga_wire::hand::gui_status_bar::ModelineSegment) -> Segment {
        let has_compact = raw.flags & 0x01 != 0;
        Segment {
            kind: String::from_utf8_lossy(&raw.name).into_owned(),
            fg: raw.fg,
            bg: raw.bg,
            attrs: raw.attrs,
            text: String::from_utf8_lossy(&raw.text).into_owned(),
            command: String::from_utf8_lossy(&raw.target).into_owned(),
            drop: raw.drop,
            state: SpineState::from_wire(raw.state),
            compact: has_compact.then(|| String::from_utf8_lossy(&raw.compact).into_owned()),
            key: String::from_utf8_lossy(&raw.key).into_owned(),
            label: String::from_utf8_lossy(&raw.label).into_owned(),
            icon: String::from_utf8_lossy(&raw.icon).into_owned(),
            detail: String::from_utf8_lossy(&raw.detail).into_owned(),
        }
    }

    pub fn is_bold(&self) -> bool {
        self.attrs & 0x01 != 0
    }

    pub fn is_underline(&self) -> bool {
        self.attrs & 0x02 != 0
    }

    pub fn is_italic(&self) -> bool {
        self.attrs & 0x04 != 0
    }

    /// True for items set in `emphasis` (13 px) semibold (`ModelineMetrics.isPrimary`).
    pub fn is_primary(&self) -> bool {
        self.kind == "filename"
    }

    /// True for the normal connected MCP indicator (`:mcp_server` on, `:mcp_commands` off).
    pub fn is_compact_mcp_icon(&self) -> bool {
        self.kind == "mcp" && self.drop != 0
    }

    /// True for active external command control (`:mcp_server` and `:mcp_commands` both on).
    pub fn is_mcp_control(&self) -> bool {
        self.kind == "mcp" && self.drop == 0
    }

    /// True for segments protected inside `FitResult::prefix`.
    pub fn is_protected(&self) -> bool {
        self.kind == "mode" || self.kind == "needs_you" || self.is_mcp_control()
    }

    /// The typography step and semibold flag for this segment's words (`ModelineMetrics.face`).
    pub fn face(&self) -> (TypeStep, bool) {
        if self.is_primary() {
            (TypeStep::Emphasis, true)
        } else {
            (TypeStep::Body, self.is_bold() || self.is_mcp_control())
        }
    }

    pub fn has_mark(&self) -> bool {
        self.state.is_some() || SegmentIcon::from_name(&self.icon).is_some()
    }

    pub fn words(&self, compact: bool) -> &str {
        if compact {
            self.compact.as_deref().unwrap_or("")
        } else {
            &self.text
        }
    }

    pub fn tooltip(&self) -> String {
        let meaning = if self.label.is_empty() {
            &self.text
        } else {
            &self.label
        };
        if self.key.is_empty() {
            meaning.clone()
        } else {
            format!("{meaning} \u{b7} {}", self.key)
        }
    }

    pub fn accessibility_label(&self) -> &str {
        if self.label.is_empty() {
            &self.text
        } else {
            &self.label
        }
    }

    pub fn accessibility_hint(&self) -> Option<String> {
        if self.command.is_empty() || self.key.is_empty() {
            None
        } else {
            Some(format!("Press {}", self.key))
        }
    }
}

/// One clickable action in a notice message (`0x13`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MessageAction {
    pub id: String,
    pub key: String,
    pub label: String,
}

/// Review and conflict mode state (`0x10`, `0x11`, `0x12`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ReviewSnapshot {
    pub path: String,
    pub stale: bool,
    pub generation: u32,
    pub item_id: Vec<u8>,
    pub conflict_index: Option<u32>,
    pub keep_mine_key: String,
    pub use_agent_key: String,
}

/// All modeline inputs extracted from one `GuiStatusBar`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StatusSnapshot {
    pub mode: u8,
    pub left_segments: Vec<Segment>,
    pub right_segments: Vec<Segment>,
    pub inspection_key: String,
    pub message: String,
    pub message_actions: Vec<MessageAction>,
    pub macro_register: Option<char>,
    pub pending_keys: String,
    pub review: Option<ReviewSnapshot>,
}

impl StatusSnapshot {
    pub fn from_wire(bar: &GuiStatusBar) -> StatusSnapshot {
        let mode = bar.identity.as_ref().map_or(0, |id| id.mode);
        let (left_segments, mut right_segments) = match &bar.modeline {
            Some(m) if m.format == MODELINE_FORMAT_4 || m.format == MODELINE_FORMAT_3 => (
                m.left_segments.iter().map(Segment::from_wire).collect(),
                m.right_segments.iter().map(Segment::from_wire).collect(),
            ),
            _ => (Vec::new(), Vec::new()),
        };

        let mut inspection_key = String::new();
        if let Some(last) = right_segments.last()
            && last.kind == "modeline_inspection"
            && last.text.is_empty()
            && last.command == "inspect_modeline"
        {
            inspection_key = last.key.clone();
            right_segments.pop();
        }

        let message = bar
            .message
            .as_ref()
            .map(|m| String::from_utf8_lossy(&m.text).into_owned())
            .unwrap_or_default();

        let message_actions = bar
            .message_actions
            .as_ref()
            .map(|actions| {
                actions
                    .iter()
                    .map(|a| MessageAction {
                        id: String::from_utf8_lossy(&a.id).into_owned(),
                        key: String::from_utf8_lossy(&a.key).into_owned(),
                        label: String::from_utf8_lossy(&a.label).into_owned(),
                    })
                    .collect()
            })
            .unwrap_or_default();

        let macro_register = bar.recording.as_ref().and_then(|r| {
            if (1..=26).contains(&r.macro_register) {
                Some(char::from(b'a' + r.macro_register - 1))
            } else {
                None
            }
        });

        let pending_keys = bar
            .pending_keys
            .as_ref()
            .map(|p| String::from_utf8_lossy(&p.keys).into_owned())
            .unwrap_or_default();

        let review = bar.review.as_ref().map(|r| {
            let (keep_mine_key, use_agent_key) = bar
                .review_conflict_keys
                .as_ref()
                .map(|k| {
                    (
                        String::from_utf8_lossy(&k.keep_mine_key).into_owned(),
                        String::from_utf8_lossy(&k.use_agent_key).into_owned(),
                    )
                })
                .unwrap_or_default();
            ReviewSnapshot {
                path: String::from_utf8_lossy(&r.path).into_owned(),
                stale: r.freshness != 0,
                generation: r.generation,
                item_id: r.item_id.clone(),
                conflict_index: bar.review_conflict.map(|c| c.conflict_index),
                keep_mine_key,
                use_agent_key,
            }
        });

        StatusSnapshot {
            mode,
            left_segments,
            right_segments,
            inspection_key,
            message,
            message_actions,
            macro_register,
            pending_keys,
            review,
        }
    }

    fn has_center_status(&self) -> bool {
        self.macro_register.is_some() || !self.message.is_empty()
    }

    fn center_text(&self) -> String {
        if let Some(reg) = self.macro_register {
            format!("recording @{reg}")
        } else {
            self.message.clone()
        }
    }

    fn needs_you_label(&self) -> Option<&str> {
        self.left_segments
            .iter()
            .chain(self.right_segments.iter())
            .find(|s| s.kind == "needs_you")
            .map(|s| s.label.as_str())
    }
}

/// Returns the announcement text if `needs_you` transitioned from absent (`None`) to present (`Some(non_empty)`).
pub fn needs_you_announcement(previous: Option<&str>, current: Option<&str>) -> Option<String> {
    if previous.is_some() {
        return None;
    }
    current
        .filter(|label| !label.is_empty())
        .map(ToOwned::to_owned)
}

/// The 16 segment icons (`docs/GUI_PROTOCOL.md`, `ModelineSegments`) plus compact review icons.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SegmentIcon {
    File,
    Minga,
    MingaEdit,
    Branch,
    Error,
    Warning,
    Problem,
    Notices,
    Filetype,
    Mcp,
    BackgroundAgents,
    PlanLimit,
    Scroll,
    Indent,
    MergeConflict,
    Results,
    Package,
}

impl SegmentIcon {
    pub fn from_name(name: &str) -> Option<SegmentIcon> {
        match name {
            "file" => Some(SegmentIcon::File),
            "minga" => Some(SegmentIcon::Minga),
            "minga_edit" => Some(SegmentIcon::MingaEdit),
            "branch" => Some(SegmentIcon::Branch),
            "error" => Some(SegmentIcon::Error),
            "warning" => Some(SegmentIcon::Warning),
            "problem" => Some(SegmentIcon::Problem),
            "notices" => Some(SegmentIcon::Notices),
            "filetype" => Some(SegmentIcon::Filetype),
            "mcp" => Some(SegmentIcon::Mcp),
            "background_agents" => Some(SegmentIcon::BackgroundAgents),
            "plan_limit" => Some(SegmentIcon::PlanLimit),
            "scroll" => Some(SegmentIcon::Scroll),
            "indent" => Some(SegmentIcon::Indent),
            "merge_conflict" => Some(SegmentIcon::MergeConflict),
            "results" => Some(SegmentIcon::Results),
            "package" => Some(SegmentIcon::Package),
            _ => None,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ReviewIcon {
    Back,
    Refresh,
    Help,
}

/// How a segment's icon is coloured (AC 4; `ModelineSegmentView.iconColor`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum IconColorKind {
    Role(ColorRole),
    InheritSegment,
}

pub fn icon_color_kind(icon: SegmentIcon) -> IconColorKind {
    match icon {
        SegmentIcon::Error => IconColorKind::Role(ColorRole::Failure),
        SegmentIcon::Warning => IconColorKind::Role(ColorRole::Warning),
        SegmentIcon::Mcp => IconColorKind::Role(ColorRole::Done),
        SegmentIcon::Problem
        | SegmentIcon::Notices
        | SegmentIcon::MingaEdit
        | SegmentIcon::PlanLimit => IconColorKind::InheritSegment,
        _ => IconColorKind::Role(ColorRole::TextMuted),
    }
}

/// Resolves an icon's colour role for a specific segment, distinguishing failure vs warning
/// grouped `notices` and `MCP control` from quiet `MCP on` (`ModelineSegmentView.iconColor`).
pub fn icon_color_kind_for_segment(icon: SegmentIcon, segment: &Segment) -> IconColorKind {
    match icon {
        SegmentIcon::Notices => {
            if segment.drop == 0 {
                IconColorKind::Role(ColorRole::Failure)
            } else {
                IconColorKind::Role(ColorRole::Warning)
            }
        }
        SegmentIcon::Mcp if segment.is_mcp_control() => IconColorKind::Role(ColorRole::Warning),
        other => icon_color_kind(other),
    }
}

/// Fitted segment entry: its index in the BEAM's order and whether it renders compactly.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Fitted<'a> {
    pub id: usize,
    pub segment: &'a Segment,
    pub compact: bool,
}

/// Kept segments split back into the left and right clusters.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FitResult<'a> {
    pub left: Vec<Fitted<'a>>,
    pub right: Vec<Fitted<'a>>,
}

impl<'a> FitResult<'a> {
    pub fn kinds(&self) -> Vec<&str> {
        self.left
            .iter()
            .chain(self.right.iter())
            .map(|f| f.segment.kind.as_str())
            .collect()
    }

    pub fn width<F>(&self, gap: f64, measure: &F) -> f64
    where
        F: Fn(&Segment, bool) -> f64,
    {
        let count = self.left.len() + self.right.len();
        let sum: f64 = self
            .left
            .iter()
            .chain(self.right.iter())
            .map(|f| measure(f.segment, f.compact))
            .sum();
        sum + f64::from(u32::try_from(count.saturating_sub(1)).unwrap_or(u32::MAX)) * gap
    }

    /// Keeps only whole chips that fit within `width` before `More ›` (`ModelineFit.Result.prefix`),
    /// reserving protected chips (`mode` and `needs_you`) even when a long `filename` precedes `needs_you`.
    pub fn prefix<F>(&self, width: f64, gap: f64, measure: &F) -> FitResult<'a>
    where
        F: Fn(&Segment, bool) -> f64,
    {
        let total_len = self.left.len() + self.right.len();
        let mut kept_flags = vec![false; total_len];
        let mut kept_count = 0usize;
        let mut used = 0.0;
        let mut all_protected_fit = true;

        for (idx, item) in self.left.iter().enumerate() {
            if !item.segment.is_protected() {
                continue;
            }
            let size =
                measure(item.segment, item.compact) + if kept_count == 0 { 0.0 } else { gap };
            if used + size > width {
                all_protected_fit = false;
                break;
            }
            used += size;
            kept_flags[idx] = true;
            kept_count += 1;
        }

        if all_protected_fit {
            for (idx, item) in self.left.iter().chain(self.right.iter()).enumerate() {
                if kept_flags[idx] {
                    continue;
                }
                let size =
                    measure(item.segment, item.compact) + if kept_count == 0 { 0.0 } else { gap };
                if used + size > width {
                    break;
                }
                used += size;
                kept_flags[idx] = true;
                kept_count += 1;
            }
        }

        let left = self
            .left
            .iter()
            .enumerate()
            .filter(|(idx, _)| kept_flags[*idx])
            .map(|(_, item)| item.clone())
            .collect();
        let right = self
            .right
            .iter()
            .enumerate()
            .filter(|(idx, _)| kept_flags[self.left.len() + *idx])
            .map(|(_, item)| item.clone())
            .collect();
        FitResult { left, right }
    }
}

/// Applies drop ranks in ascending order until the segments fit (`ModelineFit.fit`).
pub fn fit_segments<'a, F>(
    segments: &'a [Segment],
    left_count: usize,
    width: f64,
    essential_width: f64,
    gap: f64,
    measure: &F,
) -> FitResult<'a>
where
    F: Fn(&Segment, bool) -> f64,
{
    let mut compact = vec![false; segments.len()];
    let mut dropped = vec![false; segments.len()];

    let total = |compact: &[bool], dropped: &[bool]| -> f64 {
        let mut sum = 0.0;
        let mut left_n = 0usize;
        let mut right_n = 0usize;
        for (idx, seg) in segments.iter().enumerate() {
            if dropped[idx] {
                continue;
            }
            sum += measure(seg, compact[idx]);
            if idx < left_count {
                left_n += 1;
            } else {
                right_n += 1;
            }
        }
        let internal_gaps = left_n.saturating_sub(1) + right_n.saturating_sub(1);
        sum += internal_gaps as f64 * gap;
        if left_n > 0 && right_n > 0 {
            sum += gap;
        }
        sum
    };

    let ranks: BTreeSet<u8> = segments
        .iter()
        .filter(|s| s.drop > 0)
        .map(|s| s.drop)
        .collect();
    for rank in ranks {
        if total(&compact, &dropped) <= width {
            break;
        }
        for (idx, seg) in segments.iter().enumerate() {
            if seg.drop == rank {
                if seg.compact.is_some() {
                    compact[idx] = true;
                } else {
                    dropped[idx] = true;
                }
            }
        }
    }

    if total(&compact, &dropped) > essential_width {
        for (idx, seg) in segments.iter().enumerate() {
            if seg.drop == 0 && seg.compact.is_some() {
                compact[idx] = true;
            }
        }
    }

    let mut left = Vec::new();
    let mut right = Vec::new();
    for (idx, seg) in segments.iter().enumerate() {
        if dropped[idx] {
            continue;
        }
        let entry = Fitted {
            id: idx,
            segment: seg,
            compact: compact[idx],
        };
        if idx < left_count {
            left.push(entry);
        } else {
            right.push(entry);
        }
    }
    FitResult { left, right }
}

/// How the center notice actions fit in the allocated echo width (`StatusBarView.NoticeFit`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NoticeFit {
    Labels,
    Keys,
    Details,
}

/// Complete layout decision for a resting modeline row (`StatusBarView.rowFit`).
#[derive(Clone, Debug, PartialEq)]
pub struct RowFit<'a> {
    pub segments: FitResult<'a>,
    pub echo_width: f64,
    pub echo_gap: f64,
    pub more_target: Option<String>,
    pub pending_width: f64,
    pub notice_minimum_width: f64,
}

pub trait TextMetrics {
    fn text_width(&self, text: &str, step: TypeStep, weight: pango::Weight, mono: bool) -> f64;
}

struct PangoMetrics {
    context: pango::Context,
    base: pango::FontDescription,
}

impl PangoMetrics {
    fn new(context: pango::Context) -> PangoMetrics {
        let base = context
            .font_description()
            .unwrap_or_else(|| pango::FontDescription::from_string("sans 12"));
        PangoMetrics { context, base }
    }
}

impl TextMetrics for PangoMetrics {
    fn text_width(&self, text: &str, step: TypeStep, weight: pango::Weight, mono: bool) -> f64 {
        if text.is_empty() {
            return 0.0;
        }
        let mut desc = self.base.clone();
        if mono {
            desc.set_family("monospace");
        }
        desc.set_absolute_size(f64::from(step.px()) * f64::from(pango::SCALE));
        desc.set_weight(weight);
        let layout = pango::Layout::new(&self.context);
        layout.set_font_description(Some(&desc));
        layout.set_text(text);
        let width_px = f64::from(layout.extents().1.width()) / f64::from(pango::SCALE);
        width_px.ceil()
    }
}

pub fn measure_segment(metrics: &dyn TextMetrics, segment: &Segment, compact: bool) -> f64 {
    if segment.kind == "mode" {
        return metrics.text_width(
            &segment.text,
            TypeStep::Body,
            pango::Weight::Semibold,
            false,
        ) + 2.0 * f64::from(spacing::SM);
    }
    if segment.is_compact_mcp_icon() {
        return MCP_ICON_HIT_WIDTH;
    }
    let words = segment.words(compact);
    let (step, semibold) = segment.face();
    let weight = if semibold {
        pango::Weight::Semibold
    } else {
        pango::Weight::Normal
    };
    let mark = if segment.has_mark() {
        MARK_SIZE
            + if words.is_empty() {
                0.0
            } else {
                f64::from(spacing::SM)
            }
    } else {
        0.0
    };
    let detail = if compact || segment.detail.is_empty() {
        0.0
    } else {
        f64::from(spacing::SM)
            + metrics.text_width(
                &segment.detail,
                TypeStep::Body,
                pango::Weight::Normal,
                false,
            )
    };
    mark + metrics.text_width(words, step, weight, false) + detail
}

fn notice_keys_width(snapshot: &StatusSnapshot, metrics: &dyn TextMetrics) -> f64 {
    let dot_w = metrics.text_width("\u{b7}", TypeStep::Body, pango::Weight::Normal, false)
        + 2.0 * f64::from(spacing::MD - spacing::XS);
    snapshot.message_actions.iter().fold(0.0, |acc, action| {
        let key_w = if action.key.is_empty() {
            metrics.text_width(&action.label, TypeStep::Body, pango::Weight::Normal, false)
        } else {
            metrics.text_width(&action.key, TypeStep::Body, pango::Weight::Medium, true)
        };
        acc + dot_w + key_w + 2.0 * f64::from(spacing::XS)
    })
}

fn full_notice_width(snapshot: &StatusSnapshot, metrics: &dyn TextMetrics) -> f64 {
    let shortest = metrics.text_width(
        &snapshot.message,
        TypeStep::Body,
        pango::Weight::Normal,
        false,
    ) + notice_keys_width(snapshot, metrics);
    snapshot.message_actions.iter().fold(shortest, |acc, a| {
        if a.key.is_empty() {
            acc
        } else {
            acc + f64::from(spacing::XS)
                + metrics.text_width(&a.label, TypeStep::Body, pango::Weight::Normal, false)
        }
    })
}

pub fn fit_notice(snapshot: &StatusSnapshot, width: f64, metrics: &dyn TextMetrics) -> NoticeFit {
    if width >= full_notice_width(snapshot, metrics) {
        return NoticeFit::Labels;
    }
    let ellipsis = metrics.text_width("\u{2026}", TypeStep::Body, pango::Weight::Normal, false);
    if width >= notice_keys_width(snapshot, metrics) + ellipsis {
        return NoticeFit::Keys;
    }
    NoticeFit::Details
}

fn pending_width(snapshot: &StatusSnapshot, width: f64, metrics: &dyn TextMetrics) -> f64 {
    if snapshot.pending_keys.is_empty() {
        0.0
    } else {
        metrics
            .text_width(
                &snapshot.pending_keys,
                TypeStep::Body,
                pango::Weight::Normal,
                true,
            )
            .min(width / 3.0)
            + f64::from(spacing::MD)
    }
}

fn notice_minimum_width(snapshot: &StatusSnapshot, metrics: &dyn TextMetrics) -> f64 {
    if snapshot.message_actions.is_empty()
        || snapshot.macro_register.is_some()
        || snapshot.message.is_empty()
    {
        return 0.0;
    }
    metrics.text_width(
        "Actions\u{2026}",
        TypeStep::Body,
        pango::Weight::Normal,
        false,
    ) + 2.0 * f64::from(spacing::MD)
}

fn echo_width(
    snapshot: &StatusSnapshot,
    width: f64,
    notice_min: f64,
    metrics: &dyn TextMetrics,
) -> f64 {
    if !snapshot.has_center_status() {
        return 0.0;
    }
    let center = snapshot.center_text();
    let side = 2.0 * f64::from(spacing::XL);
    let plain = (metrics.text_width(&center, TypeStep::Body, pango::Weight::Normal, false) + side)
        .min(width * 0.34);
    if snapshot.message_actions.is_empty() || snapshot.macro_register.is_some() {
        return plain;
    }
    let full = (full_notice_width(snapshot, metrics) + side).min(width * 0.75);
    notice_min.max(plain).max(full)
}

/// Computes the fitted segments, echo lane width, pending keys width, and overflow `More ›` target (`StatusBarView.rowFit`).
pub fn compute_row_fit<'a>(
    snapshot: &'a StatusSnapshot,
    all_segments: &'a [Segment],
    left_count: usize,
    width: f64,
    metrics: &dyn TextMetrics,
) -> RowFit<'a> {
    let side_inset = f64::from(spacing::XL);
    let gap = f64::from(spacing::MD);
    let pending_w = pending_width(snapshot, width, metrics);
    let notice_min = notice_minimum_width(snapshot, metrics);
    let budget = (width - 2.0 * side_inset - pending_w).max(0.0);
    let essential_budget = (budget - notice_min).max(0.0);
    let desired_echo = echo_width(snapshot, width, notice_min, metrics);
    let segment_budget = (budget - desired_echo).max(0.0);
    let measure = |seg: &Segment, compact: bool| measure_segment(metrics, seg, compact);

    let full = fit_segments(
        all_segments,
        left_count,
        segment_budget,
        essential_budget,
        gap,
        &measure,
    );
    let more_w = metrics.text_width(
        "More \u{203a}",
        TypeStep::Body,
        pango::Weight::Normal,
        false,
    ) + gap;
    let pending_raw = metrics.text_width(
        &snapshot.pending_keys,
        TypeStep::Body,
        pango::Weight::Normal,
        true,
    );
    let overflow = full.width(gap, &measure) > essential_budget || pending_raw > width / 3.0;

    let protected: Vec<&Fitted<'a>> = full
        .left
        .iter()
        .filter(|f| f.segment.is_protected())
        .collect();
    let protected_w: f64 = protected
        .iter()
        .map(|f| measure(f.segment, f.compact))
        .sum::<f64>()
        + protected.len().saturating_sub(1) as f64 * gap;
    let combined = overflow && notice_min > 0.0 && essential_budget - more_w < protected_w;

    let fitted = if overflow {
        let prefix_budget = ((if combined { budget } else { essential_budget }) - more_w).max(0.0);
        full.prefix(prefix_budget, gap, &measure)
    } else {
        full
    };

    let available =
        (budget - fitted.width(gap, &measure) - if overflow { more_w } else { 0.0 }).max(0.0);
    let echo = if combined {
        0.0
    } else {
        desired_echo.min(available)
    };
    let echo_gap =
        if notice_min > 0.0 && echo < notice_min + 2.0 * f64::from(spacing::XL - spacing::MD) {
            f64::from(spacing::MD)
        } else {
            f64::from(spacing::XL)
        };
    let more_target = if combined {
        snapshot
            .message_actions
            .first()
            .map(|a| format!("inspect_modeline_notice:{}", a.id))
    } else if overflow {
        Some("inspect_modeline".to_string())
    } else {
        None
    };

    RowFit {
        segments: fitted,
        echo_width: echo,
        echo_gap,
        more_target,
        pending_width: pending_w,
        notice_minimum_width: notice_min,
    }
}

fn role_class(role: ColorRole) -> String {
    format!("minga-role-{}", role.id())
}

/// Resolves `(bg, fg)` for the mode pill from `gui_theme` slots and `gui_status_bar` mode,
/// matching `ModelineSegmentView.modeColors` (`macos/Sources/Views/EditorChrome/ModelineSegmentView.swift:282-290`)
/// and `ThemeColors.applySlot` (`macos/Sources/Views/Shared/ThemeColors.swift:285-294`).
///
/// Normal (`0`), Insert (`1`), and Visual (`2`) read their dedicated mode slots (`0x34..=0x39`);
/// Command (`3`), OperatorPending (`4`), Search (`5`), Replace (`6`), and any unknown mode read
/// `modeline_info_bg` / `modeline_info_fg` (`0x32..=0x33`). Missing slots fall back to
/// `modeline_bar_bg` / `modeline_bar_fg` (`0x30..=0x31`), then the default role colours.
pub fn resolve_mode_colors(mode: u8, theme: Option<&Theme>) -> (Rgb, Rgb) {
    let (bg_slot, fg_slot) = match mode {
        0 => (slot::MODE_NORMAL_BG, slot::MODE_NORMAL_FG),
        1 => (slot::MODE_INSERT_BG, slot::MODE_INSERT_FG),
        2 => (slot::MODE_VISUAL_BG, slot::MODE_VISUAL_FG),
        _ => (slot::MODELINE_INFO_BG, slot::MODELINE_INFO_FG),
    };
    let defaults = RoleColors::default();
    let fallback_bg = theme
        .and_then(|t| t.color(slot::MODELINE_BAR_BG))
        .map(rgb24)
        .unwrap_or_else(|| defaults.get(ColorRole::Focus));
    let fallback_fg = theme
        .and_then(|t| t.color(slot::MODELINE_BAR_FG))
        .map(rgb24)
        .unwrap_or_else(|| defaults.get(ColorRole::SurfaceBar));

    let bg = theme
        .and_then(|t| t.color(bg_slot))
        .map(rgb24)
        .unwrap_or(fallback_bg);
    let fg = theme
        .and_then(|t| t.color(fg_slot))
        .map(rgb24)
        .unwrap_or(fallback_fg);
    (bg, fg)
}

/// How a non-mode segment's foreground colour is resolved, matching
/// `ModelineSegmentView.foreground` (`macos/Sources/Views/EditorChrome/ModelineSegmentView.swift:276-280`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SegmentForeground {
    /// A state segment draws in its state's design-token colour role (`theme.stateColor(state)`).
    Role(ColorRole),
    /// Other segments draw in the exact 24-bit RGB colour the BEAM sent (`color(segment.fgColor)`).
    BeamRgb(Rgb),
}

/// Resolves a non-mode segment's semantic/icon foreground colour strictly from its state or BEAM-sent RGB.
pub fn resolve_segment_foreground(segment: &Segment) -> SegmentForeground {
    if let Some(state) = segment.state {
        SegmentForeground::Role(state.token().role)
    } else {
        SegmentForeground::BeamRgb(rgb24(segment.fg))
    }
}

/// True for quiet metadata segments whose label text uses `text_muted`
/// (`ModelineSegmentView.isQuietMetadata`).
pub fn is_quiet_metadata(segment: &Segment) -> bool {
    matches!(
        segment.kind.as_str(),
        "git" | "filetype" | "position" | "installing"
    )
}

/// True for built-in chrome/semantic segments whose label text stays neutral `text` while only
/// their mark or icon carries semantic colour (`ModelineSegmentView.isNeutralLabelSegment`).
pub fn is_neutral_label_segment(segment: &Segment) -> bool {
    segment.state.is_some()
        || matches!(
            segment.kind.as_str(),
            "filename"
                | "result_list_hint"
                | "change"
                | "needs_you"
                | "minga"
                | "minga_failed"
                | "minga_waiting"
                | "errors"
                | "warnings"
                | "problem"
                | "notices"
                | "lsp"
                | "parser"
                | "plan_limit"
                | "mcp"
                | "background_agent"
                | "percent"
                | "indent"
                | "merge_conflict"
        )
}

/// Resolves a non-mode segment's label text foreground so busy modelines stay calm and AA-legible
/// across all themes while user custom segments retain their BEAM-sent colour.
pub fn resolve_label_foreground(segment: &Segment) -> SegmentForeground {
    if is_quiet_metadata(segment) {
        SegmentForeground::Role(ColorRole::TextMuted)
    } else if is_neutral_label_segment(segment) {
        SegmentForeground::Role(ColorRole::Text)
    } else {
        SegmentForeground::BeamRgb(rgb24(segment.fg))
    }
}

fn apply_fg_attr(label: &gtk::Label, text: &str, fg: Rgb) {
    if text.is_empty() {
        return;
    }
    let attrs = pango::AttrList::new();
    let mut color = pango::AttrColor::new_foreground(
        u16::from(fg.0) * 257,
        u16::from(fg.1) * 257,
        u16::from(fg.2) * 257,
    );
    color.set_start_index(0);
    color.set_end_index(text.len() as u32);
    attrs.insert(color);
    label.set_attributes(Some(&attrs));
}

fn rounded_rect_path(cr: &cairo::Context, x: f64, y: f64, w: f64, h: f64, r: f64) {
    cr.new_sub_path();
    cr.arc(x + w - r, y + r, r, -FRAC_PI_2, 0.0);
    cr.arc(x + w - r, y + h - r, r, 0.0, FRAC_PI_2);
    cr.arc(x + r, y + h - r, r, FRAC_PI_2, PI);
    cr.arc(x + r, y + r, r, PI, 3.0 * FRAC_PI_2);
    cr.close_path();
}

/// Builds the mode pill (`ModelineSegmentView.modePill`, `ModelineSegmentView.swift:233-245`)
/// with a Cairo rounded-rect background and Pango-coloured label from `resolve_mode_colors`.
fn build_mode_pill(text: &str, bg: Rgb, fg: Rgb) -> gtk::Widget {
    let pill = gtk::Overlay::builder()
        .halign(gtk::Align::Start)
        .valign(gtk::Align::Center)
        .hexpand(false)
        .vexpand(false)
        .css_classes(["minga-mode-pill"])
        .build();

    let bg_area = gtk::DrawingArea::builder()
        .can_target(false)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .build();
    bg_area.set_draw_func(move |_widget, cr, width, height| {
        let w = f64::from(width);
        let h = f64::from(height);
        if w <= 0.0 || h <= 0.0 {
            return;
        }
        let r = f64::from(radius::SM).min(w / 2.0).min(h / 2.0);
        rounded_rect_path(cr, 0.0, 0.0, w, h, r);
        cr.set_source_rgba(
            f64::from(bg.0) / 255.0,
            f64::from(bg.1) / 255.0,
            f64::from(bg.2) / 255.0,
            1.0,
        );
        let _ = cr.fill();
    });

    let label = gtk::Label::builder()
        .label(text)
        .single_line_mode(true)
        .css_classes(["minga-mode-pill-label"])
        .build();
    apply_fg_attr(&label, text, fg);

    pill.set_child(Some(&bg_area));
    pill.add_overlay(&label);
    pill.set_measure_overlay(&label, true);
    pill.upcast()
}

/// Builds a 12x12 `DrawingArea` for a `SpineState` mark (`docs/design/marks.md`; `ModelineSegmentView.swift` lines 310-350).
/// The `orbit` mark rotates 360 deg in 1s unless `style::motion::reduce_motion()` is true.
fn build_state_mark(state: SpineState) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(MARK_SIZE as i32)
        .content_height(MARK_SIZE as i32)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .build();
    let angle = Rc::new(Cell::new(0.0_f64));
    let shape = state.token().shape;

    if shape == StateShape::Orbit && !style::motion::reduce_motion() {
        let angle_tick = Rc::clone(&angle);
        area.add_tick_callback(move |widget, clock| {
            if style::motion::reduce_motion() {
                angle_tick.set(0.0);
                widget.queue_draw();
                return glib::ControlFlow::Break;
            }
            let us = clock.frame_time();
            let phase = (us.rem_euclid(1_000_000) as f64) / 1_000_000.0;
            angle_tick.set(phase * TAU);
            widget.queue_draw();
            glib::ControlFlow::Continue
        });
    }

    let angle_draw = Rc::clone(&angle);
    area.set_draw_func(move |widget, cr, width, height| {
        let rgba = widget.color();
        let (r, g, b, a) = (
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let cx = f64::from(width) / 2.0;
        let cy = f64::from(height) / 2.0;
        let half = STATE_MARK_SIZE / 2.0;
        match shape {
            StateShape::Orbit => {
                cr.set_source_rgba(r, g, b, a);
                cr.set_line_width(1.5);
                cr.set_line_cap(cairo::LineCap::Round);
                let start = -FRAC_PI_2 + angle_draw.get();
                let end = start + 0.7 * TAU;
                cr.arc(cx, cy, half - 0.75, start, end);
                let _ = cr.stroke();
            }
            StateShape::HaloDot => {
                cr.set_source_rgba(r, g, b, a * 0.45);
                cr.set_line_width(1.0);
                cr.arc(cx, cy, half - 0.5, 0.0, TAU);
                let _ = cr.stroke();
                cr.set_source_rgba(r, g, b, a);
                cr.arc(cx, cy, half - f64::from(spacing::HAIRLINE), 0.0, TAU);
                let _ = cr.fill();
            }
            StateShape::HollowDot => {
                cr.set_source_rgba(r, g, b, a);
                cr.set_line_width(1.5);
                cr.arc(cx, cy, half - 0.75, 0.0, TAU);
                let _ = cr.stroke();
            }
            StateShape::CircledCross => {
                cr.set_source_rgba(r, g, b, a);
                style::stroke_failure_mark(cr, cx, cy, half);
            }
            StateShape::SolidDot => {
                cr.set_source_rgba(r, g, b, a);
                cr.arc(cx, cy, half, 0.0, TAU);
                let _ = cr.fill();
            }
        }
    });
    area
}

/// Builds a 12x12 `DrawingArea` for a `SegmentIcon` (or 14x14 for compact review button icons).
fn build_icon_area(draw_fn: impl Fn(&cairo::Context) + 'static, box_px: i32) -> gtk::DrawingArea {
    build_icon_area_with_color(draw_fn, box_px, None)
}

fn build_icon_area_with_color(
    draw_fn: impl Fn(&cairo::Context) + 'static,
    box_px: i32,
    fixed_rgb: Option<Rgb>,
) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(box_px)
        .content_height(box_px)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .build();
    area.set_draw_func(move |widget, cr, width, height| {
        let rgba = widget.color();
        match fixed_rgb {
            Some(rgb) => cr.set_source_rgba(
                f64::from(rgb.0) / 255.0,
                f64::from(rgb.1) / 255.0,
                f64::from(rgb.2) / 255.0,
                f64::from(rgba.alpha()),
            ),
            None => cr.set_source_rgba(
                f64::from(rgba.red()),
                f64::from(rgba.green()),
                f64::from(rgba.blue()),
                f64::from(rgba.alpha()),
            ),
        }
        let _ = cr.save();
        cr.scale(f64::from(width) / 16.0, f64::from(height) / 16.0);
        draw_fn(cr);
        let _ = cr.restore();
    });
    area
}

fn draw_segment_icon_variant(cr: &cairo::Context, icon: SegmentIcon, emphasized: bool) {
    match icon {
        SegmentIcon::Notices => {
            if emphasized {
                draw_segment_icon(cr, SegmentIcon::Problem);
            } else {
                draw_segment_icon(cr, SegmentIcon::Warning);
            }
        }
        SegmentIcon::Mcp if emphasized => {
            cr.set_line_width(1.4);
            cr.move_to(5.5, 1.5);
            cr.line_to(5.5, 5.0);
            let _ = cr.stroke();
            cr.move_to(10.5, 1.5);
            cr.line_to(10.5, 5.0);
            let _ = cr.stroke();
            cr.move_to(3.5, 5.0);
            cr.line_to(12.5, 5.0);
            cr.line_to(12.5, 7.0);
            cr.arc(8.0, 7.0, 4.5, 0.0, PI);
            cr.close_path();
            let _ = cr.fill_preserve();
            let _ = cr.stroke();
            cr.move_to(8.0, 11.5);
            cr.line_to(8.0, 14.5);
            let _ = cr.stroke();
        }
        other => draw_segment_icon(cr, other),
    }
}

fn draw_segment_icon(cr: &cairo::Context, icon: SegmentIcon) {
    cr.set_line_cap(cairo::LineCap::Round);
    cr.set_line_join(cairo::LineJoin::Round);
    match icon {
        SegmentIcon::File => {
            cr.set_line_width(1.4);
            cr.move_to(3.5, 1.5);
            cr.line_to(9.5, 1.5);
            cr.line_to(12.5, 4.5);
            cr.line_to(12.5, 14.5);
            cr.line_to(3.5, 14.5);
            cr.close_path();
            let _ = cr.stroke();
            cr.move_to(9.5, 1.5);
            cr.line_to(9.5, 4.5);
            cr.line_to(12.5, 4.5);
            let _ = cr.stroke();
        }
        SegmentIcon::Minga => {
            // Primary 4-point star + small secondary star.
            cr.move_to(7.0, 1.5);
            cr.curve_to(7.4, 5.2, 8.8, 6.6, 12.5, 7.0);
            cr.curve_to(8.8, 7.4, 7.4, 8.8, 7.0, 12.5);
            cr.curve_to(6.6, 8.8, 5.2, 7.4, 1.5, 7.0);
            cr.curve_to(5.2, 6.6, 6.6, 5.2, 7.0, 1.5);
            cr.close_path();
            let _ = cr.fill();

            cr.move_to(12.5, 9.5);
            cr.curve_to(12.7, 11.2, 13.3, 11.8, 15.0, 12.0);
            cr.curve_to(13.3, 12.2, 12.7, 12.8, 12.5, 14.5);
            cr.curve_to(12.3, 12.8, 11.7, 12.2, 10.0, 12.0);
            cr.curve_to(11.7, 11.8, 12.3, 11.2, 12.5, 9.5);
            cr.close_path();
            let _ = cr.fill();
        }
        SegmentIcon::MingaEdit => {
            cr.set_line_width(1.4);
            cr.move_to(10.5, 2.5);
            cr.line_to(13.5, 5.5);
            cr.line_to(6.0, 13.0);
            cr.line_to(3.0, 13.0);
            cr.line_to(3.0, 10.0);
            cr.close_path();
            let _ = cr.stroke();
            cr.move_to(3.0, 14.5);
            cr.line_to(13.0, 14.5);
            let _ = cr.stroke();
        }
        SegmentIcon::Branch => {
            cr.set_line_width(1.4);
            cr.arc(4.0, 3.5, 2.0, 0.0, TAU);
            let _ = cr.stroke();
            cr.arc(4.0, 12.5, 2.0, 0.0, TAU);
            let _ = cr.stroke();
            cr.arc(12.0, 5.5, 2.0, 0.0, TAU);
            let _ = cr.stroke();
            cr.move_to(4.0, 5.5);
            cr.line_to(4.0, 10.5);
            let _ = cr.stroke();
            cr.move_to(12.0, 7.5);
            cr.curve_to(12.0, 10.0, 4.0, 9.0, 4.0, 10.5);
            let _ = cr.stroke();
        }
        SegmentIcon::Error => {
            cr.push_group();
            cr.arc(8.0, 8.0, 7.0, 0.0, TAU);
            let _ = cr.fill();
            cr.set_operator(cairo::Operator::Clear);
            cr.set_line_width(1.7);
            cr.move_to(5.5, 5.5);
            cr.line_to(10.5, 10.5);
            let _ = cr.stroke();
            cr.move_to(10.5, 5.5);
            cr.line_to(5.5, 10.5);
            let _ = cr.stroke();
            let _ = cr.pop_group_to_source();
            let _ = cr.paint();
        }
        SegmentIcon::Warning => {
            cr.push_group();
            cr.move_to(8.0, 1.4);
            cr.line_to(15.2, 14.4);
            cr.line_to(0.8, 14.4);
            cr.close_path();
            let _ = cr.fill();
            cr.set_operator(cairo::Operator::Clear);
            cr.set_line_width(1.7);
            cr.move_to(8.0, 6.0);
            cr.line_to(8.0, 9.8);
            let _ = cr.stroke();
            cr.arc(8.0, 12.2, 0.9, 0.0, TAU);
            let _ = cr.fill();
            let _ = cr.pop_group_to_source();
            let _ = cr.paint();
        }
        SegmentIcon::Problem => {
            cr.push_group();
            let pts = [
                (5.2, 1.5),
                (10.8, 1.5),
                (14.5, 5.2),
                (14.5, 10.8),
                (10.8, 14.5),
                (5.2, 14.5),
                (1.5, 10.8),
                (1.5, 5.2),
            ];
            cr.move_to(pts[0].0, pts[0].1);
            for p in &pts[1..] {
                cr.line_to(p.0, p.1);
            }
            cr.close_path();
            let _ = cr.fill();
            cr.set_operator(cairo::Operator::Clear);
            cr.set_line_width(1.7);
            cr.move_to(8.0, 4.8);
            cr.line_to(8.0, 9.0);
            let _ = cr.stroke();
            cr.arc(8.0, 11.4, 0.9, 0.0, TAU);
            let _ = cr.fill();
            let _ = cr.pop_group_to_source();
            let _ = cr.paint();
        }
        SegmentIcon::Notices => {
            draw_segment_icon(cr, SegmentIcon::Problem);
        }
        SegmentIcon::Filetype => {
            cr.set_line_width(1.4);
            cr.move_to(5.0, 4.5);
            cr.line_to(1.8, 8.0);
            cr.line_to(5.0, 11.5);
            let _ = cr.stroke();
            cr.move_to(11.0, 4.5);
            cr.line_to(14.2, 8.0);
            cr.line_to(11.0, 11.5);
            let _ = cr.stroke();
            cr.move_to(9.2, 3.2);
            cr.line_to(6.8, 12.8);
            let _ = cr.stroke();
        }
        SegmentIcon::Mcp => {
            cr.set_line_width(1.4);
            cr.move_to(5.5, 1.5);
            cr.line_to(5.5, 5.0);
            let _ = cr.stroke();
            cr.move_to(10.5, 1.5);
            cr.line_to(10.5, 5.0);
            let _ = cr.stroke();
            cr.move_to(3.5, 5.0);
            cr.line_to(12.5, 5.0);
            cr.line_to(12.5, 7.0);
            cr.arc(8.0, 7.0, 4.5, 0.0, PI);
            cr.close_path();
            let _ = cr.stroke();
            cr.move_to(8.0, 11.5);
            cr.line_to(8.0, 14.5);
            let _ = cr.stroke();
        }
        SegmentIcon::BackgroundAgents => {
            cr.set_line_width(1.4);
            cr.rectangle(5.0, 5.0, 9.0, 9.0);
            let _ = cr.stroke();
            cr.move_to(2.0, 10.5);
            cr.line_to(2.0, 2.0);
            cr.line_to(10.5, 2.0);
            let _ = cr.stroke();
        }
        SegmentIcon::PlanLimit => {
            cr.set_line_width(1.4);
            cr.arc(8.0, 9.0, 6.2, PI * 0.82, PI * 2.18);
            let _ = cr.stroke();
            cr.move_to(8.0, 9.0);
            cr.line_to(12.0, 5.4);
            let _ = cr.stroke();
            cr.arc(8.0, 9.0, 1.3, 0.0, TAU);
            let _ = cr.fill();
        }
        SegmentIcon::Scroll => {
            cr.set_line_width(1.4);
            cr.move_to(8.0, 2.0);
            cr.line_to(8.0, 14.0);
            let _ = cr.stroke();
            cr.move_to(5.0, 5.0);
            cr.line_to(8.0, 2.0);
            cr.line_to(11.0, 5.0);
            let _ = cr.stroke();
            cr.move_to(5.0, 11.0);
            cr.line_to(8.0, 14.0);
            cr.line_to(11.0, 11.0);
            let _ = cr.stroke();
        }
        SegmentIcon::Indent => {
            cr.set_line_width(1.4);
            cr.move_to(2.0, 3.0);
            cr.line_to(14.0, 3.0);
            let _ = cr.stroke();
            cr.move_to(7.5, 6.5);
            cr.line_to(14.0, 6.5);
            let _ = cr.stroke();
            cr.move_to(7.5, 9.5);
            cr.line_to(14.0, 9.5);
            let _ = cr.stroke();
            cr.move_to(2.0, 13.0);
            cr.line_to(14.0, 13.0);
            let _ = cr.stroke();
            cr.move_to(2.0, 5.5);
            cr.line_to(5.0, 8.0);
            cr.line_to(2.0, 10.5);
            let _ = cr.stroke();
        }
        SegmentIcon::MergeConflict => {
            cr.set_line_width(1.4);
            cr.move_to(4.0, 14.0);
            cr.line_to(4.0, 3.0);
            let _ = cr.stroke();
            cr.move_to(2.0, 5.0);
            cr.line_to(4.0, 3.0);
            cr.line_to(6.0, 5.0);
            let _ = cr.stroke();
            cr.move_to(12.0, 14.0);
            cr.curve_to(12.0, 9.5, 4.0, 9.5, 4.0, 6.5);
            let _ = cr.stroke();
        }
        SegmentIcon::Results => {
            cr.set_line_width(1.4);
            for y in [4.0, 8.0, 12.0] {
                cr.arc(2.8, y, 0.9, 0.0, TAU);
                let _ = cr.fill();
                cr.move_to(5.8, y);
                cr.line_to(14.0, y);
                let _ = cr.stroke();
            }
        }
        SegmentIcon::Package => {
            // A closed box seen from above the front edge: lid, body and the tape across the lid.
            cr.set_line_width(1.4);
            cr.move_to(2.0, 5.0);
            cr.line_to(4.5, 2.0);
            cr.line_to(11.5, 2.0);
            cr.line_to(14.0, 5.0);
            cr.close_path();
            let _ = cr.stroke();
            cr.rectangle(2.0, 5.0, 12.0, 9.0);
            let _ = cr.stroke();
            cr.move_to(8.0, 2.0);
            cr.line_to(8.0, 8.0);
            let _ = cr.stroke();
        }
    }
}

fn draw_review_icon(cr: &cairo::Context, icon: ReviewIcon) {
    cr.set_line_width(1.4);
    cr.set_line_cap(cairo::LineCap::Round);
    cr.set_line_join(cairo::LineJoin::Round);
    match icon {
        ReviewIcon::Back => {
            cr.move_to(6.5, 3.5);
            cr.line_to(3.0, 6.5);
            cr.line_to(6.5, 9.5);
            let _ = cr.stroke();
            cr.move_to(3.5, 6.5);
            cr.line_to(9.5, 6.5);
            cr.arc(9.5, 9.75, 3.25, -FRAC_PI_2, FRAC_PI_2);
            cr.line_to(5.5, 13.0);
            let _ = cr.stroke();
        }
        ReviewIcon::Refresh => {
            cr.arc(8.0, 8.0, 5.2, -0.35, 1.75 * PI);
            let _ = cr.stroke();
            cr.move_to(10.5, 2.5);
            cr.line_to(13.5, 5.0);
            cr.line_to(10.5, 7.0);
            let _ = cr.stroke();
        }
        ReviewIcon::Help => {
            cr.arc(8.0, 8.0, 6.2, 0.0, TAU);
            let _ = cr.stroke();
            cr.move_to(6.1, 6.2);
            cr.curve_to(6.1, 4.6, 9.9, 4.6, 9.9, 6.4);
            cr.curve_to(9.9, 7.8, 8.0, 8.0, 8.0, 9.4);
            let _ = cr.stroke();
            cr.arc(8.0, 11.7, 0.8, 0.0, TAU);
            let _ = cr.fill();
        }
    }
}

struct ModelineInner {
    root: gtk::Overlay,
    sizer: gtk::DrawingArea,
    row_box: gtk::Box,
    sink: IntentSink,
    snapshot: RefCell<Option<StatusSnapshot>>,
    theme: RefCell<Option<Theme>>,
    last_width: Cell<i32>,
    refit_pending: Cell<bool>,
    last_needs_you: RefCell<Option<String>>,
    reduce_motion_handler: RefCell<Option<glib::SignalHandlerId>>,
    mcp_card: RefCell<Option<GuiPopoverCard>>,
    mcp_button: RefCell<Option<gtk::Widget>>,
    mcp_popover: RefCell<Option<(gtk::Popover, Rc<Cell<bool>>)>>,
}

impl Drop for ModelineInner {
    fn drop(&mut self) {
        self.teardown_mcp_popover();
        if let Some(handler) = self.reduce_motion_handler.borrow_mut().take()
            && let Some(settings) = gtk::Settings::default()
        {
            settings.disconnect(handler);
        }
    }
}

impl ModelineInner {
    fn teardown_mcp_popover(&self) {
        if let Some((popover, suppressed)) = self.mcp_popover.borrow_mut().take() {
            suppressed.set(true);
            popover.popdown();
            popover.unparent();
        }
    }

    fn sync_mcp_popover(&self) {
        self.teardown_mcp_popover();
        let card_opt = self.mcp_card.borrow().clone();
        let Some(card) = card_opt.filter(|c| c.offer != 0) else {
            return;
        };

        let anchor = self
            .mcp_button
            .borrow()
            .clone()
            .unwrap_or_else(|| self.row_box.clone().upcast());

        let popover = gtk::Popover::new();
        popover.add_css_class("minga-mcp-popover");
        popover.set_has_arrow(true);
        popover.set_autohide(true);
        popover.set_position(gtk::PositionType::Top);
        popover.set_offset(0, -(spacing::XS as i32));
        let content = build_mcp_popover_content(&card, &self.sink);
        popover.set_child(Some(&content));
        popover.set_parent(&anchor);

        let suppressed = Rc::new(Cell::new(false));
        let suppressed_for_closed = Rc::clone(&suppressed);
        let offer = card.offer;
        let sink = self.sink.clone();
        popover.connect_closed(move |_| {
            if suppressed_for_closed.replace(true) {
                return;
            }
            sink.action(GuiAction::SurfaceAction {
                surface_id: MCP_POPOVER_SURFACE_ID,
                offer,
                action_id: b"dismiss".to_vec(),
                row_id: 0,
            });
        });

        let is_mapped = anchor.is_mapped();
        *self.mcp_popover.borrow_mut() = Some((popover, suppressed));
        if is_mapped && let Some((pop, _)) = self.mcp_popover.borrow().as_ref() {
            pop.popup();
        }
    }
    fn current_width(&self) -> f64 {
        let root_w = self.root.width();
        if root_w > 0 {
            return f64::from(root_w);
        }
        let sizer_w = self.sizer.width();
        if sizer_w > 0 {
            return f64::from(sizer_w) + 2.0 * f64::from(spacing::XL);
        }
        INITIAL_WIDTH
    }

    fn clear_row(&self) {
        while let Some(child) = self.row_box.first_child() {
            self.row_box.remove(&child);
        }
    }

    fn rebuild(&self) {
        self.teardown_mcp_popover();
        *self.mcp_button.borrow_mut() = None;
        self.clear_row();
        let snapshot_ref = self.snapshot.borrow();
        let Some(snapshot) = snapshot_ref.as_ref() else {
            self.build_connecting_state();
            return;
        };
        let width = self.current_width();
        if let Some(review) = &snapshot.review {
            self.build_review_row(review, width);
            return;
        }
        let theme_ref = self.theme.borrow();
        let theme = theme_ref.as_ref();
        self.build_modeline_row(snapshot, theme, width);
        drop(theme_ref);
        drop(snapshot_ref);
        self.sync_mcp_popover();
    }

    fn build_connecting_state(&self) {
        let row = gtk::Box::new(gtk::Orientation::Horizontal, spacing::SM as i32);
        row.set_valign(gtk::Align::Center);
        let mark = build_state_mark(SpineState::Waiting);
        mark.add_css_class(&role_class(ColorRole::Waiting));
        let label = gtk::Label::builder()
            .label("Connecting to the editor core\u{2026}")
            .xalign(0.0)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-modeline-body", "minga-muted"])
            .build();
        row.append(&mark);
        row.append(&label);
        row.update_property(&[gtk::accessible::Property::Label(
            "Connecting to the editor core",
        )]);
        self.row_box.append(&row);
    }

    fn build_modeline_row(&self, snapshot: &StatusSnapshot, theme: Option<&Theme>, width: f64) {
        let mut all_segments =
            Vec::with_capacity(snapshot.left_segments.len() + snapshot.right_segments.len());
        all_segments.extend(snapshot.left_segments.iter().cloned());
        all_segments.extend(snapshot.right_segments.iter().cloned());
        let left_count = snapshot.left_segments.len();

        let metrics = PangoMetrics::new(self.row_box.pango_context());
        let fit = compute_row_fit(snapshot, &all_segments, left_count, width, &metrics);

        let left_cluster = self.build_cluster(&fit.segments.left, snapshot.mode, theme);
        self.row_box.append(&left_cluster);

        if fit.echo_width > 2.0 * fit.echo_gap {
            let echo_inner = (fit.echo_width - 2.0 * fit.echo_gap).floor().max(0.0) as i32;
            let echo_gap = fit.echo_gap.round() as i32;
            let center = self.build_center_status(snapshot, f64::from(echo_inner), &metrics);
            let frame = gtk::ScrolledWindow::builder()
                .hscrollbar_policy(gtk::PolicyType::External)
                .vscrollbar_policy(gtk::PolicyType::Never)
                .propagate_natural_width(true)
                .max_content_width(echo_inner)
                .min_content_width(0)
                .valign(gtk::Align::Center)
                .halign(gtk::Align::Start)
                .margin_start(echo_gap)
                .margin_end(echo_gap)
                .child(&center)
                .build();
            self.row_box.append(&frame);
        }

        let spacer = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        spacer.set_hexpand(true);
        self.row_box.append(&spacer);

        if !snapshot.pending_keys.is_empty() {
            let pending = gtk::Label::builder()
                .label(&snapshot.pending_keys)
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::End)
                .valign(gtk::Align::Center)
                .css_classes(["minga-modeline-pending"])
                .build();
            let pending_w = (fit.pending_width - f64::from(spacing::MD))
                .max(0.0)
                .floor() as i32;
            pending.set_width_request(pending_w);
            pending.set_margin_end(spacing::MD as i32);
            pending.set_tooltip_text(Some(&format!("Pending keys: {}", snapshot.pending_keys)));
            pending.update_property(&[gtk::accessible::Property::Label(&format!(
                "Pending keys {}",
                snapshot.pending_keys
            ))]);
            self.row_box.append(&pending);
        }

        let right_cluster = self.build_cluster(&fit.segments.right, snapshot.mode, theme);
        self.row_box.append(&right_cluster);

        if let Some(target) = fit.more_target {
            let title = if target == "inspect_modeline" {
                "Inspect modeline"
            } else {
                "Inspect modeline and notice"
            };
            let label = gtk::Label::builder()
                .label("More \u{203a}")
                .valign(gtk::Align::Center)
                .css_classes(["minga-modeline-body", "minga-modeline-fg"])
                .build();
            let button = self.make_command_button(&target, label.upcast(), false);
            button.set_margin_start(spacing::MD as i32);
            let tooltip = if target == "inspect_modeline" && !snapshot.inspection_key.is_empty() {
                format!("{title} \u{b7} {}", snapshot.inspection_key)
            } else {
                title.to_string()
            };
            button.set_tooltip_text(Some(&tooltip));
            button.update_property(&[gtk::accessible::Property::Label(title)]);
            if target == "inspect_modeline" && !snapshot.inspection_key.is_empty() {
                button.update_property(&[gtk::accessible::Property::Description(&format!(
                    "Press {}",
                    snapshot.inspection_key
                ))]);
            }
            self.row_box.append(&button);
        }
    }

    fn build_cluster(&self, fitted: &[Fitted<'_>], mode: u8, theme: Option<&Theme>) -> gtk::Box {
        let cluster = gtk::Box::new(gtk::Orientation::Horizontal, spacing::MD as i32);
        cluster.set_valign(gtk::Align::Fill);
        for item in fitted {
            cluster.append(&self.build_segment_widget(item.segment, item.compact, mode, theme));
        }
        cluster
    }

    fn build_segment_widget(
        &self,
        segment: &Segment,
        compact: bool,
        mode: u8,
        theme: Option<&Theme>,
    ) -> gtk::Widget {
        let inner: gtk::Widget = if segment.kind == "mode" {
            let (bg, fg) = resolve_mode_colors(mode, theme);
            build_mode_pill(&segment.text, bg, fg)
        } else if segment.is_compact_mcp_icon() {
            let icon_area = build_icon_area(
                |cr| draw_segment_icon_variant(cr, SegmentIcon::Mcp, false),
                MARK_SIZE as i32,
            );
            icon_area.add_css_class(&role_class(ColorRole::Done));
            icon_area.set_halign(gtk::Align::Center);
            icon_area.set_valign(gtk::Align::Center);
            icon_area.upcast()
        } else {
            let row = gtk::Box::new(gtk::Orientation::Horizontal, spacing::SM as i32);
            row.set_valign(gtk::Align::Center);
            let mark_fg = resolve_segment_foreground(segment);
            let label_fg = resolve_label_foreground(segment);

            if let Some(state) = segment.state {
                let mark = build_state_mark(state);
                mark.add_css_class(&role_class(state.token().role));
                row.append(&mark);
            } else if let Some(icon) = SegmentIcon::from_name(&segment.icon) {
                let emphasized_icon = match icon {
                    SegmentIcon::Notices => segment.drop == 0,
                    SegmentIcon::Mcp => segment.is_mcp_control(),
                    _ => false,
                };
                let icon_area = match icon_color_kind_for_segment(icon, segment) {
                    IconColorKind::Role(role) => {
                        let area = build_icon_area(
                            move |cr| draw_segment_icon_variant(cr, icon, emphasized_icon),
                            MARK_SIZE as i32,
                        );
                        area.add_css_class(&role_class(role));
                        area
                    }
                    IconColorKind::InheritSegment => match mark_fg {
                        SegmentForeground::Role(role) => {
                            let area = build_icon_area(
                                move |cr| draw_segment_icon_variant(cr, icon, emphasized_icon),
                                MARK_SIZE as i32,
                            );
                            area.add_css_class(&role_class(role));
                            area
                        }
                        SegmentForeground::BeamRgb(rgb) => build_icon_area_with_color(
                            move |cr| draw_segment_icon_variant(cr, icon, emphasized_icon),
                            MARK_SIZE as i32,
                            Some(rgb),
                        ),
                    },
                };
                row.append(&icon_area);
            }

            let words = segment.words(compact);
            let (display_words, is_unsaved) = split_unsaved_marker(words, &segment.kind);
            if !display_words.is_empty() {
                let word_label = gtk::Label::builder()
                    .label(display_words)
                    .single_line_mode(true)
                    .valign(gtk::Align::Center)
                    .build();
                if segment.is_primary() {
                    word_label.add_css_class("minga-modeline-primary");
                } else {
                    word_label.add_css_class("minga-modeline-body");
                    if segment.is_bold() || segment.is_mcp_control() {
                        word_label.add_css_class("minga-semibold");
                    }
                }
                if segment.is_underline() {
                    word_label.add_css_class("minga-underline");
                }
                if segment.is_italic() {
                    word_label.add_css_class("minga-italic");
                }
                match label_fg {
                    SegmentForeground::Role(ColorRole::Text) => {
                        word_label.add_css_class("minga-modeline-fg")
                    }
                    SegmentForeground::Role(role) => word_label.add_css_class(&role_class(role)),
                    SegmentForeground::BeamRgb(rgb) => {
                        apply_fg_attr(&word_label, display_words, rgb)
                    }
                }
                row.append(&word_label);
            }
            if is_unsaved {
                let fixed_rgb = match label_fg {
                    SegmentForeground::BeamRgb(rgb) => Some(rgb),
                    SegmentForeground::Role(_) => None,
                };
                let dot = build_icon_area_with_color(
                    |cr| {
                        cr.arc(8.0, 8.0, 7.2, 0.0, TAU);
                        let _ = cr.fill();
                    },
                    5,
                    fixed_rgb,
                );
                dot.add_css_class("minga-modeline-unsaved-dot");
                if let SegmentForeground::Role(role) = label_fg {
                    if role == ColorRole::Text {
                        dot.add_css_class("minga-modeline-fg");
                    } else {
                        dot.add_css_class(&role_class(role));
                    }
                }
                row.append(&dot);
            }

            if !compact && !segment.detail.is_empty() {
                let detail_label = gtk::Label::builder()
                    .label(&segment.detail)
                    .single_line_mode(true)
                    .valign(gtk::Align::Center)
                    .css_classes(["minga-modeline-body", "minga-muted"])
                    .build();
                row.append(&detail_label);
            }
            row.upcast()
        };

        let widget: gtk::Widget = if segment.command.is_empty() {
            inner
        } else {
            let btn = self.make_command_button(&segment.command, inner, segment.kind == "mode");
            if segment.is_compact_mcp_icon() {
                btn.add_css_class("minga-modeline-mcp-icon-btn");
                btn.set_size_request(MCP_ICON_HIT_WIDTH as i32, spacing::SECTION as i32);
            }
            btn
        };

        if segment.kind == "mcp" {
            *self.mcp_button.borrow_mut() = Some(widget.clone());
        }

        let tooltip = segment.tooltip();
        if !tooltip.is_empty() {
            widget.set_tooltip_text(Some(&tooltip));
        }
        let acc_label = segment.accessibility_label();
        if !acc_label.is_empty() {
            widget.update_property(&[gtk::accessible::Property::Label(acc_label)]);
        }
        if let Some(hint) = segment.accessibility_hint() {
            widget.update_property(&[gtk::accessible::Property::Description(&hint)]);
        }
        widget
    }

    fn make_command_button(
        &self,
        command: &str,
        child: gtk::Widget,
        is_mode_pill: bool,
    ) -> gtk::Widget {
        let button = gtk::Button::new();
        button.add_css_class("minga-modeline-btn");
        if is_mode_pill {
            button.add_css_class("minga-mode-pill-btn");
        }
        button.set_focus_on_click(false);
        button.set_can_focus(false);
        button.set_cursor_from_name(Some("pointer"));
        button.set_child(Some(&child));
        let sink = self.sink.clone();
        let command_bytes = command.as_bytes().to_vec();
        button.connect_clicked(move |_| {
            sink.action(GuiAction::ExecuteCommand {
                name: command_bytes.clone(),
            });
        });
        button.upcast()
    }

    fn build_center_status(
        &self,
        snapshot: &StatusSnapshot,
        width: f64,
        metrics: &dyn TextMetrics,
    ) -> gtk::Box {
        let box_row = gtk::Box::new(gtk::Orientation::Horizontal, spacing::XS as i32);
        box_row.set_valign(gtk::Align::Center);
        if let Some(reg) = snapshot.macro_register {
            let dot = gtk::Box::new(gtk::Orientation::Horizontal, 0);
            dot.add_css_class("minga-recording-dot");
            dot.set_valign(gtk::Align::Center);
            let text = gtk::Label::builder()
                .label(format!("recording @{reg}"))
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::End)
                .valign(gtk::Align::Center)
                .css_classes(["minga-modeline-body", "minga-muted"])
                .build();
            box_row.append(&dot);
            box_row.append(&text);
            return box_row;
        }

        if snapshot.message.is_empty() {
            return box_row;
        }

        let has_actions = !snapshot.message_actions.is_empty();
        let is_restored = snapshot.message.starts_with("Restored ");
        let display_message = display_notice_message(&snapshot.message, width, metrics);
        let message_label = gtk::Label::builder()
            .label(display_message.as_ref())
            .single_line_mode(true)
            .ellipsize(if has_actions && !is_restored {
                pango::EllipsizeMode::Middle
            } else {
                pango::EllipsizeMode::End
            })
            .valign(gtk::Align::Center)
            .css_classes([
                "minga-modeline-body",
                if has_actions {
                    "minga-modeline-fg"
                } else {
                    "minga-modeline-echo"
                },
            ])
            .build();

        if let Some(first) = snapshot.message_actions.first() {
            let details_cmd = format!("notice_details:{}", first.id);
            let fit = fit_notice(snapshot, width, metrics);
            match fit {
                NoticeFit::Labels | NoticeFit::Keys => {
                    let msg_btn =
                        self.make_command_button(&details_cmd, message_label.upcast(), false);
                    msg_btn.set_tooltip_text(Some(&format!(
                        "Inspect notice and next steps: {}",
                        snapshot.message
                    )));
                    msg_btn.update_property(&[
                        gtk::accessible::Property::Label(&snapshot.message),
                        gtk::accessible::Property::Description("Inspect notice and next steps"),
                    ]);
                    box_row.append(&msg_btn);
                    self.append_notice_actions(
                        &box_row,
                        &snapshot.message_actions,
                        fit == NoticeFit::Labels,
                    );
                }
                NoticeFit::Details => {
                    let inner = gtk::Box::new(gtk::Orientation::Horizontal, spacing::XS as i32);
                    inner.set_valign(gtk::Align::Center);
                    let min_msg = metrics.text_width(
                        "Actions\u{2026}",
                        TypeStep::Body,
                        pango::Weight::Normal,
                        false,
                    ) + f64::from(spacing::XS)
                        + metrics.text_width(
                            "\u{2026}",
                            TypeStep::Body,
                            pango::Weight::Normal,
                            false,
                        );
                    if width >= min_msg {
                        inner.append(&message_label);
                    }
                    let actions_lbl = gtk::Label::builder()
                        .label("Actions\u{2026}")
                        .single_line_mode(true)
                        .valign(gtk::Align::Center)
                        .css_classes(["minga-modeline-body"])
                        .build();
                    actions_lbl.add_css_class(&role_class(ColorRole::Focus));
                    inner.append(&actions_lbl);
                    let btn = self.make_command_button(&details_cmd, inner.upcast(), false);
                    btn.set_tooltip_text(Some(&format!(
                        "Inspect notice and next steps: {}",
                        snapshot.message
                    )));
                    btn.update_property(&[gtk::accessible::Property::Label(&format!(
                        "Inspect notice and next steps: {}",
                        snapshot.message
                    ))]);
                    box_row.append(&btn);
                }
            }
        } else {
            box_row.append(&message_label);
        }
        box_row
    }

    fn append_notice_actions(
        &self,
        container: &gtk::Box,
        actions: &[MessageAction],
        show_words: bool,
    ) {
        let dot_margin = (spacing::MD - spacing::XS) as i32;
        for action in actions {
            let dot = gtk::Label::builder()
                .label("\u{b7}")
                .valign(gtk::Align::Center)
                .css_classes(["minga-modeline-body", "minga-muted"])
                .build();
            dot.set_margin_start(dot_margin);
            dot.set_margin_end(dot_margin);
            container.append(&dot);

            let content = gtk::Box::new(gtk::Orientation::Horizontal, spacing::XS as i32);
            content.set_valign(gtk::Align::Center);
            if !action.key.is_empty() {
                let key_lbl = gtk::Label::builder()
                    .label(&action.key)
                    .single_line_mode(true)
                    .valign(gtk::Align::Center)
                    .css_classes(["minga-modeline-action-key"])
                    .build();
                content.append(&key_lbl);
            }
            if show_words || action.key.is_empty() {
                let word_lbl = gtk::Label::builder()
                    .label(&action.label)
                    .single_line_mode(true)
                    .valign(gtk::Align::Center)
                    .css_classes(["minga-modeline-body", "minga-modeline-fg"])
                    .build();
                content.append(&word_lbl);
            }

            let btn = self.make_command_button(&action.id, content.upcast(), false);
            let tooltip = if action.key.is_empty() {
                action.label.clone()
            } else {
                format!("{} \u{b7} {}", action.label, action.key)
            };
            let acc_label = if action.key.is_empty() {
                action.label.clone()
            } else {
                format!("{}, {}", action.label, action.key)
            };
            btn.set_tooltip_text(Some(&tooltip));
            btn.update_property(&[gtk::accessible::Property::Label(&acc_label)]);
            container.append(&btn);
        }
    }

    fn build_review_row(&self, review: &ReviewSnapshot, width: f64) {
        let compact = width < 420.0;
        let tight = width < 240.0;

        let row = gtk::Box::new(gtk::Orientation::Horizontal, spacing::XS as i32);
        row.set_valign(gtk::Align::Center);

        let text = match (compact, review.stale) {
            (true, true) => "RO \u{b7} Stale",
            (true, false) => "RO \u{b7} Current",
            (false, true) => "Read-only \u{b7} Stale",
            (false, false) => "Read-only \u{b7} Current",
        };
        let acc = if review.stale {
            "Read-only Review, stale"
        } else {
            "Read-only Review, current"
        };
        let lbl = gtk::Label::builder()
            .label(text)
            .single_line_mode(true)
            .valign(gtk::Align::Center)
            .css_classes(["minga-modeline-body", "minga-modeline-fg"])
            .build();
        lbl.update_property(&[gtk::accessible::Property::Label(acc)]);
        row.append(&lbl);

        let buttons = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        buttons.set_valign(gtk::Align::Center);

        let back_btn = self.make_review_button(
            "Back to chat",
            Some(ReviewIcon::Back),
            "Back to chat",
            None,
            compact,
            tight,
            true,
            {
                let sink = self.sink.clone();
                let generation = review.generation;
                let item_id = review.item_id.clone();
                move || {
                    sink.action(GuiAction::SemanticItemActivate {
                        activation: SemanticActivation::ReviewBackToChat,
                        generation,
                        item_id: item_id.clone(),
                    });
                }
            },
        );
        buttons.append(&back_btn);

        let latest_acc = format!("Review latest changes in {}", review.path);
        let latest_btn = self.make_review_button(
            "Review latest",
            Some(ReviewIcon::Refresh),
            &latest_acc,
            None,
            compact,
            tight,
            review.stale,
            {
                let sink = self.sink.clone();
                let generation = review.generation;
                let item_id = review.item_id.clone();
                move || {
                    sink.action(GuiAction::SemanticItemActivate {
                        activation: SemanticActivation::ReviewReviewFile,
                        generation,
                        item_id: item_id.clone(),
                    });
                }
            },
        );
        buttons.append(&latest_btn);

        let help_btn = self.make_review_button(
            "Help",
            Some(ReviewIcon::Help),
            "Agent help",
            None,
            compact,
            tight,
            true,
            {
                let sink = self.sink.clone();
                move || {
                    sink.action(GuiAction::ExecuteCommand {
                        name: b"agent_toggle_help".to_vec(),
                    });
                }
            },
        );
        buttons.append(&help_btn);

        row.append(&buttons);

        if width >= 560.0 && !review.path.is_empty() {
            let path_lbl = gtk::Label::builder()
                .label(&review.path)
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::Middle)
                .valign(gtk::Align::Center)
                .css_classes(["minga-modeline-body", "minga-muted"])
                .build();
            row.append(&path_lbl);
        }

        let spacer = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        spacer.set_hexpand(true);
        row.append(&spacer);

        self.row_box.append(&row);
    }

    #[allow(clippy::too_many_arguments)]
    fn make_review_button(
        &self,
        title: &str,
        icon: Option<ReviewIcon>,
        accessibility: &str,
        key: Option<&str>,
        compact: bool,
        tight: bool,
        enabled: bool,
        on_click: impl Fn() + 'static,
    ) -> gtk::Button {
        let button = gtk::Button::new();
        button.add_css_class("minga-review-btn");
        button.set_focus_on_click(false);
        button.set_can_focus(false);
        button.set_sensitive(enabled);
        if enabled {
            button.set_cursor_from_name(Some("pointer"));
        }

        if tight
            && let Some(k) = key
            && k.chars().count() == 1
        {
            button.add_css_class("minga-review-icon");
            button.set_size_request(REVIEW_ICON_BUTTON_SIZE, REVIEW_ICON_BUTTON_SIZE);
            let lbl = gtk::Label::builder()
                .label(k)
                .single_line_mode(true)
                .valign(gtk::Align::Center)
                .build();
            button.set_child(Some(&lbl));
        } else if compact && let Some(icon) = icon {
            button.add_css_class("minga-review-icon");
            button.set_size_request(REVIEW_ICON_BUTTON_SIZE, REVIEW_ICON_BUTTON_SIZE);
            let area = build_icon_area(move |cr| draw_review_icon(cr, icon), 14);
            button.set_child(Some(&area));
        } else {
            if compact {
                button.add_css_class("minga-review-compact");
            }
            let lbl = gtk::Label::builder()
                .label(title)
                .single_line_mode(true)
                .valign(gtk::Align::Center)
                .build();
            button.set_child(Some(&lbl));
        }

        button.set_tooltip_text(Some(accessibility));
        button.update_property(&[gtk::accessible::Property::Label(accessibility)]);
        button.connect_clicked(move |_| on_click());
        button
    }
}

pub struct Modeline {
    inner: Rc<ModelineInner>,
}

impl Modeline {
    pub fn new(sink: IntentSink) -> Modeline {
        let root = gtk::Overlay::builder()
            .hexpand(true)
            .vexpand(false)
            .valign(gtk::Align::End)
            .css_classes(["minga-modeline"])
            .build();
        let sizer = gtk::DrawingArea::builder()
            .hexpand(true)
            .vexpand(false)
            .width_request(0)
            .height_request(spacing::SECTION as i32)
            .can_target(false)
            .build();
        let row_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(0)
            .hexpand(true)
            .vexpand(true)
            .valign(gtk::Align::Fill)
            .overflow(gtk::Overflow::Hidden)
            .build();
        root.set_child(Some(&sizer));
        root.add_overlay(&row_box);

        let inner = Rc::new(ModelineInner {
            root,
            sizer,
            row_box,
            sink,
            snapshot: RefCell::new(None),
            theme: RefCell::new(None),
            last_width: Cell::new(0),
            refit_pending: Cell::new(false),
            last_needs_you: RefCell::new(None),
            reduce_motion_handler: RefCell::new(None),
            mcp_card: RefCell::new(None),
            mcp_button: RefCell::new(None),
            mcp_popover: RefCell::new(None),
        });

        let weak = Rc::downgrade(&inner);
        inner.sizer.connect_resize(move |_, _, _| {
            let Some(inner) = weak.upgrade() else { return };
            let w = inner.current_width().round() as i32;
            if w != inner.last_width.get() && !inner.refit_pending.get() {
                inner.refit_pending.set(true);
                let weak_idle = Rc::downgrade(&inner);
                glib::idle_add_local_once(move || {
                    if let Some(inner) = weak_idle.upgrade() {
                        inner.refit_pending.set(false);
                        inner.last_width.set(inner.current_width().round() as i32);
                        inner.rebuild();
                    }
                });
            }
        });

        let weak_motion = Rc::downgrade(&inner);
        let handler = style::watch_reduce_motion(move |_| {
            if let Some(inner) = weak_motion.upgrade() {
                inner.rebuild();
            }
        });
        *inner.reduce_motion_handler.borrow_mut() = handler;

        inner.rebuild();
        Modeline { inner }
    }
}

impl Surface for Modeline {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::Modeline
    }

    fn widget(&self) -> gtk::Widget {
        self.inner.root.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        let next_snapshot = model.chrome.status_bar().map(StatusSnapshot::from_wire);
        let next_theme = model.committed.theme();
        let next_mcp_card = model
            .chrome
            .popover_card(PopoverCardSurface::McpStatus, 0)
            .map(|held| held.card.clone());

        let prev_needs_you = self.inner.last_needs_you.borrow().clone();
        let cur_needs_you = next_snapshot
            .as_ref()
            .and_then(|s| s.needs_you_label())
            .map(ToOwned::to_owned);
        if let Some(announcement) =
            needs_you_announcement(prev_needs_you.as_deref(), cur_needs_you.as_deref())
        {
            self.inner
                .root
                .announce(&announcement, gtk::AccessibleAnnouncementPriority::Medium);
        }
        *self.inner.last_needs_you.borrow_mut() = cur_needs_you;

        let snapshot_changed = *self.inner.snapshot.borrow() != next_snapshot;
        let theme_changed = self.inner.theme.borrow().as_ref() != Some(next_theme);
        let mcp_card_changed = *self.inner.mcp_card.borrow() != next_mcp_card;
        if !snapshot_changed && !theme_changed && !mcp_card_changed {
            return;
        }

        *self.inner.mcp_card.borrow_mut() = next_mcp_card;
        if !snapshot_changed && !theme_changed && mcp_card_changed {
            self.inner.sync_mcp_popover();
            return;
        }

        *self.inner.snapshot.borrow_mut() = next_snapshot;
        *self.inner.theme.borrow_mut() = Some(next_theme.clone());
        self.inner
            .last_width
            .set(self.inner.current_width().round() as i32);
        self.inner.rebuild();
    }
}

fn build_mcp_popover_content(card: &GuiPopoverCard, sink: &IntentSink) -> gtk::Box {
    let root = gtk::Box::new(gtk::Orientation::Vertical, 0);
    root.add_css_class("minga-mcp-popover-card");

    let header = gtk::Box::new(gtk::Orientation::Horizontal, spacing::MD as i32);
    header.add_css_class("minga-mcp-popover-header");
    let title = gtk::Label::builder()
        .label(String::from_utf8_lossy(&card.title).into_owned())
        .xalign(0.0)
        .hexpand(true)
        .valign(gtk::Align::Center)
        .css_classes(["minga-mcp-popover-title"])
        .build();
    header.append(&title);

    if !card.badge.is_empty() {
        let is_control = card
            .blocks
            .iter()
            .any(|b| b.kind == PopoverBlockKind::Paragraph && b.tone == PopoverTone::Warning);
        let badge = gtk::Label::builder()
            .label(String::from_utf8_lossy(&card.badge).into_owned())
            .valign(gtk::Align::Center)
            .css_classes([
                "minga-mcp-popover-badge",
                if is_control {
                    "minga-role-warning"
                } else {
                    "minga-role-done"
                },
            ])
            .build();
        header.append(&badge);
    }
    root.append(&header);

    let body = gtk::Box::new(gtk::Orientation::Vertical, spacing::MD as i32);
    body.add_css_class("minga-mcp-popover-body");
    for block in &card.blocks {
        match block.kind {
            PopoverBlockKind::Paragraph => {
                let lbl = gtk::Label::builder()
                    .label(String::from_utf8_lossy(&block.text).into_owned())
                    .xalign(0.0)
                    .wrap(true)
                    .max_width_chars(38)
                    .build();
                if block.tone == PopoverTone::Warning {
                    lbl.add_css_class("minga-mcp-popover-warning");
                }
                body.append(&lbl);
            }
            PopoverBlockKind::KeyValue => {
                let row = gtk::Box::new(gtk::Orientation::Horizontal, spacing::LG as i32);
                let key = gtk::Label::builder()
                    .label(String::from_utf8_lossy(&block.label).into_owned())
                    .xalign(0.0)
                    .css_classes(["minga-mcp-popover-kv-key"])
                    .build();
                let val = gtk::Label::builder()
                    .label(String::from_utf8_lossy(&block.text).into_owned())
                    .xalign(1.0)
                    .hexpand(true)
                    .wrap(true)
                    .max_width_chars(28)
                    .css_classes(["minga-mcp-popover-kv-val"])
                    .build();
                row.append(&key);
                row.append(&val);
                body.append(&row);
            }
            _ => {}
        }
    }
    root.append(&body);

    let footer_actions: Vec<_> = card
        .actions
        .iter()
        .filter(|a| a.action_id != b"dismiss")
        .collect();
    if !footer_actions.is_empty() {
        let footer = gtk::Box::new(gtk::Orientation::Horizontal, spacing::MD as i32);
        footer.add_css_class("minga-mcp-popover-footer");
        let spacer = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        spacer.set_hexpand(true);

        for (idx, action) in footer_actions.iter().enumerate() {
            if idx == footer_actions.len().saturating_sub(1) && footer_actions.len() > 1 {
                footer.append(&spacer);
            }
            let btn = gtk::Button::new();
            btn.add_css_class("minga-mcp-popover-action");
            btn.set_valign(gtk::Align::Center);
            btn.set_focus_on_click(false);
            btn.set_cursor_from_name(Some("pointer"));
            let btn_row = gtk::Box::new(gtk::Orientation::Horizontal, spacing::MD as i32);
            let label = gtk::Label::builder()
                .label(String::from_utf8_lossy(&action.label).into_owned())
                .single_line_mode(true)
                .build();
            btn_row.append(&label);
            if !action.key.is_empty() {
                let key = gtk::Label::builder()
                    .label(String::from_utf8_lossy(&action.key).into_owned())
                    .single_line_mode(true)
                    .css_classes(["minga-mcp-popover-action-key"])
                    .build();
                btn_row.append(&key);
            }
            btn.set_child(Some(&btn_row));
            if !action.accessibility_label.is_empty() {
                btn.update_property(&[gtk::accessible::Property::Label(&String::from_utf8_lossy(
                    &action.accessibility_label,
                ))]);
            }
            let sink = sink.clone();
            let offer = card.offer;
            let action_id = action.action_id.clone();
            btn.connect_clicked(move |_| {
                sink.action(GuiAction::SurfaceAction {
                    surface_id: MCP_POPOVER_SURFACE_ID,
                    offer,
                    action_id: action_id.clone(),
                    row_id: 0,
                });
            });
            footer.append(&btn);
        }
        root.append(&footer);
    }

    root
}

fn split_unsaved_marker<'a>(text: &'a str, kind: &str) -> (&'a str, bool) {
    if kind == "filename"
        && let Some(stripped) = text.strip_suffix(" \u{25cf}")
    {
        return (stripped, true);
    }
    (text, false)
}

fn display_notice_message<'a>(
    message: &'a str,
    available_width: f64,
    metrics: &dyn TextMetrics,
) -> std::borrow::Cow<'a, str> {
    if !message.starts_with("Restored ") {
        return std::borrow::Cow::Borrowed(message);
    }
    let full_w = metrics.text_width(message, TypeStep::Body, pango::Weight::Normal, false);
    if full_w <= available_width {
        return std::borrow::Cow::Borrowed(message);
    }
    let without_qualifier = message.split(" \u{00b7} ").next().unwrap_or(message);
    let trimmed_w = metrics.text_width(
        without_qualifier,
        TypeStep::Body,
        pango::Weight::Normal,
        false,
    );
    if trimmed_w <= available_width {
        return std::borrow::Cow::Borrowed(without_qualifier);
    }
    if let Some((head, _)) = without_qualifier.split_once(" from last time") {
        return std::borrow::Cow::Borrowed(head);
    }
    std::borrow::Cow::Borrowed(without_qualifier)
}

#[cfg(test)]
mod tests {
    use super::*;
    use minga_model::{FrameEnd, Model, Status};
    use minga_reference::bugs::text_window;
    use minga_reference::build::theme;
    use minga_reference::frame::Frame as ReferenceFrame;
    use minga_reference::generate::full_window;
    use minga_reference::state::StoreMode;
    use minga_wire::Command;
    use minga_wire::generated::messages::{
        EmptyListAction, GuiSearchState, GuiStatusBarIdentity, GuiStatusBarMessage,
        GuiStatusBarPendingKeys, GuiStatusBarRecording, GuiStatusBarReview,
    };
    use minga_wire::hand::gui_status_bar::{
        Modeline as WireModeline, ModelineSegment as WireSegment, ReviewConflict,
        ReviewConflictKeys,
    };

    use crate::shell::chrome::Chrome;

    struct FixedMetrics;

    impl TextMetrics for FixedMetrics {
        fn text_width(
            &self,
            text: &str,
            step: TypeStep,
            _weight: pango::Weight,
            _mono: bool,
        ) -> f64 {
            let char_w = if step == TypeStep::Emphasis { 8.0 } else { 7.0 };
            text.chars().count() as f64 * char_w
        }
    }

    fn seg(kind: &str, text: &str) -> Segment {
        Segment {
            kind: kind.to_string(),
            fg: 0,
            bg: 0,
            attrs: 0,
            text: text.to_string(),
            command: String::new(),
            drop: 0,
            state: None,
            compact: None,
            key: String::new(),
            label: String::new(),
            icon: String::new(),
            detail: String::new(),
        }
    }

    #[test]
    fn drop_ranks_collapse_compact_and_drop_non_compact_in_order() {
        let mut minga = seg("minga", "Minga here 2/3");
        minga.drop = 5;
        minga.state = Some(SpineState::Working);
        minga.compact = Some("2/3".to_string());

        let mut git = seg("git", "main");
        git.drop = 4;
        git.icon = "branch".to_string();

        let mut filetype = seg("filetype", "Elixir");
        filetype.drop = 2;
        filetype.icon = "filetype".to_string();

        let mut position = seg("position", "Ln 240, Col 31");
        position.drop = 3;

        let all = vec![
            seg("mode", "NORMAL"),
            seg("filename", "chrome_state.ex"),
            git,
            minga,
            filetype,
            position,
        ];
        let metrics = FixedMetrics;
        let measure = |s: &Segment, c: bool| measure_segment(&metrics, s, c);

        // Wide enough for all 6 segments.
        let wide = fit_segments(&all, 4, 800.0, 800.0, 8.0, &measure);
        assert_eq!(
            wide.kinds(),
            ["mode", "filename", "git", "minga", "filetype", "position"]
        );
        assert!(wide.left.iter().all(|f| !f.compact));

        // Narrower: filetype (drop 2) drops first, then position (drop 3), then git (drop 4).
        let medium = fit_segments(&all, 4, 340.0, 340.0, 8.0, &measure);
        assert_eq!(medium.kinds(), ["mode", "filename", "minga"]);
        assert!(!medium.left[2].compact);

        // Tighter: minga (drop 5) collapses to its compact form instead of dropping.
        let compact = fit_segments(&all, 4, 240.0, 240.0, 8.0, &measure);
        assert_eq!(compact.kinds(), ["mode", "filename", "minga"]);
        assert!(compact.left[2].compact);
    }

    #[test]
    fn empty_compact_flag_keeps_segment_as_mark_alone() {
        let wire_seg = WireSegment {
            name: b"minga".to_vec(),
            text: b"Minga working".to_vec(),
            drop: 5,
            flags: 0x01,
            state: 1,
            compact: Vec::new(),
            ..WireSegment::default()
        };
        let parsed = Segment::from_wire(&wire_seg);
        assert_eq!(parsed.compact.as_deref(), Some(""));

        let all = vec![seg("mode", "NORMAL"), seg("filename", "a.ex"), parsed];
        let metrics = FixedMetrics;
        let measure = |s: &Segment, c: bool| measure_segment(&metrics, s, c);
        let fitted = fit_segments(&all, 3, 130.0, 130.0, 8.0, &measure);
        assert_eq!(fitted.kinds(), ["mode", "filename", "minga"]);
        assert!(fitted.left[2].compact);
        assert_eq!(fitted.left[2].segment.words(true), "");
    }

    #[test]
    fn rank_zero_compact_triggers_when_exceeding_essential_width() {
        let mut file = seg("filename", "chrome_state.ex");
        file.detail = "lib/minga_editor/session".to_string();
        file.icon = "file".to_string();
        file.compact = Some("chrome_state.ex".to_string());

        let all = vec![seg("mode", "NORMAL"), file];
        let metrics = FixedMetrics;
        let measure = |s: &Segment, c: bool| measure_segment(&metrics, s, c);
        let fitted = fit_segments(&all, 2, 500.0, 220.0, 8.0, &measure);
        assert!(fitted.left[1].compact);
    }

    #[test]
    fn narrow_overflow_shows_whole_prefix_and_more_control() {
        let mut file = seg("filename", "very_long_filename_in_narrow_window.ex");
        file.icon = "file".to_string();
        let snap = StatusSnapshot {
            mode: 0,
            left_segments: vec![seg("mode", "NORMAL"), file],
            right_segments: vec![seg("position", "Ln 1, Col 1")],
            inspection_key: "SPC h m".to_string(),
            message: String::new(),
            message_actions: Vec::new(),
            macro_register: None,
            pending_keys: String::new(),
            review: None,
        };
        let mut all = snap.left_segments.clone();
        all.extend(snap.right_segments.clone());
        let fit = compute_row_fit(&snap, &all, 2, 180.0, &FixedMetrics);
        assert_eq!(fit.more_target.as_deref(), Some("inspect_modeline"));
        assert_eq!(fit.segments.kinds(), ["mode"]);
    }

    #[test]
    fn narrow_overflow_preserves_needs_you_after_long_filename() {
        let mut file = seg("filename", "very_long_filename_in_narrow_window.ex");
        file.icon = "file".to_string();
        let mut needs_you = seg("needs_you", "1 needs you");
        needs_you.compact = Some("1".to_string());
        needs_you.state = Some(SpineState::NeedsYou);
        let snap = StatusSnapshot {
            mode: 0,
            left_segments: vec![seg("mode", "NORMAL"), file, needs_you],
            right_segments: vec![seg("position", "Ln 1, Col 1")],
            inspection_key: "SPC h m".to_string(),
            message: String::new(),
            message_actions: Vec::new(),
            macro_register: None,
            pending_keys: String::new(),
            review: None,
        };
        let mut all = snap.left_segments.clone();
        all.extend(snap.right_segments.clone());
        let fit = compute_row_fit(&snap, &all, 3, 220.0, &FixedMetrics);
        assert_eq!(fit.more_target.as_deref(), Some("inspect_modeline"));
        assert_eq!(fit.segments.kinds(), ["mode", "needs_you"]);
    }

    #[test]
    fn notice_actions_fit_labels_then_keys_then_actions_overflow() {
        let snap = StatusSnapshot {
            mode: 0,
            left_segments: vec![seg("mode", "NORMAL"), seg("filename", "a.ex")],
            right_segments: Vec::new(),
            inspection_key: String::new(),
            message: "No code actions at 3:7".to_string(),
            message_actions: vec![MessageAction {
                id: "ask_minga".to_string(),
                key: "SPC a ?".to_string(),
                label: "Ask Minga".to_string(),
            }],
            macro_register: None,
            pending_keys: String::new(),
            review: None,
        };
        assert_eq!(fit_notice(&snap, 500.0, &FixedMetrics), NoticeFit::Labels);
        assert_eq!(fit_notice(&snap, 120.0, &FixedMetrics), NoticeFit::Keys);
        assert_eq!(fit_notice(&snap, 40.0, &FixedMetrics), NoticeFit::Details);

        // Very narrow bar with notice actions routes More to inspect_modeline_notice:<id>.
        let mut all = snap.left_segments.clone();
        all.extend(snap.right_segments.clone());
        let row_fit = compute_row_fit(&snap, &all, 2, 160.0, &FixedMetrics);
        assert_eq!(
            row_fit.more_target.as_deref(),
            Some("inspect_modeline_notice:ask_minga")
        );
    }

    #[test]
    fn snapshot_extracts_inspection_key_recording_review_and_conflict_keys() {
        let bar = GuiStatusBar {
            identity: Some(GuiStatusBarIdentity {
                content_kind: 0,
                mode: 1,
                flags: 0,
            }),
            recording: Some(GuiStatusBarRecording { macro_register: 17 }), // 'q'
            message: Some(GuiStatusBarMessage {
                text: b"Saved".to_vec(),
            }),
            pending_keys: Some(GuiStatusBarPendingKeys {
                keys: b"SPC a".to_vec(),
            }),
            modeline: Some(WireModeline {
                format: MODELINE_FORMAT_4,
                left_segments: vec![WireSegment {
                    name: b"mode".to_vec(),
                    text: b"INSERT".to_vec(),
                    target: b"which_key_open".to_vec(),
                    ..WireSegment::default()
                }],
                right_segments: vec![
                    WireSegment {
                        name: b"position".to_vec(),
                        text: b"Ln 4, Col 2".to_vec(),
                        ..WireSegment::default()
                    },
                    WireSegment {
                        name: b"modeline_inspection".to_vec(),
                        text: Vec::new(),
                        target: b"inspect_modeline".to_vec(),
                        key: b"SPC h m".to_vec(),
                        ..WireSegment::default()
                    },
                ],
            }),
            review: Some(GuiStatusBarReview {
                path: b"lib/foo.ex".to_vec(),
                freshness: 1,
                generation: 42,
                item_id: b"item-7".to_vec(),
            }),
            review_conflict: Some(ReviewConflict { conflict_index: 2 }),
            review_conflict_keys: Some(ReviewConflictKeys {
                keep_mine_key: b"x".to_vec(),
                use_agent_key: b"y".to_vec(),
            }),
            message_actions: Some(vec![EmptyListAction {
                id: b"open_log".to_vec(),
                key: b"SPC b m".to_vec(),
                label: b"log".to_vec(),
            }]),
            ..GuiStatusBar::default()
        };

        let snap = StatusSnapshot::from_wire(&bar);
        assert_eq!(snap.mode, 1);
        assert_eq!(snap.macro_register, Some('q'));
        assert_eq!(snap.center_text(), "recording @q");
        assert_eq!(snap.pending_keys, "SPC a");
        assert_eq!(snap.inspection_key, "SPC h m");
        assert_eq!(snap.right_segments.len(), 1);
        assert_eq!(snap.right_segments[0].kind, "position");
        assert_eq!(snap.message_actions.len(), 1);
        let review = snap.review.expect("review present");
        assert!(review.stale);
        assert_eq!(review.conflict_index, Some(2));
        assert_eq!(review.keep_mine_key, "x");
        assert_eq!(review.use_agent_key, "y");
    }

    #[test]
    fn tooltips_and_accessibility_strings_follow_spec() {
        let mut s = seg("needs_you", "Needs you");
        s.command = "agent_tasks".to_string();
        s.key = "SPC a l".to_string();
        s.label = "1 agent needs you".to_string();
        assert_eq!(s.tooltip(), "1 agent needs you \u{b7} SPC a l");
        assert_eq!(s.accessibility_label(), "1 agent needs you");
        assert_eq!(s.accessibility_hint().as_deref(), Some("Press SPC a l"));

        let mut no_key = seg("position", "Ln 1, Col 1");
        no_key.label = "Line 1, column 1".to_string();
        assert_eq!(no_key.tooltip(), "Line 1, column 1");
        assert_eq!(no_key.accessibility_hint(), None);
    }

    #[test]
    fn all_16_icons_resolve_and_color_roles_match_spec() {
        let expected = [
            ("file", IconColorKind::Role(ColorRole::TextMuted)),
            ("minga", IconColorKind::Role(ColorRole::TextMuted)),
            ("minga_edit", IconColorKind::InheritSegment),
            ("branch", IconColorKind::Role(ColorRole::TextMuted)),
            ("error", IconColorKind::Role(ColorRole::Failure)),
            ("warning", IconColorKind::Role(ColorRole::Warning)),
            ("problem", IconColorKind::InheritSegment),
            ("notices", IconColorKind::InheritSegment),
            ("filetype", IconColorKind::Role(ColorRole::TextMuted)),
            ("mcp", IconColorKind::Role(ColorRole::Done)),
            (
                "background_agents",
                IconColorKind::Role(ColorRole::TextMuted),
            ),
            ("plan_limit", IconColorKind::InheritSegment),
            ("scroll", IconColorKind::Role(ColorRole::TextMuted)),
            ("indent", IconColorKind::Role(ColorRole::TextMuted)),
            ("merge_conflict", IconColorKind::Role(ColorRole::TextMuted)),
            ("results", IconColorKind::Role(ColorRole::TextMuted)),
            ("package", IconColorKind::Role(ColorRole::TextMuted)),
        ];
        for (name, color) in expected {
            let icon = SegmentIcon::from_name(name).expect("known icon");
            assert_eq!(icon_color_kind(icon), color);
        }
        assert_eq!(SegmentIcon::from_name("unknown_icon"), None);
    }

    #[test]
    fn needs_you_announces_only_on_zero_to_nonzero_transition() {
        assert_eq!(
            needs_you_announcement(None, Some("1 agent needs you")).as_deref(),
            Some("1 agent needs you")
        );
        assert_eq!(
            needs_you_announcement(Some("1 agent needs you"), Some("2 agents need you")),
            None
        );
        assert_eq!(needs_you_announcement(None, Some("")), None);
        assert_eq!(
            needs_you_announcement(Some("1 agent needs you"), None),
            None
        );
    }

    #[test]
    fn chrome_stages_and_retains_status_bar_and_search_state() {
        let mut model = Model::new();
        let bar = GuiStatusBar {
            pending_keys: Some(GuiStatusBarPendingKeys {
                keys: b"SPC".to_vec(),
            }),
            ..GuiStatusBar::default()
        };
        let search = GuiSearchState {
            active: 1,
            match_count: 5,
            current_index: 2,
            query: b"limit".to_vec(),
            ..GuiSearchState::default()
        };
        let win = full_window(&text_window(1, 1, StoreMode::Resident, &["hi"]));
        let kf = ReferenceFrame::committed(
            1,
            1,
            0,
            vec![
                theme(1),
                win.clone(),
                Command::GuiStatusBar(bar.clone()),
                Command::GuiSearchState(search.clone()),
            ],
        );
        let minga_reference::FrameEnd::Commit(c1) = kf.end() else {
            panic!()
        };
        let (st1, staged1) = model.apply_staged(
            &minga_model::Frame {
                begin: kf.begin(),
                commands: kf.commands(),
                end: FrameEnd::Commit(c1),
            },
            |next, frame| Chrome::default().stage(next, frame),
        );
        assert!(matches!(st1, Some(Status::Applied(_))));
        let chrome1 = staged1.unwrap().chrome;
        assert_eq!(chrome1.status_bar(), Some(&bar));
        assert_eq!(chrome1.search_state(), Some(&search));

        // Delta frame without status bar retains both.
        let df = ReferenceFrame::committed(1, 2, 1, vec![]);
        let minga_reference::FrameEnd::Commit(c2) = df.end() else {
            panic!()
        };
        let (_, staged2) = model.apply_staged(
            &minga_model::Frame {
                begin: df.begin(),
                commands: df.commands(),
                end: FrameEnd::Commit(c2),
            },
            |next, frame| chrome1.stage(next, frame),
        );
        let chrome2 = staged2.unwrap().chrome;
        assert_eq!(chrome2.status_bar(), Some(&bar));
        assert_eq!(chrome2.search_state(), Some(&search));

        // New keyframe without status bar clears both.
        let kf2 = ReferenceFrame::committed(1, 3, 0, vec![theme(1), win]);
        let minga_reference::FrameEnd::Commit(c3) = kf2.end() else {
            panic!()
        };
        let (_, staged3) = model.apply_staged(
            &minga_model::Frame {
                begin: kf2.begin(),
                commands: kf2.commands(),
                end: FrameEnd::Commit(c3),
            },
            |next, frame| chrome2.stage(next, frame),
        );
        let chrome3 = staged3.unwrap().chrome;
        assert_eq!(chrome3.status_bar(), None);
        assert_eq!(chrome3.search_state(), None);
    }

    fn theme_with_modeline_slots(
        bar: (u32, u32),
        info: (u32, u32),
        normal: (u32, u32),
        insert: (u32, u32),
        visual: (u32, u32),
    ) -> Theme {
        use minga_reference::build::theme_slots;
        use minga_wire::hand::gui_theme::{GuiTheme, ThemeSlot};

        let mut slots = theme_slots(1);
        let overrides = [
            (slot::MODELINE_BAR_BG, bar.0),
            (slot::MODELINE_BAR_FG, bar.1),
            (slot::MODELINE_INFO_BG, info.0),
            (slot::MODELINE_INFO_FG, info.1),
            (slot::MODE_NORMAL_BG, normal.0),
            (slot::MODE_NORMAL_FG, normal.1),
            (slot::MODE_INSERT_BG, insert.0),
            (slot::MODE_INSERT_FG, insert.1),
            (slot::MODE_VISUAL_BG, visual.0),
            (slot::MODE_VISUAL_FG, visual.1),
        ];
        for (id, rgb) in overrides {
            if let Some(entry) = slots.iter_mut().find(|s| s.slot_id == id) {
                entry.r = (rgb >> 16) as u8;
                entry.g = (rgb >> 8) as u8;
                entry.b = rgb as u8;
            } else {
                slots.push(ThemeSlot {
                    slot_id: id,
                    r: (rgb >> 16) as u8,
                    g: (rgb >> 8) as u8,
                    b: rgb as u8,
                });
            }
        }
        let kf = ReferenceFrame::committed(
            1,
            1,
            0,
            vec![
                Command::GuiTheme(GuiTheme { slots }),
                full_window(&text_window(1, 1, StoreMode::Resident, &["hi"])),
            ],
        );
        let minga_reference::FrameEnd::Commit(commit) = kf.end() else {
            panic!()
        };
        let mut model = Model::new();
        let status = model.apply(&minga_model::Frame {
            begin: kf.begin(),
            commands: kf.commands(),
            end: FrameEnd::Commit(commit),
        });
        assert!(matches!(status, Some(Status::Applied(_))));
        model.committed().theme().clone()
    }

    #[test]
    fn mode_colors_match_macos_slot_resolution_for_all_bundled_themes_and_all_modes() {
        let bundled = [
            (
                "astrodark",
                (0x11_13_17, 0xAD_B0_BB),
                (0x3A_3E_47, 0xAD_B0_BB),
                (0x50_A4_E9, 0x1A_1D_23),
                (0x75_AD_47, 0x1A_1D_23),
                (0x5E_B7_FF, 0x1A_1D_23),
            ),
            (
                "catppuccin_frappe",
                (0x29_2C_3C, 0xC6_D0_F5),
                (0x83_8B_A7, 0xC6_D0_F5),
                (0x8C_AA_EE, 0x30_34_46),
                (0xA6_D1_89, 0x30_34_46),
                (0x8C_AA_EE, 0x30_34_46),
            ),
            (
                "catppuccin_latte",
                (0xE6_E9_EF, 0x4C_4F_69),
                (0x8C_8F_A1, 0x4C_4F_69),
                (0x16_50_C0, 0xEF_F1_F5),
                (0x40_A0_2B, 0xEF_F1_F5),
                (0x1E_66_F5, 0xEF_F1_F5),
            ),
            (
                "custom_distinct",
                (0x10_11_12, 0xE0_E1_E2),
                (0x21_22_23, 0xD1_D2_D3),
                (0x31_32_33, 0xC1_C2_C3),
                (0x41_42_43, 0xB1_B2_B3),
                (0x51_52_53, 0xA1_A2_A3),
            ),
        ];

        for (name, bar, info, normal, insert, visual) in bundled {
            let theme = theme_with_modeline_slots(bar, info, normal, insert, visual);
            assert_eq!(
                resolve_mode_colors(0, Some(&theme)),
                (rgb24(normal.0), rgb24(normal.1)),
                "{name} normal"
            );
            assert_eq!(
                resolve_mode_colors(1, Some(&theme)),
                (rgb24(insert.0), rgb24(insert.1)),
                "{name} insert"
            );
            assert_eq!(
                resolve_mode_colors(2, Some(&theme)),
                (rgb24(visual.0), rgb24(visual.1)),
                "{name} visual"
            );
            // command (3), operator_pending (4), search (5), replace (6), unknown (99)
            for mode in [3u8, 4, 5, 6, 99] {
                assert_eq!(
                    resolve_mode_colors(mode, Some(&theme)),
                    (rgb24(info.0), rgb24(info.1)),
                    "{name} mode {mode}"
                );
            }
        }
    }

    #[test]
    fn grouped_notices_and_mcp_control_resolve_icon_and_label_colors() {
        let mut fail_notices = seg("notices", "3 notices");
        fail_notices.icon = "notices".into();
        fail_notices.drop = 0;
        assert_eq!(
            icon_color_kind_for_segment(SegmentIcon::Notices, &fail_notices),
            IconColorKind::Role(ColorRole::Failure)
        );
        assert_eq!(
            resolve_label_foreground(&fail_notices),
            SegmentForeground::Role(ColorRole::Text)
        );

        let mut warn_notices = seg("notices", "2 notices");
        warn_notices.icon = "notices".into();
        warn_notices.drop = 1;
        assert_eq!(
            icon_color_kind_for_segment(SegmentIcon::Notices, &warn_notices),
            IconColorKind::Role(ColorRole::Warning)
        );
        assert_eq!(
            resolve_label_foreground(&warn_notices),
            SegmentForeground::Role(ColorRole::Text)
        );

        let mut mcp_ctrl = seg("mcp", "MCP control");
        mcp_ctrl.icon = "mcp".into();
        mcp_ctrl.drop = 0;
        assert_eq!(
            icon_color_kind_for_segment(SegmentIcon::Mcp, &mcp_ctrl),
            IconColorKind::Role(ColorRole::Warning)
        );
        assert_eq!(
            resolve_label_foreground(&mcp_ctrl),
            SegmentForeground::Role(ColorRole::Text)
        );
        assert!(mcp_ctrl.is_mcp_control());
        assert!(mcp_ctrl.is_protected());

        let mut mcp_ok = seg("mcp", "MCP on \u{b7} 1 client");
        mcp_ok.icon = "mcp".into();
        mcp_ok.drop = 1;
        assert_eq!(
            icon_color_kind_for_segment(SegmentIcon::Mcp, &mcp_ok),
            IconColorKind::Role(ColorRole::Done)
        );
        assert!(mcp_ok.is_compact_mcp_icon());
        assert_eq!(measure_segment(&FixedMetrics, &mcp_ok, false), 24.0);
        assert_eq!(measure_segment(&FixedMetrics, &mcp_ok, true), 24.0);

        let mode = seg("mode", "NORMAL");
        let long_file = seg(
            "filename",
            "a_very_long_filename_that_exceeds_narrow_budget.ex",
        );
        let result = FitResult {
            left: vec![
                Fitted {
                    id: 0,
                    segment: &mode,
                    compact: false,
                },
                Fitted {
                    id: 1,
                    segment: &long_file,
                    compact: false,
                },
                Fitted {
                    id: 2,
                    segment: &mcp_ctrl,
                    compact: false,
                },
            ],
            right: vec![],
        };
        let measure = |s: &Segment, c: bool| measure_segment(&FixedMetrics, s, c);
        let narrow = result.prefix(180.0, 8.0, &measure);
        assert_eq!(narrow.kinds(), vec!["mode", "mcp"]);

        let mut git = seg("git", "main");
        git.icon = "branch".into();
        assert_eq!(
            resolve_label_foreground(&git),
            SegmentForeground::Role(ColorRole::TextMuted)
        );

        let mut state_seg = seg("needs_you", "1 needs you");
        state_seg.state = Some(SpineState::NeedsYou);
        assert_eq!(
            resolve_label_foreground(&state_seg),
            SegmentForeground::Role(ColorRole::Text)
        );

        let mut custom = seg("custom_badge", "OK");
        custom.fg = 0x12_34_56;
        assert_eq!(
            resolve_label_foreground(&custom),
            SegmentForeground::BeamRgb(Rgb(0x12, 0x34, 0x56))
        );
    }

    #[test]
    fn segment_foreground_uses_state_role_or_beam_fg_without_guessing() {
        let mut custom = seg("errors", "1");
        custom.fg = 0x12_34_56;
        assert_eq!(
            resolve_segment_foreground(&custom),
            SegmentForeground::BeamRgb(Rgb(0x12, 0x34, 0x56))
        );

        let mut black_custom = seg("custom_badge", "OK");
        black_custom.fg = 0x00_00_00;
        assert_eq!(
            resolve_segment_foreground(&black_custom),
            SegmentForeground::BeamRgb(Rgb(0x00, 0x00, 0x00))
        );

        let mut state_seg = seg("minga", "Minga working");
        state_seg.state = Some(SpineState::Working);
        state_seg.fg = 0x11_22_33;
        assert_eq!(
            resolve_segment_foreground(&state_seg),
            SegmentForeground::Role(ColorRole::Minga)
        );
    }
}
