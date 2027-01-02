//! The picker (`gui_picker`, `gui_picker_preview`, `gui_picker_selection`; `docs/design/surfaces.md`; `docs/design/anatomy.md`, "Prompt and minibuffer"; `macos/Sources/Views/Overlays/PickerOverlay.swift`, `PickerState.swift`, `PickerQueryField.swift`, `PickerQueryReconciler.swift`).
//!
//! Renders both the top-centered popup panel (`presentation == 0`, 600 px max width, 10 px radius, 28 px rows / 48 px stacked status rows, optional preview pane) and the bottom Switcher drawer (`presentation == 1`, 40% editor share / 96 px min, 42 px header with `"Title ›"`, counts, and clickable/display hint pills, 32 px rows with 2 px gaps and 3 px leading accent stripe).
//!
//! Motion matches `macos/Sources/Views/Overlays/PickerOverlay.swift:48-64`: 100 ms ease-in-out opacity transition, or 0 ms (instant) when Reduce Motion (`gtk-enable-animations = false`) is active (`style::reduce_motion()`).

use std::cell::{Cell, RefCell};
use std::collections::{HashSet, VecDeque};
use std::rc::{Rc, Weak};

use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk::{gdk, gio, glib, graphene, pango};
use gtk4 as gtk;
use minga_model::design_tokens::{ColorRole, SpineState};
use minga_wire::generated::enums::{
    GuiPickerLabelStyle, GuiPickerRowLayout, PickerKeyPreview, PickerStatusTone,
};
use minga_wire::generated::messages::{
    EmptyList, GuiPickerLoadStatus, KeyHint, PickerGroupNotice, PickerItem, PickerItemColumns,
    PickerKey,
};
use minga_wire::hand::gui_picker_preview::PreviewLine;
use minga_wire::outbound::{ActMenuTarget, GuiAction, SemanticActivation};
use unicode_segmentation::UnicodeSegmentation;

use super::{IntentSink, Presented, Surface, SurfaceKind};
use crate::editor::columns::checked_text;
use crate::shell::chrome::PickerChrome;
use crate::shell::keys::{self, KeyRoute, mods};
use crate::style::{self, Rgb, bundled_themes, metrics};

/// `PickerOverlay.swift:51-53, 64`: 100 ms ease-in-out opacity transition, 0 ms under Reduce Motion.
pub const FADE_DURATION_MS: u32 = 100;
/// `PickerOverlay.swift:37`: popup panel max width.
pub const POPUP_MAX_WIDTH_PX: i32 = 740;
/// `PickerOverlay.swift:40`: standard single-line popup row height.
pub const ITEM_HEIGHT_PX: i32 = 25;
/// `PickerOverlay.swift:42`: stacked popup row height when a row has both status chip and description.
pub const STACKED_ITEM_HEIGHT_PX: i32 = 48;
/// `PickerOverlay.swift:44`: popup section and subgroup header row height.
pub const SECTION_HEADER_HEIGHT_PX: i32 = 24;
/// `PickerOverlay.swift`: compact group notice row height.
pub const GROUP_NOTICE_HEIGHT_PX: i32 = 28;
/// `PickerOverlay.swift`: drawer section and subgroup header row height.
pub const DRAWER_SECTION_HEADER_HEIGHT_PX: i32 = 28;
/// `PickerOverlay.swift:46`: drawer row pitch (`ListDrawerMetrics.rowHeight`).
pub const DRAWER_ITEM_HEIGHT_PX: i32 = metrics::list_drawer::ROW_HEIGHT_PX as i32;
/// `PickerQueryReconciler.swift:5`: maximum UTF-8 query bytes allowed on the wire.
pub const MAX_QUERY_BYTES: usize = u16::MAX as usize;

const LOAD_STATUS_READY: u8 = 0;
const LOAD_STATUS_LOADING: u8 = 1;
const LOAD_STATUS_ERROR: u8 = 2;
const FLAG_IS_ACTIVE: u8 = 0x08;
const PRESENTATION_SWITCHER: u8 = 1;
const POPUP_MIN_LIST_HEIGHT_PX: f64 = 160.0;
const POPUP_LIST_HEIGHT_SHARE: f64 = 0.68;
const POPUP_PREVIEW_HEIGHT_SHARE: f64 = 0.18;
const POPUP_SIDE_MARGIN_PX: i32 = 40;
const DRAWER_DEFAULT_SHARE: f64 = metrics::list_drawer::DEFAULT_SHARE;
const DRAWER_MIN_HEIGHT_PX: i32 = metrics::list_drawer::MINIMUM_HEIGHT_PX as i32;

/// Default filter placeholder when the BEAM omits section `0x0B` (`picker_presentation`).
pub const DEFAULT_PLACEHOLDER: &str = "Filter…";

/// An edit recorded locally and sent as `picker_query_changed`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct QueryEdit {
    pub generation: u32,
    pub sequence: u32,
    pub text: String,
}

/// Correlates optimistic native picker query edits with authoritative BEAM echoes (`macos/Sources/Views/Overlays/PickerQueryReconciler.swift`).
#[derive(Clone, Debug, Default)]
pub struct PickerQueryReconciler {
    generation: Option<u32>,
    latest_sent_sequence: u32,
    next_sequence: u32,
}

impl PickerQueryReconciler {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn generation(&self) -> Option<u32> {
        self.generation
    }

    pub fn reset(&mut self) {
        self.generation = None;
        self.latest_sent_sequence = 0;
        self.next_sequence = 0;
    }

    /// Returns authoritative text to apply, or `None` while a newer local edit is still unacknowledged (`PickerQueryReconciler.swift:18-30`).
    pub fn reconcile(
        &mut self,
        generation: u32,
        acknowledged_sequence: u32,
        authoritative_text: &str,
    ) -> Option<String> {
        if self.generation != Some(generation) {
            self.generation = Some(generation);
            self.latest_sent_sequence = acknowledged_sequence;
            self.next_sequence = acknowledged_sequence;
            return Some(authoritative_text.to_string());
        }

        self.next_sequence = self.next_sequence.max(acknowledged_sequence);
        if acknowledged_sequence < self.latest_sent_sequence {
            return None;
        }
        self.latest_sent_sequence = acknowledged_sequence;
        Some(authoritative_text.to_string())
    }

    /// Records a complete native field value for the active picker generation (`PickerQueryReconciler.swift:33-39`).
    pub fn record_local_edit(&mut self, text: &str) -> Option<QueryEdit> {
        let generation = self.generation?;
        if self.next_sequence == u32::MAX || !query_fits_wire(text) {
            return None;
        }
        self.next_sequence += 1;
        self.latest_sent_sequence = self.next_sequence;
        Some(QueryEdit {
            generation,
            sequence: self.next_sequence,
            text: text.to_string(),
        })
    }
}

/// Whether `text` fits in a wire `string16` (`PickerQueryReconciler.swift:41-43`).
pub fn query_fits_wire(text: &str) -> bool {
    text.len() <= MAX_QUERY_BYTES
}

/// Computes the new caret position (in characters) after adopting authoritative text (`PickerQueryReconciler.swift:46-59`).
pub fn adopted_caret_position(previous_pos: i32, previous_text: &str, adopted_text: &str) -> i32 {
    let prev_chars = previous_text.chars().count() as i32;
    let adopted_chars = adopted_text.chars().count() as i32;
    if previous_pos < 0 || previous_pos >= prev_chars {
        adopted_chars
    } else {
        previous_pos.clamp(0, adopted_chars)
    }
}

/// Whether a Unicode scalar is in a Private Use Area (`PickerState.swift:385-392`).
pub fn is_private_use_char(ch: char) -> bool {
    let value = u32::from(ch);
    (0xE000..=0xF8FF).contains(&value)
        || (0xF0000..=0xFFFFD).contains(&value)
        || (0x100000..=0x10FFFD).contains(&value)
}

/// Splits a leading Private Use Area icon glyph and optional space from `label` (`PickerState.swift:65-94`).
///
/// Returns `(icon, display_label, prefix_char_count)`.
pub fn split_leading_icon(label: &str) -> (&str, &str, usize) {
    let mut chars = label.char_indices();
    let Some((_, first)) = chars.next() else {
        return ("", label, 0);
    };
    if !is_private_use_char(first) {
        return ("", label, 0);
    }
    let icon_end = first.len_utf8();
    let icon = &label[..icon_end];
    match chars.next() {
        Some((_, ' ')) => (icon, &label[icon_end + 1..], 2),
        _ => (icon, &label[icon_end..], 1),
    }
}

/// Adjusts 0-based grapheme `match_positions` after stripping `prefix_chars` characters and maps them to UTF-8 byte ranges in `display_label`.
pub fn display_match_byte_ranges(
    display_label: &str,
    match_positions: &[u16],
    prefix_chars: usize,
) -> Vec<(u32, u32)> {
    if match_positions.is_empty() || display_label.is_empty() {
        return Vec::new();
    }
    let adjusted: HashSet<usize> = match_positions
        .iter()
        .filter_map(|&p| usize::from(p).checked_sub(prefix_chars))
        .collect();
    if adjusted.is_empty() {
        return Vec::new();
    }
    grapheme_positions_to_byte_ranges(display_label, &adjusted)
}

/// Computes fuzzy match positions of `query` in `text` (`TextHighlighting.swift:81-102`), returning merged UTF-8 byte ranges.
pub fn fuzzy_match_byte_ranges(text: &str, query: &str) -> Vec<(u32, u32)> {
    if query.is_empty() || text.is_empty() {
        return Vec::new();
    }
    let graphemes: Vec<(usize, String)> = text
        .grapheme_indices(true)
        .map(|(byte, g)| (byte, g.to_lowercase()))
        .collect();
    let mut matched = HashSet::new();
    for segment in query.to_lowercase().split_whitespace() {
        let seg_graphemes: Vec<&str> = segment.graphemes(true).collect();
        let mut seg_idx = 0;
        for (idx, (_, g_lower)) in graphemes.iter().enumerate() {
            if seg_idx >= seg_graphemes.len() {
                break;
            }
            if g_lower == seg_graphemes[seg_idx] {
                matched.insert(idx);
                seg_idx += 1;
            }
        }
    }
    grapheme_positions_to_byte_ranges(text, &matched)
}

fn grapheme_positions_to_byte_ranges(text: &str, positions: &HashSet<usize>) -> Vec<(u32, u32)> {
    if positions.is_empty() {
        return Vec::new();
    }
    let mut ranges: Vec<(u32, u32)> = Vec::new();
    for (idx, (byte, grapheme)) in text.grapheme_indices(true).enumerate() {
        if positions.contains(&idx) {
            let start = byte as u32;
            let end = (byte + grapheme.len()) as u32;
            if let Some((_, prev_end)) = ranges.last_mut()
                && *prev_end == start
            {
                *prev_end = end;
            } else {
                ranges.push((start, end));
            }
        }
    }
    ranges
}

/// Whether the row label uses monospace from the BEAM-declared `label_style`.
pub fn uses_monospaced_label(
    label_style: GuiPickerLabelStyle,
    is_next_step: bool,
    is_drawer: bool,
) -> bool {
    !is_next_step && !is_drawer && label_style == GuiPickerLabelStyle::Monospaced
}

/// Whether all non-empty item descriptions are short tabular `:line` tokens.
pub fn has_line_number_rail(items: &[PickerItem]) -> bool {
    let mut saw_any = false;
    for item in items {
        if item.description.is_empty() {
            continue;
        }
        saw_any = true;
        let text = checked_text(&item.description);
        let Some(rest) = text.strip_prefix(':') else {
            return false;
        };
        if rest.is_empty() || rest.len() > 7 || !rest.bytes().all(|b| b.is_ascii_digit()) {
            return false;
        }
    }
    saw_any
}

/// Whether `item` has a visible status chip (`PickerState.swift:55-57`).
pub fn item_has_status(item: &PickerItem) -> bool {
    !item.status.is_empty() && item.status_tone != PickerStatusTone::None
}

/// Whether `item` stacks its description on a second line (`PickerState.swift:60-62`).
pub fn item_stacks_description(
    item: &PickerItem,
    is_drawer: bool,
    row_layout: GuiPickerRowLayout,
) -> bool {
    !is_drawer
        && row_layout == GuiPickerRowLayout::Inline
        && item_has_status(item)
        && !item.description.is_empty()
}

/// Single-row height for `item` in popup or drawer presentation (`PickerOverlay.swift:467, 547-549`).
pub fn item_row_height(item: &PickerItem, is_drawer: bool, row_layout: GuiPickerRowLayout) -> i32 {
    if is_drawer {
        DRAWER_ITEM_HEIGHT_PX
    } else if item_stacks_description(item, false, row_layout) {
        STACKED_ITEM_HEIGHT_PX
    } else {
        ITEM_HEIGHT_PX
    }
}

/// Section header title above `items[index]`, or `None` (`PickerOverlay.swift:567-573`).
pub fn section_header_at(items: &[PickerItem], index: usize) -> Option<String> {
    let item = items.get(index)?;
    let group = checked_text(&item.group);
    if group.is_empty() {
        return None;
    }
    if index > 0 && checked_text(&items[index - 1].group) == group {
        return None;
    }
    Some(group.into_owned())
}

/// Subgroup header title above `items[index]`, or `None` (`PickerOverlay.swift:552-558`).
pub fn subgroup_header_at(items: &[PickerItem], index: usize) -> Option<String> {
    let item = items.get(index)?;
    let subgroup = checked_text(&item.subgroup);
    if subgroup.is_empty() {
        return None;
    }
    if index > 0
        && checked_text(&items[index - 1].group) == checked_text(&item.group)
        && checked_text(&items[index - 1].subgroup) == subgroup
    {
        return None;
    }
    Some(subgroup.into_owned())
}

/// Height of section/subgroup headers drawn above `items[index]` in a popup (`PickerOverlay.swift:561-564`).
pub fn header_height_at(items: &[PickerItem], index: usize) -> i32 {
    let sec = i32::from(section_header_at(items, index).is_some()) * SECTION_HEADER_HEIGHT_PX;
    let sub = i32::from(subgroup_header_at(items, index).is_some()) * SECTION_HEADER_HEIGHT_PX;
    sec + sub
}

