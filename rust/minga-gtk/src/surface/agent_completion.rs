//! The agent composer's `@` file mention and `/` slash command completion popup (`gui_agent_chat` section `0x07`; `docs/design/surfaces.md`, "Conversation and composer"; `docs/GUI_PROTOCOL.md`, `0x78` Completion; `AgentPromptCompletionPopup.swift`).
//!
//! Floats above the composer without shifting layout. Shows BEAM-ordered candidates with non-selectable group headings above each group (and above the first shown row), 24 px row pitch, a minimum 110 px name column with fuzzy match accent highlights, tail-truncated slash descriptions or middle-truncated file directories, right-aligned tags, and an optional footer note. Clicking a row emits `SemanticItemActivate` (`AgentPromptCompletionAccept`, generation 0, candidate `id`).

use std::cell::{Cell, RefCell};
use std::collections::HashSet;
use std::rc::Rc;

use gtk::pango;
use gtk::prelude::*;
use gtk4 as gtk;
use minga_model::design_tokens::ColorRole;
use minga_wire::hand::gui_agent_chat::{CompletionCandidate, CompletionList, CompletionTrigger};
use minga_wire::outbound::{GuiAction, SemanticActivation};
use unicode_segmentation::UnicodeSegmentation;

use super::{IntentSink, Presented};
use crate::editor::columns::checked_text;
use crate::style::{Rgb, bundled_themes, metrics};

/// Minimum width of the name column so descriptions align vertically (`AgentPromptCompletionPopup.swift:22`).
pub const NAME_COLUMN_WIDTH: i32 = 110;
/// Row height in the composer completion popup (`ConversationMetrics.completionRowHeight`).
pub const COMPLETION_ROW_HEIGHT: i32 = 28;

/// The heading drawn above candidate `index`, or `None` when the row shares its group with the previous candidate or has an empty group (`AgentPromptCompletionPopup.heading`).
pub fn heading_for_row(candidates: &[CompletionCandidate], index: usize) -> Option<String> {
    let candidate = candidates.get(index)?;
    let group = checked_text(&candidate.group);
    if group.is_empty() {
        return None;
    }
    if index > 0 {
        let prev = checked_text(&candidates[index - 1].group);
        if prev == group {
            return None;
        }
    }
    Some(group.into_owned())
}