/// Height of section/subgroup headers drawn above `items[index]` in a drawer.
pub fn drawer_header_height_at(items: &[PickerItem], index: usize) -> i32 {
    let sec =
        i32::from(section_header_at(items, index).is_some()) * DRAWER_SECTION_HEADER_HEIGHT_PX;
    let sub =
        i32::from(subgroup_header_at(items, index).is_some()) * DRAWER_SECTION_HEADER_HEIGHT_PX;
    sec + sub
}

/// Unclipped height of every popup row and header (`PickerOverlay.swift:630-636`).
pub fn list_content_height(items: &[PickerItem], row_layout: GuiPickerRowLayout) -> i32 {
    items
        .iter()
        .enumerate()
        .map(|(i, item)| item_row_height(item, false, row_layout) + header_height_at(items, i))
        .sum()
}

/// Height of a group notice drawn under a matching section header.
pub fn group_notice_height_at(
    items: &[PickerItem],
    index: usize,
    notices: &[PickerGroupNotice],
) -> i32 {
    let Some(section) = section_header_at(items, index) else {
        return 0;
    };
    if notices
        .iter()
        .any(|n| checked_text(&n.group) == section.as_str())
    {
        GROUP_NOTICE_HEIGHT_PX
    } else {
        0
    }
}

/// Row height accounting for per-row detail columns (`0x0C`).
pub fn item_row_height_with_columns(
    item: &PickerItem,
    is_drawer: bool,
    row_layout: GuiPickerRowLayout,
    columns: &[PickerItemColumns],
    index: usize,
) -> i32 {
    if is_drawer {
        return DRAWER_ITEM_HEIGHT_PX;
    }
    let has_cols = columns.iter().any(|c| {
        usize::from(c.item_index) == index
            && (!c.primary.is_empty() || !c.secondary.is_empty() || !c.tertiary.is_empty())
    });
    if has_cols {
        if !item.description.is_empty() || !item.annotation.is_empty() || item_has_status(item) {
            STACKED_ITEM_HEIGHT_PX
        } else {
            ITEM_HEIGHT_PX
        }
    } else {
        item_row_height(item, false, row_layout)
    }
}

/// Number of whole result rows that fit in popup `list_height` centered around `selected_index` including columns and group notices.
pub fn visible_popup_row_count_with_extras(
    items: &[PickerItem],
    list_height: f64,
    selected_index: usize,
    row_layout: GuiPickerRowLayout,
    columns: &[PickerItemColumns],
    notices: &[PickerGroupNotice],
) -> u16 {
    if items.is_empty() || list_height <= 0.0 {
        return 0;
    }
    let selected = selected_index.min(items.len() - 1);
    let budget = list_height + 0.5;
    let row_cost = |idx: usize| -> f64 {
        f64::from(
            item_row_height_with_columns(&items[idx], false, row_layout, columns, idx)
                + header_height_at(items, idx)
                + group_notice_height_at(items, idx, notices),
        )
    };
    let mut used = row_cost(selected);
    let mut count = 1usize;
    let mut below = selected + 1;
    let mut above = selected.checked_sub(1);
    let mut grow_below = below < items.len();
    let mut grow_above = above.is_some();

    while grow_below || grow_above {
        if grow_below {
            let cost = row_cost(below);
            if used + cost <= budget {
                used += cost;
                count += 1;
                below += 1;
                grow_below = below < items.len();
            } else {
                grow_below = false;
            }
        }
        if let Some(a) = above {
            let cost = row_cost(a);
            if used + cost <= budget {
                used += cost;
                count += 1;
                above = a.checked_sub(1);
                grow_above = above.is_some();
            } else {
                grow_above = false;
            }
        } else {
            grow_above = false;
        }
    }
    u16::try_from(count).unwrap_or(u16::MAX)
}

/// Number of whole result rows that fit in popup `list_height` centered around `selected_index` (`PickerOverlay.swift:585-622`).
pub fn visible_popup_row_count(
    items: &[PickerItem],
    list_height: f64,
    selected_index: usize,
    row_layout: GuiPickerRowLayout,
) -> u16 {
    if items.is_empty() || list_height <= 0.0 {
        return 0;
    }
    let selected = selected_index.min(items.len() - 1);
    let budget = list_height + 0.5;
    let row_cost = |idx: usize| -> f64 {
        f64::from(item_row_height(&items[idx], false, row_layout) + header_height_at(items, idx))
    };
    let mut used = row_cost(selected);
    let mut count = 1usize;
    let mut below = selected + 1;
    let mut above = selected.checked_sub(1);
    let mut grow_below = below < items.len();
    let mut grow_above = above.is_some();

    while grow_below || grow_above {
        if grow_below {
            let cost = row_cost(below);
            if used + cost <= budget {
                used += cost;
                count += 1;
                below += 1;
                grow_below = below < items.len();
            } else {
                grow_below = false;
            }
        }
        if let Some(a) = above {
            let cost = row_cost(a);
            if used + cost <= budget {
                used += cost;
                count += 1;
                above = a.checked_sub(1);
                grow_above = above.is_some();
            } else {
                grow_above = false;
            }
        } else {
            grow_above = false;
        }
    }
    u16::try_from(count).unwrap_or(u16::MAX)
}

/// Whole result rows visible inside a drawer scroll viewport (`PickerOverlay.swift:157-172`).
pub fn visible_drawer_rows(items: &[PickerItem], viewport_y: f64, viewport_height: f64) -> u16 {
    if items.is_empty() || viewport_height <= 0.0 {
        return 0;
    }
    let row_gap = f64::from(metrics::list_drawer::ROW_GAP_PX);
    let row_h = f64::from(DRAWER_ITEM_HEIGHT_PX);
    let max_y = viewport_y + viewport_height;
    let mut top = 0.0;
    let mut count = 0usize;
    for (index, _) in items.iter().enumerate() {
        if index > 0 {
            top += row_gap;
        }
        top += f64::from(drawer_header_height_at(items, index));
        let bottom = top + row_h;
        if top >= viewport_y - 0.5 && bottom <= max_y + 0.5 {
            count += 1;
        }
        if bottom > max_y {
            break;
        }
        top = bottom;
    }
    u16::try_from(count).unwrap_or(u16::MAX)
}

/// Non-colour glyph representing `status_tone` (`docs/GUI_PROTOCOL.md:493`).
pub fn status_tone_glyph(tone: PickerStatusTone) -> &'static str {
    match tone {
        PickerStatusTone::Ready => "\u{25cf}", // ●
        PickerStatusTone::Warn => "\u{25b2}",  // ▲
        PickerStatusTone::Error => SpineState::Failed.token().glyph,
        PickerStatusTone::Checking => "\u{25d0}", // ◐
        PickerStatusTone::Neutral => "\u{25cb}",  // ○
        PickerStatusTone::None => "",
    }
}

/// Spoken tone word for screen readers.
pub fn status_tone_word(tone: PickerStatusTone) -> &'static str {
    match tone {
        PickerStatusTone::Ready => "ready",
        PickerStatusTone::Warn => "warning",
        PickerStatusTone::Error => "error",
        PickerStatusTone::Checking => "checking",
        PickerStatusTone::Neutral => "neutral",
        PickerStatusTone::None => "",
    }
}

fn status_tone_css_class(tone: PickerStatusTone) -> &'static str {
    match tone {
        PickerStatusTone::Ready => "minga-picker-tone-ready",
        PickerStatusTone::Warn => "minga-picker-tone-warn",
        PickerStatusTone::Error => "minga-picker-tone-error",
        PickerStatusTone::Checking => "minga-picker-tone-checking",
        PickerStatusTone::Neutral | PickerStatusTone::None => "minga-picker-tone-neutral",
    }
}

/// Accessible label for a picker row (`PickerOverlay.swift:541-545`), including tone word so tone is never colour-only.
pub fn row_accessibility_label(item: &PickerItem) -> String {
    let raw_label = checked_text(&item.label);
    let (_, display_label, _) = split_leading_icon(raw_label.as_ref());
    let status = checked_text(&item.status);
    let desc = checked_text(&item.description);
    let mut parts: Vec<String> = Vec::new();
    if !display_label.is_empty() {
        parts.push(display_label.to_string());
    }
    if item_has_status(item) {
        let tone_word = status_tone_word(item.status_tone);
        if tone_word.is_empty() || status.eq_ignore_ascii_case(tone_word) {
            parts.push(status.into_owned());
        } else {
            parts.push(format!("{tone_word}: {status}"));
        }
    }
    if !desc.is_empty() {
        parts.push(desc.into_owned());
    }
    parts.join(", ")
}

/// Accessible description/value for a picker row (`PickerOverlay.swift:638-654`).
pub fn row_accessibility_value(
    item: &PickerItem,
    is_selected: bool,
    activation_generation: u32,
) -> String {
    let mut values = Vec::new();
    values.push(if is_selected { "selected" } else { "available" }.to_string());
    if item.flags & FLAG_IS_ACTIVE != 0 {
        values.push("current".to_string());
    }
    if item_has_status(item) {
        values.push(checked_text(&item.status).into_owned());
    }
    if activation_generation == 0 || item.activation_id == 0 {
        values.push("unavailable".to_string());
    }
    let desc = checked_text(&item.description);
    if !desc.is_empty() {
        values.push(desc.into_owned());
    }
    values.join(", ")
}

/// Fade duration in ms (`PickerOverlay.swift:51-53`).
pub fn fade_duration_ms(reduce_motion: bool) -> u32 {
    if reduce_motion { 0 } else { FADE_DURATION_MS }
}

/// Key routing decision for a key pressed while `query_entry` is focused (`PickerQueryKeyRouting.swift:19-45`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum QueryKeyDecision {
    Forward {
        codepoint: char,
        modifiers: u8,
        completes_query: bool,
    },
    DeleteWordBackward,
    DeleteToLineStart,
    CopySelection,
    PasteClipboard,
    DismissFallback,
    Ignore,
    Native,
}

/// Decides whether a key event goes to the BEAM or stays inside the native query `gtk::Entry`.
pub fn route_query_key(
    route: KeyRoute,
    query_is_empty: bool,
    keys: &[PickerKey],
) -> QueryKeyDecision {
    match route {
        KeyRoute::Copy => QueryKeyDecision::CopySelection,
        KeyRoute::Paste => QueryKeyDecision::PasteClipboard,
        KeyRoute::Ignore => QueryKeyDecision::Ignore,
        KeyRoute::Key {
            codepoint,
            modifiers,
        } => {
            if modifiers == mods::CTRL {
                match codepoint {
                    'w' => return QueryKeyDecision::DeleteWordBackward,
                    'u' => return QueryKeyDecision::DeleteToLineStart,
                    'a' | 'e' | 'h' => return QueryKeyDecision::Native,
                    _ => {}
                }
            }
            let cp_u32 = u32::from(codepoint);
            if let Some(bound) = keys
                .iter()
                .find(|k| k.codepoint == cp_u32 && k.modifiers == modifiers)
            {
                return QueryKeyDecision::Forward {
                    codepoint,
                    modifiers,
                    completes_query: bound.preview == PickerKeyPreview::Completion,
                };
            }
            if codepoint == '\u{7f}' && modifiers == 0 && query_is_empty {
                return QueryKeyDecision::Forward {
                    codepoint,
                    modifiers: 0,
                    completes_query: false,
                };
            }
            if modifiers == 0 && matches!(codepoint, '\r' | '\t') {
                return QueryKeyDecision::Ignore;
            }
            if modifiers == 0 && codepoint == '\u{1b}' {
                return QueryKeyDecision::DismissFallback;
            }
            QueryKeyDecision::Native
        }
    }
}

fn default_picker_colors() -> (Rgb, Rgb, Rgb) {
    bundled_themes()
        .ok()
        .and_then(|t| t.into_iter().find(|t| t.id == "catppuccin_frappe"))
        .map(|t| {
            (
                t.roles.get(ColorRole::Focus),
                t.roles.get(ColorRole::Text),
                t.roles.get(ColorRole::TextMuted),
            )
        })
        .unwrap_or((
            Rgb(0xCA, 0x9E, 0xE6),
            Rgb(0xC6, 0xD0, 0xF5),
            Rgb(0x83, 0x8B, 0xA7),
        ))
}

fn theme_colors_from_model(model: Presented<'_>) -> (Rgb, Rgb, Rgb) {
    let (def_focus, def_text, def_muted) = default_picker_colors();
    let theme = model.committed.theme();
    let get = |role: ColorRole, fallback: Rgb| {
        theme
            .color(role.slot())
            .map(crate::editor::theme::rgb24)
            .unwrap_or(fallback)
    };
    (
        get(ColorRole::Focus, def_focus),
        get(ColorRole::Text, def_text),
        get(ColorRole::TextMuted, def_muted),
    )
}

#[derive(Clone, Debug)]
enum DeferredKey {
    Key {
        keyval: gdk::Key,
        unshifted: Option<gdk::Key>,
        state: gdk::ModifierType,
    },
}

// ── Host widget ───────────────────────────────────────────────────────────────

type BoundsCallback = Box<dyn Fn(i32, i32)>;

mod host_imp {
    use super::*;

    pub struct PickerHost {
        pub(super) popup: RefCell<Option<gtk::Widget>>,
        pub(super) switcher: RefCell<Option<gtk::Widget>>,
        pub(super) is_switcher: Cell<bool>,
        pub(super) last_size: Cell<(i32, i32)>,
        pub(super) on_bounds: RefCell<Option<BoundsCallback>>,
        pub(super) reduce_motion_handler: RefCell<Option<glib::SignalHandlerId>>,
    }

    impl Default for PickerHost {
        fn default() -> Self {
            Self {
                popup: RefCell::new(None),
                switcher: RefCell::new(None),
                is_switcher: Cell::new(false),
                last_size: Cell::new((0, 0)),
                on_bounds: RefCell::new(None),
                reduce_motion_handler: RefCell::new(None),
            }
        }
    }

    #[glib::object_subclass]
    impl ObjectSubclass for PickerHost {
        const NAME: &'static str = "MingaPickerHost";
        type Type = super::PickerHost;
        type ParentType = gtk::Widget;

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-picker-host");
            klass.set_accessible_role(gtk::AccessibleRole::Dialog);
        }
    }

    impl ObjectImpl for PickerHost {
        fn constructed(&self) {
            self.parent_constructed();
            let obj = self.obj();
            obj.add_css_class("minga-picker-surface");
            obj.set_hexpand(true);
            obj.set_vexpand(true);
            obj.set_focusable(false);
        }

        fn dispose(&self) {
            if let (Some(handler), Some(settings)) =
                (self.reduce_motion_handler.take(), gtk::Settings::default())
            {
                settings.disconnect(handler);
            }
            *self.on_bounds.borrow_mut() = None;
            if let Some(child) = self.popup.borrow_mut().take() {
                child.unparent();
            }
            if let Some(child) = self.switcher.borrow_mut().take() {
                child.unparent();
            }
        }
    }

    impl WidgetImpl for PickerHost {
        fn request_mode(&self) -> gtk::SizeRequestMode {
            gtk::SizeRequestMode::ConstantSize
        }

        fn measure(&self, orientation: gtk::Orientation, for_size: i32) -> (i32, i32, i32, i32) {
            let active = if self.is_switcher.get() {
                self.switcher.borrow().clone()
            } else {
                self.popup.borrow().clone()
            };
            if let Some(child) = active
                && child.is_visible()
            {
                let (min, nat, _, _) = child.measure(orientation, for_size);
                return match orientation {
                    gtk::Orientation::Horizontal => (min.min(POPUP_MAX_WIDTH_PX), nat, -1, -1),
                    gtk::Orientation::Vertical => (min, nat, -1, -1),
                    _ => (0, 0, -1, -1),
                };
            }
            (0, 0, -1, -1)
        }

        fn size_allocate(&self, width: i32, height: i32, baseline: i32) {
            if width <= 0 || height <= 0 {
                return;
            }
            if self.last_size.replace((width, height)) != (width, height)
                && let Some(cb) = self.on_bounds.borrow().as_ref()
            {
                cb(width, height);
            }
            if self.is_switcher.get() {
                if let Some(switcher) = self.switcher.borrow().as_ref()
                    && switcher.is_visible()
                {
                    let drawer_h = ((f64::from(height) * DRAWER_DEFAULT_SHARE).round() as i32)
                        .max(DRAWER_MIN_HEIGHT_PX)
                        .min(height);
                    let y = (height - drawer_h).max(0);
                    let alloc = gtk::Allocation::new(0, y, width, drawer_h);
                    switcher.size_allocate(&alloc, baseline);
                }
            } else if let Some(popup) = self.popup.borrow().as_ref()
                && popup.is_visible()
            {
                let card_w = (width - POPUP_SIDE_MARGIN_PX)
                    .max(200.min(width))
                    .min(POPUP_MAX_WIDTH_PX);
                let (min_h, nat_h, _, _) = popup.measure(gtk::Orientation::Vertical, card_w);
                let top_pad = 24;
                let max_h = (height - top_pad).max(0);
                let card_h = nat_h.max(min_h).min(max_h);
                let x = ((width - card_w) / 2).max(0);
                let alloc = gtk::Allocation::new(x, top_pad, card_w, card_h);
                popup.size_allocate(&alloc, baseline);
            }
        }
    }
}

glib::wrapper! {
    pub struct PickerHost(ObjectSubclass<host_imp::PickerHost>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl PickerHost {
    fn new(popup: &impl IsA<gtk::Widget>, switcher: &impl IsA<gtk::Widget>) -> PickerHost {
        let obj: PickerHost = glib::Object::new();
        popup.set_parent(&obj);
        switcher.set_parent(&obj);
        *obj.imp().popup.borrow_mut() = Some(popup.clone().upcast());
        *obj.imp().switcher.borrow_mut() = Some(switcher.clone().upcast());
        obj
    }

    fn set_switcher(&self, switcher: bool) {
        if self.imp().is_switcher.replace(switcher) != switcher {
            self.queue_allocate();
        }
    }

    fn set_on_bounds(&self, cb: impl Fn(i32, i32) + 'static) {
        *self.imp().on_bounds.borrow_mut() = Some(Box::new(cb));
    }

    fn last_size(&self) -> (i32, i32) {
        self.imp().last_size.get()
    }
}

// ── Row metadata ──────────────────────────────────────────────────────────────

struct RowMeta {
    row: gtk::ListBoxRow,
    edge: gtk::Box,
    label: gtk::Label,
    label_ranges: Vec<(u32, u32)>,
    desc_label: Option<gtk::Label>,
    desc_ranges: Vec<(u32, u32)>,
    item_index: usize,
    activation_id: u32,
    accessible_label: String,
    accessible_value_base: String,
    is_active: bool,
    is_available: bool,
}

// ── Surface implementation ────────────────────────────────────────────────────

struct PickerInner {
    host: PickerHost,
    popup_card: gtk::Box,
    popup_search_slot: gtk::Box,
    popup_title_label: gtk::Label,
    popup_mode_prefix: gtk::Label,
    popup_hints_label: gtk::Label,
    popup_count_label: gtk::Label,
    popup_footer_bar: gtk::Box,
    popup_footer_left: gtk::Box,
    popup_footer_right: gtk::Box,
    popup_divider_top: gtk::Separator,
    popup_preview_divider: gtk::Separator,
    popup_preview_scroll: gtk::ScrolledWindow,
    popup_preview_box: gtk::Box,
    popup_body_slot: gtk::Box,
    switcher_box: gtk::Box,
    switcher_title_label: gtk::Label,
    switcher_mode_prefix: gtk::Label,
    switcher_query_slot: gtk::Box,
    switcher_count_label: gtk::Label,
    switcher_hints_box: gtk::Box,
    switcher_body_slot: gtk::Box,
    body_box: gtk::Box,
    status_box: gtk::Box,
    status_spinner: gtk::Spinner,
    status_label: gtk::Label,
    empty_header_box: gtk::Box,
    list_scroll: gtk::ScrolledWindow,
    list_box: gtk::ListBox,
    query_entry: gtk::Entry,
    sink: IntentSink,

    // Synchronized state
    current_picker: RefCell<Option<PickerChrome>>,
    current_preview: RefCell<Option<Vec<PreviewLine>>>,
    current_colors: Cell<(Rgb, Rgb, Rgb)>,
    active_generation: Cell<u32>,
    selected_index: Cell<Option<usize>>,
    selected_item_id: Cell<u32>,
    is_open: Cell<bool>,
    is_switcher: Cell<bool>,
    last_is_narrow: Cell<bool>,
    reconciler: RefCell<PickerQueryReconciler>,
    applying_authoritative_text: Cell<bool>,
    composing: Cell<bool>,
    completion_seq: Cell<Option<u32>>,
    deferred_keys: RefCell<VecDeque<DeferredKey>>,
    replaying: Cell<bool>,
    row_metas: RefCell<Vec<RowMeta>>,
    last_reported_fit: Cell<Option<(u32, u16)>>,
    last_announced: RefCell<Option<String>>,
    hide_timer: Rc<RefCell<Option<glib::SourceId>>>,
}

impl Drop for PickerInner {
    fn drop(&mut self) {
        if let Some(timer) = self.hide_timer.borrow_mut().take() {
            timer.remove();
        }
    }
}

/// The GTK4 picker surface (`SurfaceKind::Picker`).
#[derive(Clone)]
pub struct Picker {
    inner: Rc<PickerInner>,
}

impl Picker {
    pub fn new(sink: IntentSink) -> Picker {
        let query_entry = gtk::Entry::builder()
            .hexpand(true)
            .has_frame(false)
            .can_focus(true)
            .css_classes(["minga-picker-query"])
            .build();
        query_entry.update_property(&[gtk::accessible::Property::Label("Picker query")]);

        // Popup card
        let popup_card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .overflow(gtk::Overflow::Hidden)
            .css_classes(["minga-picker-popup"])
            .build();

        let search_bar = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(10)
            .css_classes(["minga-picker-search-bar"])
            .build();

        let popup_mode_prefix = gtk::Label::builder()
            .single_line_mode(true)
            .visible(false)
            .css_classes(["monospace", "minga-picker-mode-prefix"])
            .build();
        let popup_title_label = gtk::Label::builder()
            .xalign(0.0)
            .hexpand(false)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .visible(true)
            .css_classes(["minga-picker-list-title"])
            .build();
        let popup_title_sep = gtk::Box::builder()
            .width_request(1)
            .height_request(14)
            .valign(gtk::Align::Center)
            .css_classes(["minga-picker-header-sep"])
            .build();
        popup_title_sep.set_accessible_role(gtk::AccessibleRole::Presentation);
        let popup_search_slot = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .hexpand(true)
            .build();
        popup_search_slot.append(&query_entry);

        let popup_hints_label = gtk::Label::builder()
            .single_line_mode(true)
            .visible(false)
            .css_classes(["minga-picker-hints"])
            .build();
        let popup_count_label = gtk::Label::builder()
            .single_line_mode(true)
            .visible(false)
            .css_classes(["monospace", "minga-picker-count"])
            .build();

        search_bar.append(&popup_title_label);
        search_bar.append(&popup_title_sep);
        search_bar.append(&popup_mode_prefix);
        search_bar.append(&popup_search_slot);
        search_bar.append(&popup_hints_label);
        search_bar.append(&popup_count_label);

        let popup_divider_top = gtk::Separator::builder()
            .orientation(gtk::Orientation::Horizontal)
            .css_classes(["minga-picker-divider"])
            .build();
        let popup_body_slot = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .build();
        let popup_preview_divider = gtk::Separator::builder()
            .orientation(gtk::Orientation::Horizontal)
            .visible(false)
            .css_classes(["minga-picker-divider"])
            .build();
        let popup_preview_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::XS as i32)
            .css_classes(["minga-picker-preview"])
            .build();
        let popup_preview_scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_height(true)
            .max_content_height(120)
            .visible(false)
            .child(&popup_preview_box)
            .build();
        popup_preview_scroll
            .update_property(&[gtk::accessible::Property::Label("Selected result preview")]);

        let popup_footer_left = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(16)
            .valign(gtk::Align::Center)
            .build();
        let popup_footer_spacer = gtk::Box::builder().hexpand(true).build();
        popup_footer_spacer.set_accessible_role(gtk::AccessibleRole::Presentation);
        let popup_footer_right = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(16)
            .valign(gtk::Align::Center)
            .build();
        let popup_footer_bar = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(12)
            .visible(false)
            .css_classes(["minga-picker-footer"])
            .build();
        popup_footer_bar.append(&popup_footer_left);
        popup_footer_bar.append(&popup_footer_spacer);
        popup_footer_bar.append(&popup_footer_right);

        popup_card.append(&search_bar);
        popup_card.append(&popup_divider_top);
        popup_card.append(&popup_body_slot);
        popup_card.append(&popup_preview_divider);
        popup_card.append(&popup_preview_scroll);
        popup_card.append(&popup_footer_bar);

        // Switcher drawer
        let switcher_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .visible(false)
            .overflow(gtk::Overflow::Hidden)
            .css_classes(["minga-picker-switcher"])
            .build();
        let switcher_header = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::list_drawer::HEADER_GAP_PX as i32)
            .css_classes(["minga-picker-switcher-header"])
            .build();
        let switcher_title_label = gtk::Label::builder()
            .xalign(0.0)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-picker-switcher-title"])
            .build();
        let switcher_mode_prefix = gtk::Label::builder()
            .single_line_mode(true)
            .visible(false)
            .css_classes(["monospace", "minga-picker-mode-prefix"])
            .build();
        let switcher_query_slot = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .hexpand(true)
            .build();
        let switcher_count_label = gtk::Label::builder()
            .single_line_mode(true)
            .css_classes(["minga-picker-switcher-count"])
            .build();
        let switcher_hints_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::list_drawer::HEADER_GAP_PX as i32)
            .valign(gtk::Align::Center)
            .build();

        switcher_header.append(&switcher_title_label);
        switcher_header.append(&switcher_mode_prefix);
        switcher_header.append(&switcher_query_slot);
        switcher_header.append(&switcher_count_label);
        switcher_header.append(&switcher_hints_box);

        let switcher_body_slot = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .vexpand(true)
            .hexpand(true)
            .css_classes(["minga-picker-list-wrap"])
            .build();

        switcher_box.append(&switcher_header);
        switcher_box.append(&switcher_body_slot);

        // Shared body (status, empty header, results list)
        let body_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .build();

        let status_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .valign(gtk::Align::Center)
            .visible(false)
            .css_classes(["minga-picker-status-box"])
            .build();
        let status_spinner = gtk::Spinner::builder().visible(false).build();
        let status_label = gtk::Label::builder()
            .xalign(0.5)
            .hexpand(true)
            .justify(gtk::Justification::Center)
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .build();
        status_box.append(&status_spinner);
        status_box.append(&status_label);

        let empty_header_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::XS as i32)
            .visible(false)
            .css_classes(["minga-picker-empty-header"])
            .build();

        let list_box = gtk::ListBox::builder()
            .selection_mode(gtk::SelectionMode::None)
            .activate_on_single_click(true)
            .can_focus(false)
            .css_classes(["minga-picker-list"])
            .build();
        list_box.update_property(&[gtk::accessible::Property::Label("Picker choices")]);

        let list_scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_height(true)
            .max_content_height(240)
            .visible(false)
            .child(&list_box)
            .build();

        body_box.append(&status_box);
        body_box.append(&empty_header_box);
        body_box.append(&list_scroll);
        popup_body_slot.append(&body_box);

        let host = PickerHost::new(&popup_card, &switcher_box);
        host.set_visible(false);
        host.set_can_target(false);
        if style::reduce_motion() {
            host.add_css_class("minga-picker-instant");
        }

        let inner = Rc::new(PickerInner {
            host: host.clone(),
            popup_card: popup_card.clone(),
            popup_search_slot,
            popup_title_label,
            popup_mode_prefix,
            popup_hints_label,
            popup_count_label,
            popup_footer_bar,
            popup_footer_left,
            popup_footer_right,
            popup_divider_top,
            popup_preview_divider,
            popup_preview_scroll,
            popup_preview_box,
            popup_body_slot,
            switcher_box: switcher_box.clone(),
            switcher_title_label,
            switcher_mode_prefix,
            switcher_query_slot,
            switcher_count_label,
            switcher_hints_box,
            switcher_body_slot,
            body_box,
            status_box,
            status_spinner,
            status_label,
            empty_header_box,
            list_scroll: list_scroll.clone(),
            list_box: list_box.clone(),
            query_entry: query_entry.clone(),
            sink,
            current_picker: RefCell::new(None),
            current_preview: RefCell::new(None),
            current_colors: Cell::new(default_picker_colors()),
            active_generation: Cell::new(0),
            selected_index: Cell::new(None),
            selected_item_id: Cell::new(0),
            is_open: Cell::new(false),
            is_switcher: Cell::new(false),
            last_is_narrow: Cell::new(false),
            reconciler: RefCell::new(PickerQueryReconciler::new()),
            applying_authoritative_text: Cell::new(false),
            composing: Cell::new(false),
            completion_seq: Cell::new(None),
            deferred_keys: RefCell::new(VecDeque::new()),
            replaying: Cell::new(false),
            row_metas: RefCell::new(Vec::new()),
            last_reported_fit: Cell::new(None),
            last_announced: RefCell::new(None),
            hide_timer: Rc::new(RefCell::new(None)),
        });

        let picker = Picker { inner };
        picker.connect_signals();
        picker
    }

    fn connect_signals(&self) {
        // Reduce Motion watcher
        {
            let host_weak = self.inner.host.downgrade();
            let handler = style::watch_reduce_motion(move |reduced| {
                if let Some(host) = host_weak.upgrade() {
                    if reduced {
                        host.add_css_class("minga-picker-instant");
                    } else {
                        host.remove_css_class("minga-picker-instant");
                    }
                }
            });
            *self.inner.host.imp().reduce_motion_handler.borrow_mut() = handler;
        }

        // Preedit tracking on query_entry's internal gtk::Text delegate
        if let Some(delegate) = self.inner.query_entry.delegate()
            && let Ok(text_widget) = delegate.downcast::<gtk::Text>()
        {
            let weak: Weak<PickerInner> = Rc::downgrade(&self.inner);
            text_widget.connect_preedit_changed(move |_, preedit| {
                if let Some(inner) = weak.upgrade() {
                    inner.composing.set(!preedit.is_empty());
                }
            });
        }

        // Query text changes -> PickerQueryChanged
        {
            let weak: Weak<PickerInner> = Rc::downgrade(&self.inner);
            self.inner.query_entry.connect_changed(move |entry| {
                let Some(inner) = weak.upgrade() else {
                    return;
                };
                inner.handle_local_query_change(entry);
            });
        }

        // Key controller on query_entry (Capture phase so bound picker keys reach BEAM before Entry consumes Tab/Escape/Return/Ctrl-J/Ctrl-K)
        {
            let key_ctrl = gtk::EventControllerKey::new();
            key_ctrl.set_propagation_phase(gtk::PropagationPhase::Capture);
            let weak: Weak<PickerInner> = Rc::downgrade(&self.inner);
            key_ctrl.connect_key_pressed(move |ctrl, keyval, keycode, state| {
                let Some(inner) = weak.upgrade() else {
                    return glib::Propagation::Proceed;
                };
                let unshifted = ctrl
                    .widget()
                    .and_then(|w| {
                        w.display().translate_key(
                            keycode,
                            gdk::ModifierType::empty(),
                            ctrl.group() as i32,
                        )
                    })
                    .map(|(k, ..)| k);
                inner.handle_query_key_pressed(keyval, unshifted, state)
            });
            self.inner.query_entry.add_controller(key_ctrl);
        }

        // Row activation (left click) -> SemanticItemActivate(PickerActivateItem)
        {
            let weak: Weak<PickerInner> = Rc::downgrade(&self.inner);
            self.inner.list_box.connect_row_activated(move |_, row| {
                let Some(inner) = weak.upgrade() else {
                    return;
                };
                inner.activate_list_row(row);
            });
        }

        // Scroll / size -> PickerFit
        {
            let vadj = self.inner.list_scroll.vadjustment();
            let weak: Weak<PickerInner> = Rc::downgrade(&self.inner);
            vadj.connect_value_changed(move |_| {
                if let Some(inner) = weak.upgrade() {
                    inner.maybe_report_fit();
                }
            });
            let weak: Weak<PickerInner> = Rc::downgrade(&self.inner);
            vadj.connect_page_size_notify(move |_| {
                if let Some(inner) = weak.upgrade() {
                    inner.maybe_report_fit();
                }
            });
        }

        // Host resize -> update scroll heights, column layout, & fit
        {
            let weak: Weak<PickerInner> = Rc::downgrade(&self.inner);
            self.inner.host.set_on_bounds(move |_w, h| {
                if let Some(inner) = weak.upgrade() {
                    let is_narrow = inner.current_is_narrow();
                    if inner.is_open.get() && is_narrow != inner.last_is_narrow.get() {
                        inner.last_is_narrow.set(is_narrow);
                        let snapshot = inner.current_picker.borrow().clone();
                        if let Some(picker) = snapshot {
                            let title = checked_text(&picker.header.title);
                            inner.rebuild_body(&picker, title.as_ref(), inner.is_switcher.get());
                        }
                    }
                    inner.update_scroll_budgets(h);
                    inner.maybe_report_fit();
                }
            });
        }

        // Click outside active panel -> SemanticItemActivate(PickerDismiss)
        {
            let click = gtk::GestureClick::new();
            click.set_button(0);
            click.set_propagation_phase(gtk::PropagationPhase::Bubble);
            let weak: Weak<PickerInner> = Rc::downgrade(&self.inner);
            click.connect_pressed(move |gesture, _, x, y| {
                let Some(inner) = weak.upgrade() else {
                    return;
                };
                if inner.handle_outside_press(x, y) {
                    gesture.set_state(gtk::EventSequenceState::Claimed);
                }
            });
            self.inner.host.add_controller(click);
        }

        // Backdrop sync for Pango match highlight colors
        {
            let weak: Weak<PickerInner> = Rc::downgrade(&self.inner);
            self.inner
                .host
                .connect_state_flags_changed(move |host, previous| {
                    let was = previous.contains(gtk::StateFlags::BACKDROP);
                    let now = host.state_flags().contains(gtk::StateFlags::BACKDROP);
                    if was != now
                        && let Some(inner) = weak.upgrade()
                    {
                        inner.sync_row_match_attrs(now);
                    }
                });
        }
    }

    pub fn is_open(&self) -> bool {
        self.inner.is_open.get()
    }

    pub fn is_switcher(&self) -> bool {
        self.inner.is_switcher.get()
    }

    pub fn query_entry(&self) -> &gtk::Entry {
        &self.inner.query_entry
    }

    pub fn list_box(&self) -> &gtk::ListBox {
        &self.inner.list_box
    }

    pub fn list_scroll(&self) -> &gtk::ScrolledWindow {
        &self.inner.list_scroll
    }

    #[doc(hidden)]
    pub fn press_outside_at(&self, x: f64, y: f64) -> bool {
        self.inner.handle_outside_press(x, y)
    }

    #[doc(hidden)]
    pub fn press_query_key(&self, keyval: gdk::Key, state: gdk::ModifierType) -> glib::Propagation {
        self.inner
            .handle_query_key_pressed(keyval, Some(keyval), state)
    }

    pub fn popup_card(&self) -> &gtk::Box {
        &self.inner.popup_card
    }

    pub fn switcher_box(&self) -> &gtk::Box {
        &self.inner.switcher_box
    }

    pub fn preview_box(&self) -> &gtk::Box {
        &self.inner.popup_preview_box
    }

    pub fn preview_scroll(&self) -> &gtk::ScrolledWindow {
        &self.inner.popup_preview_scroll
    }

    pub fn query_has_focus(&self) -> bool {
        entry_has_focus(&self.inner.query_entry)
    }

    pub fn grab_query_focus(&self) -> bool {
        if self.inner.is_open.get()
            && WidgetExt::is_visible(&self.inner.query_entry)
            && !entry_has_focus(&self.inner.query_entry)
        {
            let focused = self.inner.query_entry.grab_focus();
            if focused {
                // GTK's `gtk-entry-select-on-focus` defaults to true, so move the caret to the end instead of selecting the query text on focus.
                let end = self.inner.query_entry.text_length() as i32;
                self.inner.query_entry.set_position(end);
            }
            focused
        } else {
            false
        }
    }

    pub fn last_announced(&self) -> Option<String> {
        self.inner.last_announced.borrow().clone()
    }

    pub fn inner_strong_count(&self) -> usize {
        Rc::strong_count(&self.inner)
    }

    /// Presents one [`PickerChrome`] and optional preview lines directly (used by `Surface::present` and widget tests).
    pub fn present_picker(
        &self,
        picker: Option<&PickerChrome>,
        preview: Option<&[PreviewLine]>,
        last_input_seq: u32,
        colors: (Rgb, Rgb, Rgb),
    ) {
        self.inner
            .present_picker(picker, preview, last_input_seq, colors);
    }
}