/// Converts 0-based grapheme `match_positions` into merged UTF-8 byte ranges for Pango `AttrList`.
pub fn match_byte_ranges(label: &str, match_positions: &[u16]) -> Vec<(u32, u32)> {
    if match_positions.is_empty() || label.is_empty() {
        return Vec::new();
    }
    let positions: HashSet<usize> = match_positions.iter().map(|&p| usize::from(p)).collect();
    let mut ranges: Vec<(u32, u32)> = Vec::new();
    for (idx, (byte, grapheme)) in label.grapheme_indices(true).enumerate() {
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

/// Accessible label for a completion candidate row (`AgentPromptCompletionPopup.accessibilityLabel`).
pub fn row_accessible_label(name: &str, detail: &str, tag: &str) -> String {
    [name, detail, tag]
        .into_iter()
        .filter(|part| !part.is_empty())
        .collect::<Vec<_>>()
        .join(", ")
}

fn default_popup_colors() -> (Rgb, Rgb) {
    bundled_themes()
        .ok()
        .and_then(|t| t.into_iter().find(|t| t.id == "catppuccin_frappe"))
        .map(|t| {
            (
                t.roles.get(ColorRole::Focus),
                t.roles.get(ColorRole::TextMuted),
            )
        })
        .unwrap_or((Rgb(0x8C, 0xAA, 0xEE), Rgb(0x83, 0x8B, 0xA7)))
}

fn popup_colors_from_model(model: Presented<'_>) -> Option<(Rgb, Rgb)> {
    let theme = model.committed.theme();
    if theme.colors().is_empty() {
        return None;
    }
    let (fallback_focus, fallback_muted) = default_popup_colors();
    let focus = theme
        .color(ColorRole::Focus.slot())
        .map(crate::editor::theme::rgb24)
        .unwrap_or(fallback_focus);
    let muted = theme
        .color(ColorRole::TextMuted.slot())
        .map(crate::editor::theme::rgb24)
        .unwrap_or(fallback_muted);
    Some((focus, muted))
}

struct NameMeta {
    label: gtk::Label,
    ranges: Vec<(u32, u32)>,
}

struct RowMeta {
    button: gtk::Button,
    name: NameMeta,
}

/// The composer's floating completion popup.
pub struct CompletionPopup {
    root: gtk::Box,
    rows_box: gtk::Box,
    note_label: gtk::Label,
    sink: IntentSink,
    current_completion: RefCell<Option<CompletionList>>,
    current_colors: Rc<Cell<(Rgb, Rgb)>>,
    row_metas: Rc<RefCell<Vec<RowMeta>>>,
}

impl CompletionPopup {
    pub fn new(sink: IntentSink) -> CompletionPopup {
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .overflow(gtk::Overflow::Hidden)
            .visible(false)
            .can_target(false)
            .css_classes(["minga-completion-popup"])
            .build();
        root.update_property(&[gtk::accessible::Property::Label("Completion popup")]);

        let rows_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .build();

        let note_label = gtk::Label::builder()
            .xalign(0.0)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .visible(false)
            .css_classes(["minga-completion-note", "minga-text-body"])
            .build();

        root.append(&rows_box);
        root.append(&note_label);

        let current_colors = Rc::new(Cell::new(default_popup_colors()));
        let row_metas: Rc<RefCell<Vec<RowMeta>>> = Rc::new(RefCell::new(Vec::new()));

        {
            let metas = Rc::clone(&row_metas);
            let colors = Rc::clone(&current_colors);
            root.connect_state_flags_changed(move |widget, previous| {
                let was = previous.contains(gtk::StateFlags::BACKDROP);
                let now = widget.state_flags().contains(gtk::StateFlags::BACKDROP);
                if was != now {
                    sync_match_attrs(&metas.borrow(), now, colors.get());
                }
            });
        }

        CompletionPopup {
            root,
            rows_box,
            note_label,
            sink,
            current_completion: RefCell::new(None),
            current_colors,
            row_metas,
        }
    }

    /// Root widget to mount directly above the composer without shifting layout.
    pub fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    pub fn is_open(&self) -> bool {
        self.root.is_visible()
    }

    /// Updates `(focus, text_muted)` match accent colors for the current theme.
    pub fn set_colors(&self, colors: (Rgb, Rgb)) {
        if self.current_colors.get() == colors {
            return;
        }
        self.current_colors.set(colors);
        if self.is_open() {
            let is_backdrop = self.root.state_flags().contains(gtk::StateFlags::BACKDROP);
            sync_match_attrs(&self.row_metas.borrow(), is_backdrop, colors);
        }
    }

    /// Presents the completion state from the published model.
    pub fn present(&self, model: Presented<'_>) {
        let completion = model.committed.conversation().chat().completion.as_ref();
        let colors = popup_colors_from_model(model);
        self.present_completion(completion, colors);
    }

    /// Presents a decoded [`CompletionList`] with optional `(focus, text_muted)` accent colors.
    pub fn present_completion(
        &self,
        completion: Option<&CompletionList>,
        colors: Option<(Rgb, Rgb)>,
    ) {
        let colors_changed = if let Some(colors) = colors
            && colors != self.current_colors.get()
        {
            self.current_colors.set(colors);
            true
        } else {
            false
        };

        let previous = self.current_completion.borrow().clone();
        if previous.as_ref() == completion && !colors_changed {
            return;
        }
        *self.current_completion.borrow_mut() = completion.cloned();

        let Some(list) = completion else {
            clear_box(&self.rows_box);
            self.row_metas.borrow_mut().clear();
            self.note_label.set_label("");
            self.note_label.set_visible(false);
            self.root.set_visible(false);
            self.root.set_can_target(false);
            return;
        };

        let is_slash = list.kind == CompletionTrigger::Slash;
        self.root
            .update_property(&[gtk::accessible::Property::Label(if is_slash {
                "Slash command completion"
            } else {
                "File mention completion"
            })]);

        let only_selection_changed = !colors_changed
            && previous.as_ref().is_some_and(|prev| {
                prev.kind == list.kind
                    && prev.candidates == list.candidates
                    && prev.note == list.note
            });

        if only_selection_changed {
            self.update_selection(usize::from(list.selected));
        } else {
            self.rebuild_rows(list);
        }

        let note = checked_text(&list.note);
        if note.is_empty() {
            self.note_label.set_label("");
            self.note_label.set_visible(false);
        } else {
            self.note_label.set_label(note.as_ref());
            self.note_label
                .update_property(&[gtk::accessible::Property::Label(note.as_ref())]);
            self.note_label.set_visible(true);
        }

        self.root.set_visible(true);
        self.root.set_can_target(true);
    }

    fn rebuild_rows(&self, list: &CompletionList) {
        clear_box(&self.rows_box);
        let mut metas = Vec::with_capacity(list.candidates.len());
        let is_slash = list.kind == CompletionTrigger::Slash;
        let selected_idx = usize::from(list.selected);
        let is_backdrop = self.root.state_flags().contains(gtk::StateFlags::BACKDROP);
        let colors = self.current_colors.get();

        for (index, candidate) in list.candidates.iter().enumerate() {
            if let Some(heading) = heading_for_row(&list.candidates, index) {
                let heading_label = gtk::Label::builder()
                    .label(&heading)
                    .xalign(0.0)
                    .single_line_mode(true)
                    .ellipsize(pango::EllipsizeMode::End)
                    .accessible_role(gtk::AccessibleRole::Heading)
                    .css_classes(if index == 0 {
                        vec![
                            "minga-completion-group",
                            "minga-completion-group-first",
                            "minga-text-small",
                            "minga-semibold",
                        ]
                    } else {
                        vec![
                            "minga-completion-group",
                            "minga-text-small",
                            "minga-semibold",
                        ]
                    })
                    .build();
                self.rows_box.append(&heading_label);
            }

            let meta = self.build_row(
                candidate,
                is_slash,
                index == selected_idx,
                is_backdrop,
                colors,
            );
            self.rows_box.append(&meta.button);
            metas.push(meta);
        }
        *self.row_metas.borrow_mut() = metas;
    }

    fn build_row(
        &self,
        candidate: &CompletionCandidate,
        is_slash: bool,
        selected: bool,
        is_backdrop: bool,
        colors: (Rgb, Rgb),
    ) -> RowMeta {
        let name = checked_text(&candidate.name);
        let detail = checked_text(&candidate.detail);
        let tag = checked_text(&candidate.tag);

        let content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing((metrics::spacing::MD + metrics::spacing::HAIRLINE) as i32)
            .hexpand(true)
            .build();

        let ranges = match_byte_ranges(name.as_ref(), &candidate.matches);
        let name_label = gtk::Label::builder()
            .label(name.as_ref())
            .xalign(0.0)
            .single_line_mode(true)
            .width_request(NAME_COLUMN_WIDTH)
            .css_classes(["minga-completion-name", "minga-text-emphasis"])
            .build();
        if let Some(attrs) = match_attrs(&ranges, is_backdrop, colors) {
            name_label.set_attributes(Some(&attrs));
        }
        content.append(&name_label);

        if !detail.is_empty() {
            let detail_label = gtk::Label::builder()
                .label(detail.as_ref())
                .xalign(0.0)
                .hexpand(true)
                .single_line_mode(true)
                .ellipsize(if is_slash {
                    pango::EllipsizeMode::End
                } else {
                    pango::EllipsizeMode::Middle
                })
                .css_classes(["minga-completion-detail", "minga-text-body"])
                .build();
            content.append(&detail_label);
        } else if !tag.is_empty() {
            let spacer = gtk::Box::builder().hexpand(true).build();
            content.append(&spacer);
        }

        if !tag.is_empty() {
            let tag_label = gtk::Label::builder()
                .label(tag.as_ref())
                .xalign(1.0)
                .single_line_mode(true)
                .css_classes(["minga-completion-tag", "minga-text-body"])
                .build();
            content.append(&tag_label);
        }

        let button = gtk::Button::builder()
            .child(&content)
            .can_focus(false)
            .focus_on_click(false)
            .hexpand(true)
            .css_classes(if selected {
                vec!["flat", "minga-completion-row", "minga-completion-selected"]
            } else {
                vec!["flat", "minga-completion-row"]
            })
            .build();
        button.set_cursor_from_name(Some("pointer"));
        let a11y_label = row_accessible_label(name.as_ref(), detail.as_ref(), tag.as_ref());
        button.update_property(&[gtk::accessible::Property::Label(&a11y_label)]);
        button.update_state(&[gtk::accessible::State::Selected(Some(selected))]);

        let sink = self.sink.clone();
        let item_id = candidate.id.clone();
        button.connect_clicked(move |_| {
            sink.action(GuiAction::SemanticItemActivate {
                activation: SemanticActivation::AgentPromptCompletionAccept,
                generation: 0,
                item_id: item_id.clone(),
            });
        });

        RowMeta {
            button,
            name: NameMeta {
                label: name_label,
                ranges,
            },
        }
    }

    fn update_selection(&self, selected_idx: usize) {
        let metas = self.row_metas.borrow();
        for (idx, meta) in metas.iter().enumerate() {
            let selected = idx == selected_idx;
            if selected {
                meta.button.add_css_class("minga-completion-selected");
            } else {
                meta.button.remove_css_class("minga-completion-selected");
            }
            meta.button
                .update_state(&[gtk::accessible::State::Selected(Some(selected))]);
        }
    }
}

fn match_attrs(
    ranges: &[(u32, u32)],
    is_backdrop: bool,
    (focus_rgb, muted_rgb): (Rgb, Rgb),
) -> Option<pango::AttrList> {
    if ranges.is_empty() {
        return None;
    }
    let attrs = pango::AttrList::new();
    let rgb = if is_backdrop { muted_rgb } else { focus_rgb };
    let (r, g, b) = (
        u16::from(rgb.0) * 257,
        u16::from(rgb.1) * 257,
        u16::from(rgb.2) * 257,
    );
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

fn sync_match_attrs(metas: &[RowMeta], is_backdrop: bool, colors: (Rgb, Rgb)) {
    for meta in metas {
        meta.name
            .label
            .set_attributes(match_attrs(&meta.name.ranges, is_backdrop, colors).as_ref());
    }
}

fn clear_box(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn candidate(name: &str, group: &str, matches: &[u16]) -> CompletionCandidate {
        CompletionCandidate {
            name: name.as_bytes().to_vec(),
            detail: Vec::new(),
            id: name.as_bytes().to_vec(),
            tag: Vec::new(),
            group: group.as_bytes().to_vec(),
            matches: matches.to_vec(),
        }
    }

    #[test]
    fn group_heading_appears_at_first_row_and_on_group_transitions() {
        let candidates = vec![
            candidate("clear", "Conversation", &[]),
            candidate("compact", "Conversation", &[]),
            candidate("model", "Agent", &[]),
            candidate("thinking", "Agent", &[]),
            candidate("custom", "", &[]),
            candidate("skills", "Project", &[]),
        ];

        assert_eq!(
            heading_for_row(&candidates, 0).as_deref(),
            Some("Conversation")
        );
        assert_eq!(heading_for_row(&candidates, 1), None);
        assert_eq!(heading_for_row(&candidates, 2).as_deref(), Some("Agent"));
        assert_eq!(heading_for_row(&candidates, 3), None);
        assert_eq!(heading_for_row(&candidates, 4), None);
        assert_eq!(heading_for_row(&candidates, 5).as_deref(), Some("Project"));
        assert_eq!(heading_for_row(&candidates, 6), None);
    }

    #[test]
    fn group_heading_shows_above_first_row_even_when_scrolled_mid_group() {
        let candidates = vec![
            candidate("compact", "Conversation", &[]),
            candidate("resume", "Conversation", &[]),
        ];
        assert_eq!(
            heading_for_row(&candidates, 0).as_deref(),
            Some("Conversation")
        );
        assert_eq!(heading_for_row(&candidates, 1), None);
    }

    #[test]
    fn match_byte_ranges_merges_adjacent_graphemes_and_handles_utf8() {
        assert_eq!(match_byte_ranges("model", &[0, 1]), vec![(0, 2)]);
        assert_eq!(
            match_byte_ranges("secret_store.ex", &[3, 4, 5]),
            vec![(3, 6)]
        );
        // Combining/multi-byte grapheme: "c" (0..1), "a\u{0301}" (1..4), "f" (4..5), "é" (5..7)
        let label = "ca\u{0301}fé";
        assert_eq!(match_byte_ranges(label, &[1, 3]), vec![(1, 4), (5, 7)]);
        assert_eq!(match_byte_ranges("retry.ex", &[]), Vec::new());
    }

    #[test]
    fn accessible_label_joins_non_empty_parts() {
        assert_eq!(
            row_accessible_label("retry.ex", "lib/minga_agent", "open"),
            "retry.ex, lib/minga_agent, open"
        );
        assert_eq!(
            row_accessible_label("model", "Change model and provider", ""),
            "model, Change model and provider"
        );
        assert_eq!(row_accessible_label("low", "", "current"), "low, current");
    }
}