impl Surface for Picker {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::Picker
    }

    fn widget(&self) -> gtk::Widget {
        self.inner.host.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        let colors = theme_colors_from_model(model);
        self.inner.present_picker(
            model.chrome.picker(),
            model.chrome.picker_preview(),
            model.chrome.last_input_seq(),
            colors,
        );
    }
}

impl PickerInner {
    fn present_picker(
        &self,
        picker: Option<&PickerChrome>,
        preview: Option<&[PreviewLine]>,
        last_input_seq: u32,
        colors: (Rgb, Rgb, Rgb),
    ) {
        let colors_changed = self.current_colors.replace(colors) != colors;
        let prev_picker = self.current_picker.borrow().clone();
        let prev_preview = self.current_preview.borrow().clone();
        let same_picker = prev_picker.as_ref() == picker;
        let same_preview = prev_preview.as_deref() == preview;

        // Check whether a pending Tab completion has been acknowledged by the frame.
        if let Some(pending_seq) = self.completion_seq.get() {
            let acknowledged = last_input_seq != 0
                && (last_input_seq as i32).wrapping_sub(pending_seq as i32) >= 0;
            let gen_changed = prev_picker.as_ref().map(|p| p.query.generation)
                != picker.map(|p| p.query.generation);
            if acknowledged || gen_changed || picker.is_none() {
                self.completion_seq.set(None);
            }
        }

        if same_picker && same_preview && !colors_changed {
            self.replay_deferred_keys();
            return;
        }

        *self.current_picker.borrow_mut() = picker.cloned();
        *self.current_preview.borrow_mut() = preview.map(|lines| lines.to_vec());

        if let Some(timer) = self.hide_timer.borrow_mut().take() {
            timer.remove();
        }
        let reduce = style::reduce_motion();
        if reduce {
            self.host.add_css_class("minga-picker-instant");
        } else {
            self.host.remove_css_class("minga-picker-instant");
        }

        let Some(picker) = picker else {
            self.close_surface(reduce);
            return;
        };

        let was_open = self.is_open.get();
        let was_switcher = self.is_switcher.get();
        let is_switcher = picker.header.presentation == PRESENTATION_SWITCHER;
        self.is_open.set(true);
        self.is_switcher.set(is_switcher);
        self.host.set_switcher(is_switcher);
        self.active_generation
            .set(picker.header.activation_generation);

        if was_open && was_switcher != is_switcher {
            self.last_reported_fit.set(None);
        }
        self.move_shared_children(is_switcher);

        let is_list_keys = picker.empty.as_ref().is_some_and(|e| e.list_keys != 0);
        let query_text = checked_text(&picker.query.text);
        let title_raw = checked_text(&picker.header.title);
        let title = if title_raw.is_empty() {
            "Picker"
        } else {
            title_raw.as_ref()
        };

        self.host
            .update_property(&[gtk::accessible::Property::Label(title)]);
        self.list_box
            .update_property(&[gtk::accessible::Property::Label(&format!(
                "{title} choices"
            ))]);

        // Reconcile query text (optimistic local edits vs BEAM echoes)
        if let Some(adopted) = self.reconciler.borrow_mut().reconcile(
            picker.query.generation,
            picker.query.acknowledged_edit_seq,
            query_text.as_ref(),
        ) {
            self.apply_authoritative_query(&adopted);
        }
        let placeholder = checked_text(&picker.placeholder);
        self.query_entry.set_placeholder_text(if is_switcher {
            None
        } else if placeholder.is_empty() {
            Some(DEFAULT_PLACEHOLDER)
        } else {
            Some(placeholder.as_ref())
        });

        // Header / Search bar
        self.update_header(picker, title, is_switcher, is_list_keys);

        // Body: check if only selection changed on identical item list
        let only_selection_changed = !colors_changed
            && was_open
            && was_switcher == is_switcher
            && prev_picker.as_ref().is_some_and(|prev| {
                prev.header.title == picker.header.title
                    && prev.header.activation_generation == picker.header.activation_generation
                    && prev.header.list_revision == picker.header.list_revision
                    && prev.row_layout == picker.row_layout
                    && prev.label_style == picker.label_style
                    && prev.items == picker.items
                    && prev.empty == picker.empty
                    && prev.load_status == picker.load_status
                    && prev.query.text == picker.query.text
                    && prev.item_columns == picker.item_columns
                    && prev.group_notices == picker.group_notices
            });

        if only_selection_changed {
            self.update_selection(picker);
        } else {
            self.rebuild_body(picker, title, is_switcher);
        }

        // Preview pane (popup only)
        if !is_switcher
            && picker.header.has_preview != 0
            && let Some(lines) = preview
            && !lines.is_empty()
        {
            self.rebuild_preview(lines);
            self.popup_preview_divider.set_visible(true);
            self.popup_preview_scroll.set_visible(true);
        } else {
            clear_box(&self.popup_preview_box);
            self.popup_preview_divider.set_visible(false);
            self.popup_preview_scroll.set_visible(false);
        }

        let (_, avail_h) = self.host.last_size();
        if avail_h > 0 {
            self.update_scroll_budgets(avail_h);
        }

        self.host.set_can_target(true);
        self.host.set_visible(true);
        if reduce || was_open {
            self.host.add_css_class("minga-picker-open");
        } else {
            let host_weak = self.host.downgrade();
            glib::idle_add_local_once(move || {
                if let Some(widget) = host_weak.upgrade()
                    && widget.is_visible()
                {
                    widget.add_css_class("minga-picker-open");
                }
            });
        }

        self.update_scroll_budgets(self.host.last_size().1);
        self.maybe_report_fit();
        self.replay_deferred_keys();
    }

    fn close_surface(&self, reduce: bool) {
        let had_focus = entry_has_focus(&self.query_entry);
        self.is_open.set(false);
        self.is_switcher.set(false);
        self.active_generation.set(0);
        self.selected_index.set(None);
        self.selected_item_id.set(0);
        self.last_reported_fit.set(None);
        self.completion_seq.set(None);
        self.deferred_keys.borrow_mut().clear();
        self.reconciler.borrow_mut().reset();
        clear_list_box(&self.list_box);
        self.row_metas.borrow_mut().clear();
        clear_box(&self.popup_preview_box);
        self.popup_preview_divider.set_visible(false);
        self.popup_preview_scroll.set_visible(false);
        self.apply_authoritative_query("");
        self.host.set_can_target(false);
        self.host.remove_css_class("minga-picker-open");
        if had_focus && let Some(root) = self.host.root() {
            root.set_focus(None::<&gtk::Widget>);
        }

        if reduce {
            self.host.set_visible(false);
        } else {
            if let Some(old) = self.hide_timer.borrow_mut().take() {
                old.remove();
            }
            let host_weak = self.host.downgrade();
            let timer_slot = Rc::clone(&self.hide_timer);
            let id = glib::timeout_add_local_once(
                std::time::Duration::from_millis(u64::from(FADE_DURATION_MS)),
                move || {
                    *timer_slot.borrow_mut() = None;
                    if let Some(host) = host_weak.upgrade()
                        && !host.can_target()
                    {
                        host.set_visible(false);
                    }
                },
            );
            *self.hide_timer.borrow_mut() = Some(id);
        }
    }

    fn move_shared_children(&self, is_switcher: bool) {
        if is_switcher {
            self.popup_card.set_visible(false);
            self.switcher_box.set_visible(true);
            if self.query_entry.parent().as_ref() != Some(self.switcher_query_slot.upcast_ref()) {
                self.popup_search_slot.remove(&self.query_entry);
                self.switcher_query_slot.append(&self.query_entry);
            }
            if self.body_box.parent().as_ref() != Some(self.switcher_body_slot.upcast_ref()) {
                self.popup_body_slot.remove(&self.body_box);
                self.switcher_body_slot.append(&self.body_box);
            }
        } else {
            self.switcher_box.set_visible(false);
            self.popup_card.set_visible(true);
            if self.query_entry.parent().as_ref() != Some(self.popup_search_slot.upcast_ref()) {
                self.switcher_query_slot.remove(&self.query_entry);
                self.popup_search_slot.append(&self.query_entry);
            }
            if self.body_box.parent().as_ref() != Some(self.popup_body_slot.upcast_ref()) {
                self.switcher_body_slot.remove(&self.body_box);
                self.popup_body_slot.append(&self.body_box);
            }
        }
    }

    fn update_header(
        &self,
        picker: &PickerChrome,
        title: &str,
        is_switcher: bool,
        is_list_keys: bool,
    ) {
        let mode_prefix = checked_text(&picker.mode_prefix);
        let has_empty = picker.empty.is_some();

        if has_empty {
            self.popup_card.add_css_class("minga-picker-empty-panel");
        } else {
            self.popup_card.remove_css_class("minga-picker-empty-panel");
        }

        if is_switcher {
            self.switcher_title_label
                .set_label(&format!("{title} \u{203a}"));
            if mode_prefix.is_empty() {
                self.switcher_mode_prefix.set_visible(false);
            } else {
                self.switcher_mode_prefix
                    .set_label(&format!("[{mode_prefix}]"));
                self.switcher_mode_prefix
                    .update_property(&[gtk::accessible::Property::Label(&format!(
                        "Picker mode {mode_prefix}"
                    ))]);
                self.switcher_mode_prefix.set_visible(true);
            }
            self.query_entry.set_visible(!is_list_keys);
            self.switcher_query_slot.set_visible(!is_list_keys);
            self.switcher_count_label.set_label(&format!(
                "{} of {}",
                picker.header.filtered_count, picker.header.total_count
            ));
            self.rebuild_switcher_hints(&picker.hints);
        } else {
            if mode_prefix.is_empty() {
                self.popup_mode_prefix.set_visible(false);
            } else {
                self.popup_mode_prefix
                    .set_label(&format!("[{mode_prefix}]"));
                self.popup_mode_prefix
                    .update_property(&[gtk::accessible::Property::Label(&format!(
                        "Picker mode {mode_prefix}"
                    ))]);
                self.popup_mode_prefix.set_visible(true);
            }
            self.popup_title_label.set_label(title);
            self.popup_title_label.set_visible(true);
            if is_list_keys {
                self.query_entry.set_visible(false);
                self.popup_search_slot.set_visible(false);
            } else {
                self.query_entry.set_visible(true);
                self.popup_search_slot.set_visible(true);
            }
            if has_empty && !picker.hints.is_empty() {
                let hints_text = picker
                    .hints
                    .iter()
                    .map(|h| format!("{} {}", checked_text(&h.keys), checked_text(&h.word)))
                    .collect::<Vec<_>>()
                    .join("   ");
                self.popup_hints_label.set_label(&hints_text);
                self.popup_hints_label.set_visible(true);
                self.popup_footer_bar.set_visible(false);
            } else {
                self.popup_hints_label.set_visible(false);
                self.rebuild_popup_footer(&picker.hints);
            }
            if picker.header.total_count > 0 && !has_empty {
                self.popup_count_label.set_label(&format!(
                    "{} / {}",
                    picker.header.filtered_count, picker.header.total_count
                ));
                self.popup_count_label.set_visible(true);
            } else {
                self.popup_count_label.set_visible(false);
            }
        }
    }

    fn rebuild_popup_footer(&self, hints: &[KeyHint]) {
        clear_box(&self.popup_footer_left);
        clear_box(&self.popup_footer_right);
        for hint in hints {
            let key = checked_text(&hint.keys);
            let word = checked_text(&hint.word);
            let pair = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(4)
                .valign(gtk::Align::Center)
                .build();
            let key_lbl = gtk::Label::builder()
                .label(key.as_ref())
                .single_line_mode(true)
                .css_classes(["monospace", "minga-picker-footer-key"])
                .build();
            let word_lbl = gtk::Label::builder()
                .label(word.as_ref())
                .single_line_mode(true)
                .css_classes(["minga-picker-footer-word"])
                .build();
            pair.append(&key_lbl);
            pair.append(&word_lbl);
            pair.update_property(&[gtk::accessible::Property::Label(&format!("{word} {key}"))]);
            if matches!(word.as_ref(), "move" | "close") {
                self.popup_footer_right.append(&pair);
            } else {
                self.popup_footer_left.append(&pair);
            }
        }
        self.popup_footer_bar.set_visible(!hints.is_empty());
    }

    fn rebuild_switcher_hints(&self, hints: &[KeyHint]) {
        clear_box(&self.switcher_hints_box);
        for hint in hints {
            let key = checked_text(&hint.keys);
            let word = checked_text(&hint.word);
            let pill = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::MD as i32)
                .valign(gtk::Align::Center)
                .css_classes(["minga-picker-hint-pill"])
                .build();
            let word_lbl = gtk::Label::builder()
                .label(word.as_ref())
                .single_line_mode(true)
                .css_classes(["minga-picker-hint-label"])
                .build();
            let key_lbl = gtk::Label::builder()
                .label(key.as_ref())
                .single_line_mode(true)
                .valign(gtk::Align::Center)
                .css_classes(["monospace", "minga-picker-hint-key"])
                .build();
            pill.append(&word_lbl);
            pill.append(&key_lbl);
            pill.update_property(&[gtk::accessible::Property::Label(&format!("{word} {key}"))]);
            self.switcher_hints_box.append(&pill);
        }
        self.switcher_hints_box.set_visible(!hints.is_empty());
    }

    fn current_is_narrow(&self) -> bool {
        let width = self.host.last_size().0;
        width > 0 && width < 760
    }

    fn rebuild_body(&self, picker: &PickerChrome, title: &str, is_switcher: bool) {
        self.last_is_narrow.set(self.current_is_narrow());
        // Load status banner (loading / error)
        self.update_load_status(&picker.load_status, title);

        // Empty-list header (next steps)
        if let Some(empty) = &picker.empty {
            self.rebuild_empty_header(&empty.empty);
            self.empty_header_box.set_visible(true);
        } else {
            clear_box(&self.empty_header_box);
            self.empty_header_box.set_visible(false);
        }

        // Items vs empty/no-match state
        clear_list_box(&self.list_box);
        self.row_metas.borrow_mut().clear();

        let query_str = checked_text(&picker.query.text);
        let a11y_val = match picker.load_status.status {
            LOAD_STATUS_LOADING => "Loading".to_string(),
            LOAD_STATUS_ERROR => format!("Error: {}", checked_text(&picker.load_status.message)),
            _ => {
                if picker.items.is_empty() {
                    "No choices".to_string()
                } else {
                    format!("{} choices", picker.items.len())
                }
            }
        };
        self.list_box
            .update_property(&[gtk::accessible::Property::Description(&a11y_val)]);

        if picker.load_status.status == LOAD_STATUS_READY
            && picker.empty.is_none()
            && picker.items.is_empty()
        {
            self.list_scroll.set_visible(false);
            self.selected_index.set(None);
            self.selected_item_id.set(0);
            let msg = if query_str.is_empty() {
                "No items"
            } else if is_switcher {
                "No matches. Change your query or press Escape to return."
            } else {
                "No matches"
            };
            self.status_spinner.stop();
            self.status_spinner.set_visible(false);
            self.status_label.set_label(msg);
            self.status_label
                .set_css_classes(&["minga-picker-status-empty"]);
            self.status_box.set_visible(true);
            return;
        }

        if picker.items.is_empty() {
            self.list_scroll.set_visible(false);
            self.selected_index.set(None);
            self.selected_item_id.set(0);
            return;
        }

        let shows_active_column = picker.items.iter().any(|it| it.flags & FLAG_IS_ACTIVE != 0);
        let shows_annotation_column =
            !is_switcher && picker.items.iter().any(|it| !it.annotation.is_empty());
        let shows_status_column = !is_switcher && picker.items.iter().any(item_has_status);
        let shows_icon_column = picker.items.iter().any(|it| {
            !split_leading_icon(checked_text(&it.label).as_ref())
                .0
                .is_empty()
        });
        let line_number_rail = has_line_number_rail(&picker.items);
        let is_next_step = picker.empty.is_some();
        let effective_layout = if is_switcher || is_next_step {
            GuiPickerRowLayout::Inline
        } else {
            picker.row_layout
        };
        let selected_idx = usize::from(picker.header.selected_index);
        let is_backdrop = self.host.state_flags().contains(gtk::StateFlags::BACKDROP);
        let colors = self.current_colors.get();
        let gen_id = picker.header.activation_generation;

        let mut metas = Vec::with_capacity(picker.items.len());
        for (index, item) in picker.items.iter().enumerate() {
            if let Some(section) = section_header_at(&picker.items, index) {
                self.list_box
                    .append(&build_section_row(&section, false, is_switcher));
                if let Some(notice) = picker
                    .group_notices
                    .iter()
                    .find(|n| checked_text(&n.group) == section.as_str())
                {
                    self.list_box
                        .append(&build_group_notice_row(notice, is_switcher));
                }
            }
            if let Some(subgroup) = subgroup_header_at(&picker.items, index) {
                self.list_box
                    .append(&build_section_row(&subgroup, true, is_switcher));
            }
            let item_columns = if is_switcher || is_next_step {
                None
            } else {
                picker
                    .item_columns
                    .iter()
                    .find(|c| usize::from(c.item_index) == index)
                    .filter(|c| {
                        !c.primary.is_empty() || !c.secondary.is_empty() || !c.tertiary.is_empty()
                    })
            };
            let is_selected = index == selected_idx;
            let meta = self.build_item_row(
                item,
                index,
                item_columns,
                query_str.as_ref(),
                is_selected,
                is_next_step,
                is_switcher,
                effective_layout,
                picker.label_style,
                shows_active_column,
                shows_annotation_column,
                shows_status_column,
                shows_icon_column,
                line_number_rail,
                is_backdrop,
                colors,
                gen_id,
            );
            self.list_box.append(&meta.row);
            metas.push(meta);
        }
        *self.row_metas.borrow_mut() = metas;
        self.list_scroll.set_visible(true);

        if !is_switcher {
            self.popup_divider_top.set_visible(true);
        }
        self.apply_selection_visuals(Some(selected_idx), true);
    }

    fn update_load_status(&self, status: &GuiPickerLoadStatus, title: &str) {
        match status.status {
            LOAD_STATUS_LOADING => {
                self.status_spinner.set_visible(true);
                self.status_spinner.start();
                let msg = checked_text(&status.message);
                let text = if !msg.is_empty() {
                    msg.into_owned()
                } else if title == "Picker" || title.is_empty() {
                    "Loading...".to_string()
                } else {
                    format!("{title}...")
                };
                self.status_label.set_label(&text);
                self.status_label
                    .set_css_classes(&["minga-picker-status-loading"]);
                self.status_box.set_visible(true);
            }
            LOAD_STATUS_ERROR => {
                self.status_spinner.stop();
                self.status_spinner.set_visible(false);
                let msg = checked_text(&status.message);
                self.status_label.set_label(msg.as_ref());
                self.status_label
                    .set_css_classes(&["minga-picker-status-error"]);
                self.status_box.set_visible(true);
            }
            _ => {
                self.status_spinner.stop();
                self.status_spinner.set_visible(false);
                self.status_box.set_visible(false);
            }
        }
    }

    fn rebuild_empty_header(&self, empty: &EmptyList) {
        clear_box(&self.empty_header_box);
        let glyph = checked_text(&empty.glyph);
        let title = checked_text(&empty.title);
        let why = checked_text(&empty.why);

        let title_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .build();
        if !glyph.is_empty() {
            let mut classes = vec!["minga-picker-empty-title"];
            if let Some(state) = SpineState::ALL
                .iter()
                .find(|s| s.token().glyph == glyph.as_ref())
            {
                let role_class = match state.token().role {
                    ColorRole::NeedsYou => "minga-role-needs_you",
                    ColorRole::Minga => "minga-role-minga",
                    ColorRole::Waiting => "minga-role-waiting",
                    ColorRole::Failure => "minga-role-failure",
                    ColorRole::Done => "minga-role-done",
                    _ => "minga-role-text",
                };
                classes.push(role_class);
            }
            let glyph_lbl = gtk::Label::builder()
                .label(glyph.as_ref())
                .valign(gtk::Align::Baseline)
                .css_classes(classes)
                .build();
            title_row.append(&glyph_lbl);
        }
        let title_lbl = gtk::Label::builder()
            .label(title.as_ref())
            .xalign(0.0)
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .hexpand(true)
            .css_classes(["minga-picker-empty-title"])
            .build();
        title_row.append(&title_lbl);
        self.empty_header_box.append(&title_row);

        if !why.is_empty() {
            let why_lbl = gtk::Label::builder()
                .label(why.as_ref())
                .xalign(0.0)
                .wrap(true)
                .wrap_mode(pango::WrapMode::WordChar)
                .hexpand(true)
                .css_classes(["minga-picker-empty-why"])
                .build();
            self.empty_header_box.append(&why_lbl);
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn build_item_row(
        &self,
        item: &PickerItem,
        index: usize,
        item_columns: Option<&PickerItemColumns>,
        query: &str,
        is_selected: bool,
        is_next_step: bool,
        is_drawer: bool,
        row_layout: GuiPickerRowLayout,
        label_style: GuiPickerLabelStyle,
        shows_active_column: bool,
        shows_annotation_column: bool,
        shows_status_column: bool,
        shows_icon_column: bool,
        line_number_rail: bool,
        is_backdrop: bool,
        colors: (Rgb, Rgb, Rgb),
        activation_generation: u32,
    ) -> RowMeta {
        let raw_label = checked_text(&item.label);
        let (icon, display_label, prefix_chars) = split_leading_icon(raw_label.as_ref());
        let desc = checked_text(&item.description);
        let ann = checked_text(&item.annotation);
        let status = checked_text(&item.status);
        let has_status = item_has_status(item);
        let stacks = item_stacks_description(item, is_drawer, row_layout);
        let mono_label = uses_monospaced_label(label_style, is_next_step, is_drawer);
        let is_active = item.flags & FLAG_IS_ACTIVE != 0;
        let is_available = activation_generation != 0 && item.activation_id != 0;

        let outer = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(if is_drawer {
                metrics::spacing::LG as i32
            } else {
                metrics::spacing::SM as i32
            })
            .hexpand(true)
            .build();

        let edge = gtk::Box::builder()
            .vexpand(true)
            .visible(true)
            .css_classes(if is_selected {
                vec!["minga-picker-edge", "minga-picker-edge-active"]
            } else {
                vec!["minga-picker-edge"]
            })
            .build();
        outer.append(&edge);

        let content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(if row_layout != GuiPickerRowLayout::Inline {
                metrics::spacing::LG as i32
            } else {
                metrics::spacing::SM as i32
            })
            .hexpand(true)
            .valign(gtk::Align::Center)
            .build();

        if shows_active_column {
            content.append(&build_active_dot(is_active));
        }

        if !icon.is_empty() {
            let icon_lbl = gtk::Label::builder()
                .label(icon)
                .width_request(18)
                .xalign(0.5)
                .single_line_mode(true)
                .valign(gtk::Align::Center)
                .css_classes(["monospace", "minga-text-emphasis"])
                .build();
            icon_lbl.set_accessible_role(gtk::AccessibleRole::Presentation);
            if item.icon_color != 0 {
                let attrs = pango::AttrList::new();
                let r = (((item.icon_color >> 16) & 0xFF) as u16) * 257;
                let g = (((item.icon_color >> 8) & 0xFF) as u16) * 257;
                let b = ((item.icon_color & 0xFF) as u16) * 257;
                attrs.insert(pango::AttrColor::new_foreground(r, g, b));
                icon_lbl.set_attributes(Some(&attrs));
            } else {
                icon_lbl.add_css_class("minga-muted");
            }
            content.append(&icon_lbl);
        } else if shows_icon_column {
            let spacer = gtk::Box::builder().width_request(18).build();
            spacer.set_accessible_role(gtk::AccessibleRole::Presentation);
            content.append(&spacer);
        }

        let mut label_classes = vec!["minga-text-emphasis"];
        if mono_label {
            label_classes.push("monospace");
        }
        let label_widget = gtk::Label::builder()
            .label(display_label)
            .xalign(0.0)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(label_classes)
            .build();
        let label_ranges = if is_next_step {
            Vec::new()
        } else {
            display_match_byte_ranges(display_label, &item.match_positions, prefix_chars)
        };
        label_widget
            .set_attributes(build_highlight_attrs(&label_ranges, is_backdrop, colors).as_ref());

        let desc_ranges = if desc.is_empty() {
            Vec::new()
        } else {
            fuzzy_match_byte_ranges(desc.as_ref(), query)
        };
        let is_aligned = row_layout != GuiPickerRowLayout::Inline;
        let desc_widget = if desc.is_empty() && !is_aligned {
            None
        } else {
            let (classes, ellipsize, width, xalign, hexpand) = match row_layout {
                GuiPickerRowLayout::AlignedValueRail => (
                    vec!["monospace", "minga-text-body", "minga-picker-value-rail"],
                    pango::EllipsizeMode::End,
                    Some(144),
                    0.0,
                    false,
                ),
                GuiPickerRowLayout::AlignedRail if shows_active_column => (
                    if mono_label {
                        vec!["monospace", "minga-text-body", "minga-picker-desc"]
                    } else {
                        vec!["minga-text-body", "minga-picker-desc"]
                    },
                    if mono_label {
                        pango::EllipsizeMode::Start
                    } else {
                        pango::EllipsizeMode::End
                    },
                    None,
                    0.0,
                    true,
                ),
                GuiPickerRowLayout::AlignedRail if mono_label && line_number_rail => (
                    vec![
                        "monospace",
                        "minga-text-body",
                        "minga-picker-desc",
                        "minga-picker-tabular-rail",
                    ],
                    pango::EllipsizeMode::End,
                    Some(60),
                    1.0,
                    false,
                ),
                GuiPickerRowLayout::AlignedRail => (
                    if mono_label {
                        vec![
                            "monospace",
                            "minga-text-body",
                            "minga-picker-desc",
                            "minga-picker-tabular-rail",
                        ]
                    } else {
                        vec!["monospace", "minga-text-body", "minga-picker-desc"]
                    },
                    if mono_label {
                        pango::EllipsizeMode::Start
                    } else {
                        pango::EllipsizeMode::End
                    },
                    Some(if mono_label { 220 } else { 185 }),
                    0.0,
                    false,
                ),
                GuiPickerRowLayout::Inline => (
                    vec!["minga-text-body", "minga-picker-desc"],
                    if has_status {
                        pango::EllipsizeMode::End
                    } else {
                        pango::EllipsizeMode::Start
                    },
                    None,
                    0.0,
                    true,
                ),
            };
            let lbl = gtk::Label::builder()
                .label(desc.as_ref())
                .xalign(xalign)
                .hexpand(hexpand)
                .single_line_mode(true)
                .ellipsize(ellipsize)
                .css_classes(classes)
                .build();
            if let Some(w) = width {
                lbl.set_width_request(w);
            }
            lbl.set_attributes(build_highlight_attrs(&desc_ranges, is_backdrop, colors).as_ref());
            Some(lbl)
        };

        let ann_widget = if row_layout == GuiPickerRowLayout::AlignedValueRail {
            let lbl = gtk::Label::builder()
                .label(ann.as_ref())
                .xalign(0.0)
                .hexpand(true)
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::End)
                .valign(gtk::Align::Center)
                .css_classes(["minga-text-body", "minga-picker-desc"])
                .build();
            Some(lbl)
        } else if ann.is_empty() && !shows_annotation_column {
            None
        } else {
            let mut classes = vec!["monospace", "minga-text-small", "minga-picker-annotation"];
            if is_next_step {
                classes.push("minga-picker-annotation-step");
            } else if !is_drawer {
                classes.push("minga-picker-annotation-inline");
            }
            let lbl = gtk::Label::builder()
                .label(ann.as_ref())
                .xalign(0.0)
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::End)
                .valign(gtk::Align::Center)
                .css_classes(classes)
                .build();
            if shows_annotation_column {
                lbl.set_width_request(74);
            }
            Some(lbl)
        };

        let chip_widget = if has_status {
            Some(build_status_chip(status.as_ref(), item.status_tone))
        } else {
            None
        };

        let is_narrow = self.current_is_narrow();
        if let Some(cols) = item_columns {
            let has_second = !desc.is_empty() || !ann.is_empty() || has_status;
            let vbox = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(metrics::spacing::HAIRLINE as i32)
                .hexpand(true)
                .valign(gtk::Align::Center)
                .build();
            let top = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(if is_narrow {
                    metrics::spacing::MD as i32
                } else {
                    metrics::spacing::LG as i32
                })
                .hexpand(true)
                .build();
            label_widget.set_hexpand(true);
            top.append(&label_widget);
            if !is_narrow {
                top.append(&build_column_cell(&cols.primary, 146, true));
            }
            top.append(&build_column_cell(
                &cols.secondary,
                if is_narrow { 62 } else { 70 },
                true,
            ));
            top.append(&build_column_cell(
                &cols.tertiary,
                if is_narrow { 106 } else { 128 },
                false,
            ));
            vbox.append(&top);
            if has_second {
                let bottom = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(metrics::spacing::SM as i32)
                    .hexpand(true)
                    .build();
                if let Some(d) = &desc_widget {
                    bottom.append(d);
                } else {
                    let spacer = gtk::Box::builder().hexpand(true).build();
                    bottom.append(&spacer);
                }
                if let Some(a) = &ann_widget {
                    bottom.append(a);
                }
                if let Some(c) = &chip_widget {
                    bottom.append(c);
                }
                vbox.append(&bottom);
            }
            content.append(&vbox);
        } else if stacks {
            let vbox = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(metrics::spacing::HAIRLINE as i32)
                .hexpand(true)
                .valign(gtk::Align::Center)
                .build();
            let top = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::SM as i32)
                .hexpand(true)
                .build();
            let spacer = gtk::Box::builder().hexpand(true).build();
            top.append(&label_widget);
            top.append(&spacer);
            if let Some(a) = &ann_widget {
                top.append(a);
            }
            if let Some(c) = &chip_widget {
                top.append(c);
            }
            vbox.append(&top);
            if let Some(d) = &desc_widget {
                vbox.append(d);
            }
            content.append(&vbox);
        } else if row_layout == GuiPickerRowLayout::AlignedValueRail {
            label_widget.set_width_request(148);
            label_widget.set_hexpand(false);
            content.append(&label_widget);
            if let Some(d) = &desc_widget {
                content.append(d);
            }
            if let Some(a) = &ann_widget {
                content.append(a);
            }
            if shows_status_column {
                let slot = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .halign(gtk::Align::End)
                    .valign(gtk::Align::Center)
                    .width_request(68)
                    .build();
                if let Some(c) = &chip_widget {
                    c.set_halign(gtk::Align::End);
                    slot.append(c);
                }
                content.append(&slot);
            }
        } else if row_layout == GuiPickerRowLayout::AlignedRail {
            if shows_active_column {
                label_widget.set_width_request(190);
                label_widget.set_hexpand(false);
            } else {
                label_widget.set_hexpand(true);
            }
            content.append(&label_widget);
            if let Some(d) = &desc_widget {
                content.append(d);
            }
            if let Some(a) = &ann_widget {
                content.append(a);
            }
            if shows_status_column {
                if shows_active_column {
                    if let Some(c) = &chip_widget {
                        content.append(c);
                    }
                } else {
                    let slot = gtk::Box::builder()
                        .orientation(gtk::Orientation::Horizontal)
                        .halign(gtk::Align::End)
                        .valign(gtk::Align::Center)
                        .width_request(68)
                        .build();
                    if let Some(c) = &chip_widget {
                        c.set_halign(gtk::Align::End);
                        slot.append(c);
                    }
                    content.append(&slot);
                }
            }
        } else {
            content.append(&label_widget);
            if let Some(d) = &desc_widget {
                d.set_margin_start(metrics::spacing::SM as i32);
                content.append(d);
            } else {
                let spacer = gtk::Box::builder().hexpand(true).build();
                content.append(&spacer);
            }
            if let Some(a) = &ann_widget {
                content.append(a);
            }
            if let Some(c) = &chip_widget {
                content.append(c);
            }
        }

        outer.append(&content);

        let mut row_classes = vec!["minga-picker-row"];
        if item_columns.is_some() {
            row_classes.push("minga-picker-row-columns");
        }
        if stacks || (item_columns.is_some() && (!desc.is_empty() || !ann.is_empty() || has_status))
        {
            row_classes.push("minga-picker-row-stacked");
        }
        if !is_available {
            row_classes.push("minga-picker-row-disabled");
        }
        if is_next_step {
            row_classes.push("minga-picker-row-next-step");
        }
        let row = gtk::ListBoxRow::builder()
            .child(&outer)
            .activatable(is_available)
            .selectable(false)
            .focus_on_click(false)
            .can_focus(false)
            .css_classes(row_classes)
            .build();
        if is_available {
            row.set_cursor_from_name(Some("pointer"));
        }

        // Right-click (button 3) -> ActMenuTarget::Picker
        if is_available {
            let secondary = gtk::GestureClick::new();
            secondary.set_button(gdk::BUTTON_SECONDARY);
            let sink = self.sink.clone();
            let activation_id = item.activation_id;
            secondary.connect_pressed(move |gesture, _, _, _| {
                gesture.set_state(gtk::EventSequenceState::Claimed);
                sink.action(GuiAction::ActMenuTarget(ActMenuTarget::Picker {
                    generation: activation_generation,
                    activation_id,
                }));
            });
            row.add_controller(secondary);
        }

        let accessible_label = row_accessibility_label(item);
        let accessible_value_base = {
            let mut parts = Vec::new();
            if is_active {
                parts.push("current".to_string());
            }
            if has_status {
                parts.push(status.into_owned());
            }
            if !is_available {
                parts.push("unavailable".to_string());
            }
            if !desc.is_empty() {
                parts.push(desc.into_owned());
            }
            parts.join(", ")
        };
        let acc_val = if accessible_value_base.is_empty() {
            if is_selected { "selected" } else { "available" }.to_string()
        } else {
            format!(
                "{}, {}",
                if is_selected { "selected" } else { "available" },
                accessible_value_base
            )
        };
        row.update_property(&[
            gtk::accessible::Property::Label(&accessible_label),
            gtk::accessible::Property::Description(&acc_val),
        ]);
        row.update_state(&[gtk::accessible::State::Selected(Some(is_selected))]);

        RowMeta {
            row,
            edge,
            label: label_widget,
            label_ranges,
            desc_label: desc_widget,
            desc_ranges,
            item_index: index,
            activation_id: item.activation_id,
            accessible_label,
            accessible_value_base,
            is_active,
            is_available,
        }
    }

    fn update_selection(&self, picker: &PickerChrome) {
        let selected_idx = usize::from(picker.header.selected_index);
        self.apply_selection_visuals(Some(selected_idx), false);
    }

    fn apply_selection_visuals(&self, selected_idx: Option<usize>, rebuild: bool) {
        let prev_idx = self.selected_index.get();
        let prev_id = self.selected_item_id.get();
        self.selected_index.set(selected_idx);

        let metas = self.row_metas.borrow();
        let mut selected_meta: Option<&RowMeta> = None;
        for meta in metas.iter() {
            let is_selected = selected_idx == Some(meta.item_index);
            if is_selected {
                selected_meta = Some(meta);
                meta.edge.add_css_class("minga-picker-edge-active");
                meta.row.add_css_class("minga-picker-row-selected");
            } else {
                meta.edge.remove_css_class("minga-picker-edge-active");
                meta.row.remove_css_class("minga-picker-row-selected");
            }
            let val = if meta.accessible_value_base.is_empty() {
                if is_selected { "selected" } else { "available" }.to_string()
            } else {
                format!(
                    "{}, {}",
                    if is_selected { "selected" } else { "available" },
                    meta.accessible_value_base
                )
            };
            meta.row
                .update_property(&[gtk::accessible::Property::Description(&val)]);
            meta.row
                .update_state(&[gtk::accessible::State::Selected(Some(is_selected))]);
        }

        if let Some(meta) = selected_meta {
            self.selected_item_id.set(meta.activation_id);
            scroll_row_into_view(&self.list_scroll, &self.list_box, &meta.row);
            let selection_changed = if !rebuild {
                prev_idx != selected_idx || prev_id != meta.activation_id
            } else {
                prev_id != 0 && prev_id != meta.activation_id
            };
            if selection_changed {
                let announcement = if meta.is_active {
                    format!("{}, current", meta.accessible_label)
                } else {
                    meta.accessible_label.clone()
                };
                *self.last_announced.borrow_mut() = Some(announcement.clone());
                self.list_box
                    .announce(&announcement, gtk::AccessibleAnnouncementPriority::Medium);
            }
        } else {
            self.selected_item_id.set(0);
        }
    }

    fn handle_outside_press(&self, x: f64, y: f64) -> bool {
        if !self.is_open.get() {
            return false;
        }
        let panel: &gtk::Widget = if self.is_switcher.get() {
            self.switcher_box.upcast_ref()
        } else {
            self.popup_card.upcast_ref()
        };
        let inside = panel
            .compute_bounds(&self.host)
            .is_some_and(|b| b.contains_point(&graphene::Point::new(x as f32, y as f32)));
        if !inside {
            self.sink.action(GuiAction::SemanticItemActivate {
                activation: SemanticActivation::PickerDismiss,
                generation: self.active_generation.get(),
                item_id: Vec::new(),
            });
            true
        } else {
            false
        }
    }

    fn sync_row_match_attrs(&self, is_backdrop: bool) {
        let colors = self.current_colors.get();
        for meta in self.row_metas.borrow().iter() {
            meta.label.set_attributes(
                build_highlight_attrs(&meta.label_ranges, is_backdrop, colors).as_ref(),
            );
            if let Some(desc_lbl) = &meta.desc_label {
                desc_lbl.set_attributes(
                    build_highlight_attrs(&meta.desc_ranges, is_backdrop, colors).as_ref(),
                );
            }
        }
    }

    fn rebuild_preview(&self, lines: &[PreviewLine]) {
        clear_box(&self.popup_preview_box);
        for line in lines {
            let mut full = String::new();
            let mut spans: Vec<(u32, u32, u32, bool)> = Vec::with_capacity(line.segments.len());
            for seg in &line.segments {
                let text = checked_text(&seg.text);
                if text.is_empty() {
                    continue;
                }
                let start = full.len() as u32;
                full.push_str(text.as_ref());
                let end = full.len() as u32;
                spans.push((start, end, seg.fg, seg.flags & 0x01 != 0));
            }
            let attrs = pango::AttrList::new();
            for (start, end, fg, bold) in spans {
                let r = (((fg >> 16) & 0xFF) as u16) * 257;
                let g = (((fg >> 8) & 0xFF) as u16) * 257;
                let b = ((fg & 0xFF) as u16) * 257;
                let mut color = pango::AttrColor::new_foreground(r, g, b);
                color.set_start_index(start);
                color.set_end_index(end);
                attrs.insert(color);
                if bold {
                    let mut weight = pango::AttrInt::new_weight(pango::Weight::Bold);
                    weight.set_start_index(start);
                    weight.set_end_index(end);
                    attrs.insert(weight);
                }
            }
            let lbl = gtk::Label::builder()
                .label(&full)
                .xalign(0.0)
                .wrap(true)
                .wrap_mode(pango::WrapMode::WordChar)
                .selectable(true)
                .can_focus(false)
                .css_classes(["monospace", "minga-picker-preview-line"])
                .build();
            lbl.set_attributes(Some(&attrs));
            self.popup_preview_box.append(&lbl);
        }
    }

    fn update_scroll_budgets(&self, avail_height: i32) {
        if avail_height <= 0 || !self.is_open.get() {
            return;
        }
        if self.is_switcher.get() {
            let drawer_h = ((f64::from(avail_height) * DRAWER_DEFAULT_SHARE).round() as i32)
                .max(DRAWER_MIN_HEIGHT_PX)
                .min(avail_height);
            let reserved = metrics::list_drawer::HEADER_HEIGHT_PX as i32
                + metrics::spacing::PIXEL as i32
                + metrics::spacing::SM as i32;
            let list_max = (drawer_h - reserved).max(DRAWER_ITEM_HEIGHT_PX);
            self.list_scroll.set_min_content_height(-1);
            self.list_scroll.set_max_content_height(list_max);
            self.list_scroll.set_min_content_height(0);
        } else {
            let max_list = (f64::from(avail_height) * POPUP_LIST_HEIGHT_SHARE)
                .max(POPUP_MIN_LIST_HEIGHT_PX)
                .round() as i32;
            self.list_scroll.set_min_content_height(-1);
            self.list_scroll.set_max_content_height(max_list);
            self.list_scroll.set_min_content_height(0);

            let max_preview =
                ((f64::from(avail_height) * POPUP_PREVIEW_HEIGHT_SHARE).round() as i32).max(60);
            self.popup_preview_scroll.set_min_content_height(-1);
            self.popup_preview_scroll
                .set_max_content_height(max_preview);
        }
    }

    fn maybe_report_fit(&self) {
        let borrowed = self.current_picker.borrow();
        let Some(picker) = borrowed.as_ref() else {
            return;
        };
        let generation = picker.header.activation_generation;
        if !self.is_open.get() || generation == 0 || picker.items.is_empty() {
            return;
        }
        let rows = if self.is_switcher.get() {
            let vadj = self.list_scroll.vadjustment();
            let page = vadj.page_size();
            let viewport_h = if page > 0.0 {
                page
            } else {
                f64::from(self.list_scroll.max_content_height())
            };
            visible_drawer_rows(&picker.items, vadj.value(), viewport_h)
        } else {
            let list_h = f64::from(self.list_scroll.max_content_height().max(1));
            let row_layout = if picker.empty.is_some() {
                GuiPickerRowLayout::Inline
            } else {
                picker.row_layout
            };
            visible_popup_row_count_with_extras(
                &picker.items,
                list_h,
                usize::from(picker.header.selected_index),
                row_layout,
                &picker.item_columns,
                &picker.group_notices,
            )
        };
        if rows == 0 {
            return;
        }
        let next = (generation, rows);
        if self.last_reported_fit.get() != Some(next) {
            self.last_reported_fit.set(Some(next));
            self.sink.action(GuiAction::PickerFit { generation, rows });
        }
    }

    fn activate_list_row(&self, row: &gtk::ListBoxRow) {
        let generation = self.active_generation.get();
        if generation == 0 {
            return;
        }
        let metas = self.row_metas.borrow();
        let Some(meta) = metas.iter().find(|m| &m.row == row) else {
            return;
        };
        if !meta.is_available {
            return;
        }
        self.sink.action(GuiAction::SemanticItemActivate {
            activation: SemanticActivation::PickerActivateItem,
            generation,
            item_id: meta.activation_id.to_be_bytes().to_vec(),
        });
    }

    fn apply_authoritative_query(&self, text: &str) {
        let current = self.query_entry.text();
        if current.as_str() == text {
            return;
        }
        let prev_pos = self.query_entry.position();
        let next_pos = adopted_caret_position(prev_pos, current.as_str(), text);
        self.applying_authoritative_text.set(true);
        self.query_entry.set_text(text);
        self.query_entry.set_position(next_pos);
        self.applying_authoritative_text.set(false);
    }

    fn handle_local_query_change(&self, entry: &gtk::Entry) {
        if self.applying_authoritative_text.get() {
            return;
        }
        let text = entry.text().to_string();
        if !query_fits_wire(&text) {
            return;
        }
        let Some(edit) = self.reconciler.borrow_mut().record_local_edit(&text) else {
            return;
        };
        self.sink.action(GuiAction::PickerQueryChanged {
            generation: edit.generation,
            edit_seq: edit.sequence,
            query: edit.text.into_bytes(),
        });
    }

    fn handle_query_key_pressed(
        &self,
        keyval: gdk::Key,
        unshifted: Option<gdk::Key>,
        state: gdk::ModifierType,
    ) -> glib::Propagation {
        if self.composing.get() {
            return glib::Propagation::Proceed;
        }
        if self.completion_seq.get().is_some() && !self.replaying.get() {
            self.deferred_keys.borrow_mut().push_back(DeferredKey::Key {
                keyval,
                unshifted,
                state,
            });
            return glib::Propagation::Stop;
        }

        let route = keys::route(keyval, unshifted, state);
        let keys_list = self
            .current_picker
            .borrow()
            .as_ref()
            .map(|p| p.keys.clone())
            .unwrap_or_default();
        let is_empty = self.query_entry.text().is_empty();

        match route_query_key(route, is_empty, &keys_list) {
            QueryKeyDecision::Forward {
                codepoint,
                modifiers,
                completes_query,
            } => {
                self.sink.key(codepoint, modifiers);
                if completes_query {
                    self.completion_seq.set(Some(self.sink.last_key_seq()));
                }
                glib::Propagation::Stop
            }
            QueryKeyDecision::DeleteWordBackward => {
                delete_word_backward(&self.query_entry);
                glib::Propagation::Stop
            }
            QueryKeyDecision::DeleteToLineStart => {
                delete_to_line_start(&self.query_entry);
                glib::Propagation::Stop
            }
            QueryKeyDecision::CopySelection => {
                if let Some((start, end)) = self.query_entry.selection_bounds() {
                    let s = start.min(end) as usize;
                    let e = start.max(end) as usize;
                    let text: String = self
                        .query_entry
                        .text()
                        .chars()
                        .skip(s)
                        .take(e.saturating_sub(s))
                        .collect();
                    if !text.is_empty() {
                        self.query_entry.clipboard().set_text(&text);
                    }
                }
                glib::Propagation::Stop
            }
            QueryKeyDecision::PasteClipboard => {
                let entry = self.query_entry.clone();
                self.query_entry.clipboard().read_text_async(
                    None::<&gio::Cancellable>,
                    move |res| {
                        if let Ok(Some(text)) = res
                            && !text.is_empty()
                        {
                            if let Some((start, end)) = entry.selection_bounds() {
                                entry.delete_text(start.min(end), start.max(end));
                            }
                            let mut pos = entry.position();
                            entry.insert_text(&text, &mut pos);
                            entry.set_position(pos);
                        }
                    },
                );
                glib::Propagation::Stop
            }
            QueryKeyDecision::DismissFallback => {
                self.sink.action(GuiAction::SemanticItemActivate {
                    activation: SemanticActivation::PickerDismiss,
                    generation: self.active_generation.get(),
                    item_id: Vec::new(),
                });
                glib::Propagation::Stop
            }
            QueryKeyDecision::Ignore => glib::Propagation::Stop,
            QueryKeyDecision::Native => glib::Propagation::Proceed,
        }
    }

    fn replay_deferred_keys(&self) {
        if self.replaying.get() || self.completion_seq.get().is_some() || !self.is_open.get() {
            return;
        }
        self.replaying.set(true);
        while self.completion_seq.get().is_none() && self.is_open.get() {
            let next = self.deferred_keys.borrow_mut().pop_front();
            let Some(DeferredKey::Key {
                keyval,
                unshifted,
                state,
            }) = next
            else {
                break;
            };
            let decision = self.handle_query_key_pressed(keyval, unshifted, state);
            if decision == glib::Propagation::Proceed {
                if let Some(ch) = keyval.to_unicode()
                    && !ch.is_control()
                {
                    let mut pos = self.query_entry.position();
                    let mut buf = [0u8; 4];
                    let s = ch.encode_utf8(&mut buf);
                    self.query_entry.insert_text(s, &mut pos);
                    self.query_entry.set_position(pos);
                } else if keyval == gdk::Key::BackSpace {
                    let pos = self.query_entry.position();
                    if pos > 0 {
                        self.query_entry.delete_text(pos - 1, pos);
                    }
                }
            }
        }
        self.replaying.set(false);
    }
}

fn entry_has_focus(entry: &gtk::Entry) -> bool {
    entry.has_focus() || entry.delegate().is_some_and(|d| d.has_focus())
}

fn delete_word_backward(entry: &gtk::Entry) {
    let pos = entry.position().max(0) as usize;
    if pos == 0 {
        return;
    }
    let text = entry.text();
    let chars: Vec<char> = text.chars().take(pos).collect();
    let mut start = chars.len();
    while start > 0 && !chars[start - 1].is_alphanumeric() && chars[start - 1] != '_' {
        start -= 1;
    }
    while start > 0 && (chars[start - 1].is_alphanumeric() || chars[start - 1] == '_') {
        start -= 1;
    }
    entry.delete_text(start as i32, pos as i32);
}

fn delete_to_line_start(entry: &gtk::Entry) {
    let pos = entry.position();
    if pos > 0 {
        entry.delete_text(0, pos);
    }
}

fn build_highlight_attrs(
    ranges: &[(u32, u32)],
    is_backdrop: bool,
    (focus_rgb, _text_rgb, muted_rgb): (Rgb, Rgb, Rgb),
) -> Option<pango::AttrList> {
    if ranges.is_empty() {
        return None;
    }
    let attrs = pango::AttrList::new();
    let rgb = if is_backdrop { muted_rgb } else { focus_rgb };
    let r = u16::from(rgb.0) * 257;
    let g = u16::from(rgb.1) * 257;
    let b = u16::from(rgb.2) * 257;
    for &(start, end) in ranges {
        let mut weight = pango::AttrInt::new_weight(pango::Weight::Semibold);
        weight.set_start_index(start);
        weight.set_end_index(end);
        attrs.insert(weight);

        let mut fg = pango::AttrColor::new_foreground(r, g, b);
        fg.set_start_index(start);
        fg.set_end_index(end);
        attrs.insert(fg);
    }
    Some(attrs)
}

fn build_column_cell(bytes: &[u8], width: i32, tabular: bool) -> gtk::Label {
    let text = checked_text(bytes);
    let mut classes = vec!["minga-text-body", "minga-picker-desc"];
    if tabular {
        classes.push("monospace");
        classes.push("minga-picker-tabular-rail");
    }
    let lbl = gtk::Label::builder()
        .label(text.as_ref())
        .xalign(0.0)
        .width_request(width)
        .single_line_mode(true)
        .ellipsize(pango::EllipsizeMode::End)
        .css_classes(classes)
        .build();
    if text.is_empty() {
        lbl.set_accessible_role(gtk::AccessibleRole::Presentation);
    }
    lbl
}

fn build_group_notice_row(notice: &PickerGroupNotice, is_switcher: bool) -> gtk::ListBoxRow {
    let hbox = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::MD as i32)
        .valign(gtk::Align::Center)
        .build();
    let status = checked_text(&notice.status);
    if !status.is_empty() && notice.status_tone != PickerStatusTone::None {
        hbox.append(&build_status_chip(status.as_ref(), notice.status_tone));
    }
    let message = checked_text(&notice.message);
    let msg_lbl = gtk::Label::builder()
        .label(message.as_ref())
        .xalign(0.0)
        .hexpand(true)
        .wrap(true)
        .wrap_mode(pango::WrapMode::WordChar)
        .css_classes(["minga-text-body", "minga-picker-desc"])
        .build();
    hbox.append(&msg_lbl);
    gtk::ListBoxRow::builder()
        .child(&hbox)
        .activatable(false)
        .selectable(false)
        .focus_on_click(false)
        .can_focus(false)
        .css_classes(if is_switcher {
            vec!["minga-picker-group-notice", "minga-picker-switcher-notice"]
        } else {
            vec!["minga-picker-group-notice"]
        })
        .build()
}

fn build_section_row(title: &str, is_subgroup: bool, is_switcher: bool) -> gtk::ListBoxRow {
    let display = if !is_switcher && !is_subgroup {
        title.to_uppercase()
    } else {
        title.to_string()
    };
    let hbox = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(10)
        .valign(gtk::Align::Center)
        .build();
    let lbl = gtk::Label::builder()
        .label(&display)
        .xalign(0.0)
        .single_line_mode(true)
        .accessible_role(gtk::AccessibleRole::Heading)
        .build();
    if is_switcher || is_subgroup {
        lbl.set_ellipsize(pango::EllipsizeMode::End);
    }
    hbox.append(&lbl);
    if !is_switcher && !is_subgroup {
        let rule = gtk::Box::builder()
            .hexpand(true)
            .valign(gtk::Align::Center)
            .height_request(1)
            .css_classes(["minga-picker-section-rule"])
            .build();
        rule.set_accessible_role(gtk::AccessibleRole::Presentation);
        hbox.append(&rule);
    }
    gtk::ListBoxRow::builder()
        .child(&hbox)
        .selectable(false)
        .activatable(false)
        .can_focus(false)
        .accessible_role(gtk::AccessibleRole::Heading)
        .css_classes([if is_subgroup {
            "minga-picker-subgroup"
        } else {
            "minga-picker-section"
        }])
        .build()
}

fn build_status_chip(status: &str, tone: PickerStatusTone) -> gtk::Box {
    let chip = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::XS as i32)
        .valign(gtk::Align::Center)
        .css_classes(["minga-picker-chip", status_tone_css_class(tone)])
        .build();
    let glyph = status_tone_glyph(tone);
    if !glyph.is_empty() {
        let glyph_lbl = gtk::Label::builder()
            .label(glyph)
            .single_line_mode(true)
            .accessible_role(gtk::AccessibleRole::Presentation)
            .build();
        chip.append(&glyph_lbl);
    }
    let text_lbl = gtk::Label::builder()
        .label(status)
        .single_line_mode(true)
        .build();
    chip.append(&text_lbl);
    chip
}

fn build_active_dot(active: bool) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .width_request(14)
        .height_request(14)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes(["minga-picker-active-dot"])
        .build();
    if active {
        area.set_draw_func(|area, cr, w, h| {
            let color = area.color();
            cr.set_source_rgba(
                f64::from(color.red()),
                f64::from(color.green()),
                f64::from(color.blue()),
                f64::from(color.alpha()),
            );
            let r = 3.5;
            cr.arc(
                f64::from(w) / 2.0,
                f64::from(h) / 2.0,
                r,
                0.0,
                std::f64::consts::TAU,
            );
            let _ = cr.fill();
        });
    }
    area
}

fn scroll_row_into_view(scroll: &gtk::ScrolledWindow, list: &gtk::ListBox, row: &gtk::ListBoxRow) {
    let Some(bounds) = row.compute_bounds(list) else {
        return;
    };
    let adj = scroll.vadjustment();
    let row_top = f64::from(bounds.y());
    let row_bottom = row_top + f64::from(bounds.height());
    let page = adj.page_size();
    let current = adj.value();
    if row_top < current {
        adj.set_value(row_top);
    } else if page > 0.0 && row_bottom > current + page {
        adj.set_value((row_bottom - page).max(0.0));
    }
}

fn clear_box(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

fn clear_list_box(list: &gtk::ListBox) {
    while let Some(child) = list.first_child() {
        list.remove(&child);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn item(label: &str) -> PickerItem {
        PickerItem {
            label: label.as_bytes().to_vec(),
            activation_id: 1,
            ..PickerItem::default()
        }
    }

    #[test]
    fn shared_query_echo_cases() {
        let fixture = include_str!("../../../../test/fixtures/picker_query_echo.tsv");
        assert!(fixture.lines().any(|row| row.starts_with("echo\t")));
        let mut reconciler = PickerQueryReconciler::new();
        let mut scenario = "";
        for row in fixture
            .lines()
            .filter(|row| !row.is_empty() && !row.starts_with('#'))
        {
            let fields: Vec<_> = row.split('\t').collect();
            let number = |field: &str| {
                field
                    .parse()
                    .unwrap_or_else(|_| panic!("{scenario}: invalid number in {row:?}"))
            };
            match fields.as_slice() {
                ["case", name] => {
                    reconciler = PickerQueryReconciler::new();
                    scenario = name;
                }
                ["edit", generation, sequence, text] => {
                    assert_eq!(
                        reconciler.record_local_edit(text),
                        Some(QueryEdit {
                            generation: number(generation),
                            sequence: number(sequence),
                            text: (*text).to_owned(),
                        }),
                        "{scenario}: {row:?}",
                    );
                }
                [
                    "echo",
                    generation,
                    acknowledged,
                    text,
                    decision @ ("adopt" | "ignore"),
                ] => {
                    let adopted =
                        reconciler.reconcile(number(generation), number(acknowledged), text);
                    assert_eq!(
                        adopted.as_deref(),
                        (*decision == "adopt").then_some(*text),
                        "{scenario}: {row:?}",
                    );
                }
                _ => panic!("Invalid picker query fixture row: {row:?}"),
            }
        }
    }

    #[test]
    fn adopted_caret_keeps_end_on_completion_and_clamps_mid_query() {
        assert_eq!(adopted_caret_position(5, "~/pro", "~/projects/"), 11);
        assert_eq!(adopted_caret_position(-1, "abc", "abcdef"), 6);
        assert_eq!(adopted_caret_position(2, "abcdef", "ab"), 2);
        assert_eq!(adopted_caret_position(2, "abcdef", "abcdefg"), 2);
    }

    #[test]
    fn leading_pua_icon_and_match_positions_shift_accurately() {
        let label = "\u{f0e7} editor.ex";
        let (icon, display, prefix) = split_leading_icon(label);
        assert_eq!(icon, "\u{f0e7}");
        assert_eq!(display, "editor.ex");
        assert_eq!(prefix, 2);
        assert_eq!(
            display_match_byte_ranges(display, &[2, 3, 4], prefix),
            vec![(0, 3)]
        );
    }

    #[test]
    fn fuzzy_match_finds_space_separated_segments() {
        let ranges = fuzzy_match_byte_ranges("lib/minga/editor.ex", "min ed");
        // "min" -> m(4), i(5), n(6); "ed" -> e(10), d(11)
        assert_eq!(ranges, vec![(4, 7), (10, 12)]);
    }

    #[test]
    fn section_and_subgroup_headers_deduplicate_consecutive_groups() {
        let mut a = item("a.ex");
        a.group = b"Changed".to_vec();
        a.subgroup = b"Task 1".to_vec();
        let mut b = item("b.ex");
        b.group = b"Changed".to_vec();
        b.subgroup = b"Task 1".to_vec();
        let mut c = item("c.ex");
        c.group = b"Changed".to_vec();
        c.subgroup = b"Task 2".to_vec();
        let items = [a, b, c];

        assert_eq!(section_header_at(&items, 0).as_deref(), Some("Changed"));
        assert_eq!(subgroup_header_at(&items, 0).as_deref(), Some("Task 1"));
        assert_eq!(section_header_at(&items, 1), None);
        assert_eq!(subgroup_header_at(&items, 1), None);
        assert_eq!(section_header_at(&items, 2), None);
        assert_eq!(subgroup_header_at(&items, 2).as_deref(), Some("Task 2"));
    }

    #[test]
    fn visible_popup_and_drawer_row_counts_respect_headers_and_height() {
        let items: Vec<PickerItem> = (0..10).map(|i| item(&format!("f{i}.ex"))).collect();
        // 5 * 25 = 125 <= 140.5 < 6 * 25 = 150
        assert_eq!(
            visible_popup_row_count(&items, 140.0, 5, GuiPickerRowLayout::Inline),
            5
        );
        // 32 px rows + 2 px gaps: 3 rows = 32 + 2 + 32 + 2 + 32 = 100 px
        assert_eq!(visible_drawer_rows(&items, 0.0, 100.0), 3);
    }

    #[test]
    fn status_tone_provides_non_color_glyph_and_accessibility_label() {
        let mut it = item("Claude Sonnet 5");
        it.description = b"ChatGPT".to_vec();
        it.status = b"Ready \xc2\xb7 45%".to_vec();
        it.status_tone = PickerStatusTone::Ready;
        assert_eq!(status_tone_glyph(PickerStatusTone::Ready), "\u{25cf}");
        assert_eq!(status_tone_glyph(PickerStatusTone::Warn), "\u{25b2}");
        assert_eq!(status_tone_glyph(PickerStatusTone::Error), "⊗");
        assert_eq!(
            row_accessibility_label(&it),
            "Claude Sonnet 5, ready: Ready \u{b7} 45%, ChatGPT"
        );
    }

    #[test]
    fn query_key_routing_forwards_bound_keys_and_empty_backspace() {
        let keys = vec![
            PickerKey {
                codepoint: 13,
                modifiers: 0,
                preview: PickerKeyPreview::None,
            },
            PickerKey {
                codepoint: 9,
                modifiers: 0,
                preview: PickerKeyPreview::Completion,
            },
            PickerKey {
                codepoint: 27,
                modifiers: 0,
                preview: PickerKeyPreview::None,
            },
        ];
        assert_eq!(
            route_query_key(
                KeyRoute::Key {
                    codepoint: '\t',
                    modifiers: 0
                },
                false,
                &keys
            ),
            QueryKeyDecision::Forward {
                codepoint: '\t',
                modifiers: 0,
                completes_query: true,
            }
        );
        assert_eq!(
            route_query_key(
                KeyRoute::Key {
                    codepoint: '\u{7f}',
                    modifiers: 0
                },
                true,
                &keys
            ),
            QueryKeyDecision::Forward {
                codepoint: '\u{7f}',
                modifiers: 0,
                completes_query: false,
            }
        );
        assert_eq!(
            route_query_key(
                KeyRoute::Key {
                    codepoint: '\u{7f}',
                    modifiers: 0
                },
                false,
                &keys
            ),
            QueryKeyDecision::Native
        );
        assert_eq!(
            route_query_key(
                KeyRoute::Key {
                    codepoint: 'w',
                    modifiers: mods::CTRL
                },
                false,
                &keys
            ),
            QueryKeyDecision::DeleteWordBackward
        );
    }

    #[test]
    fn presentation_helpers_follow_declarative_metadata() {
        assert!(uses_monospaced_label(
            GuiPickerLabelStyle::Monospaced,
            false,
            false
        ));
        assert!(!uses_monospaced_label(
            GuiPickerLabelStyle::Monospaced,
            true,
            false
        ));
        assert!(!uses_monospaced_label(
            GuiPickerLabelStyle::Monospaced,
            false,
            true
        ));
        assert!(!uses_monospaced_label(
            GuiPickerLabelStyle::Proportional,
            false,
            false
        ));

        let mut sym = item("ƒ open_result");
        sym.description = b":109".to_vec();
        assert!(has_line_number_rail(&[sym]));

        let mut opt = item("tab_width");
        opt.description = b"2".to_vec();
        opt.status = b"modified".to_vec();
        opt.status_tone = PickerStatusTone::Warn;
        assert!(!has_line_number_rail(&[opt.clone()]));
        assert!(item_stacks_description(
            &opt,
            false,
            GuiPickerRowLayout::Inline
        ));
        assert!(!item_stacks_description(
            &opt,
            false,
            GuiPickerRowLayout::AlignedValueRail
        ));
        assert!(!item_stacks_description(
            &opt,
            false,
            GuiPickerRowLayout::AlignedRail
        ));
    }
}
