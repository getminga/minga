//! Markdown block and styled-run rendering (`AgentStyledLine.swift`, `AgentChatView.assistantMarkdownBlock`).

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::rc::Rc;

use gtk::prelude::*;
use gtk::{gdk, gio, glib};
use gtk4 as gtk;
use minga_wire::hand::agent_conversation::{
    MarkdownBlock, MarkdownContent, RUN_FLAG_LINK, StyledLine, StyledRun, TableAlignment,
};
use minga_wire::outbound::GuiAction;

use crate::editor::columns::checked_text;
use crate::shell::intents::IntentSink;
use crate::style::Rgb;
use crate::style::metrics::{self, TypeStep};

/// Optional weak reference to the code-card Copy button waiting for `Effect::Clipboard` confirmation.
pub type PendingCopyButton = Rc<RefCell<Option<glib::object::WeakRef<gtk::Button>>>>;

/// Context required to wire clickable Copy and Apply buttons on rendered code cards.
#[derive(Clone)]
pub struct CodeBlockContext {
    pub epoch: u32,
    pub entry_id: u32,
    pub actions_enabled: bool,
    pub apply_enabled: bool,
    pub sink: IntentSink,
    pub pending_copy_btn: Option<PendingCopyButton>,
}

/// Shows `"Copied"` confirmation on the pending code-card Copy button after the frontend actually writes the clipboard.
pub fn confirm_pending_copy(pending: &PendingCopyButton) -> bool {
    let Some(weak) = pending.borrow_mut().take() else {
        return false;
    };
    let Some(btn) = weak.upgrade() else {
        return false;
    };
    trigger_button_confirmation(
        &btn,
        "Copy",
        "Copy code block",
        "Copied",
        "Copied code block",
    );
    true
}

/// One clickable action inside a keyboard-focused transcript metadata strip.
pub struct FocusMetaAction {
    pub label: &'static str,
    pub accessible_name: &'static str,
    pub command: String,
    pub enabled: bool,
}

/// Optional callback overriding default `GuiAction::ExecuteCommand` emission for focus-strip buttons.
pub type FocusMetaActionCallback = Rc<dyn Fn(&str)>;

/// Duration for local confirmation feedback on code-block Copy / Apply buttons.
const CODE_ACTION_CONFIRM_MS: u64 = 1500;

thread_local! {
    static BUTTON_CONFIRM_TIMERS: RefCell<HashMap<usize, glib::SourceId>> =
        RefCell::new(HashMap::new());
}

fn trigger_button_confirmation(
    btn: &gtk::Button,
    default_label: &'static str,
    default_a11y: &'static str,
    confirmed_label: &'static str,
    confirmed_a11y: &'static str,
) {
    let key = btn.as_ptr() as usize;
    BUTTON_CONFIRM_TIMERS.with(|timers| {
        if let Some(old) = timers.borrow_mut().remove(&key) {
            old.remove();
        }
    });
    btn.set_label(confirmed_label);
    btn.add_css_class("minga-agent-code-action-confirmed");
    btn.update_property(&[gtk::accessible::Property::Label(confirmed_a11y)]);
    let btn_weak = btn.downgrade();
    let tid = glib::timeout_add_local_once(
        std::time::Duration::from_millis(CODE_ACTION_CONFIRM_MS),
        move || {
            BUTTON_CONFIRM_TIMERS.with(|timers| {
                timers.borrow_mut().remove(&key);
            });
            if let Some(button) = btn_weak.upgrade() {
                button.set_label(default_label);
                button.remove_css_class("minga-agent-code-action-confirmed");
                button.update_property(&[gtk::accessible::Property::Label(default_a11y)]);
            }
        },
    );
    BUTTON_CONFIRM_TIMERS.with(|timers| {
        timers.borrow_mut().insert(key, tid);
    });
}

fn clear_button_confirm_timer(btn: &gtk::Button) {
    let key = btn.as_ptr() as usize;
    BUTTON_CONFIRM_TIMERS.with(|timers| {
        if let Some(old) = timers.borrow_mut().remove(&key) {
            old.remove();
        }
    });
}

/// Builds a focused metadata strip holding wrapping clickable action buttons and trailing metadata text.
pub fn build_focus_meta_strip() -> gtk::Box {
    let strip = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::HAIRLINE as i32)
        .hexpand(true)
        .visible(false)
        .css_classes(["minga-agent-focus-meta"])
        .build();
    strip.set_accessible_role(gtk::AccessibleRole::Group);

    let actions_flow = gtk::FlowBox::builder()
        .orientation(gtk::Orientation::Horizontal)
        .selection_mode(gtk::SelectionMode::None)
        .activate_on_single_click(false)
        .homogeneous(false)
        .min_children_per_line(1)
        .max_children_per_line(16)
        .row_spacing(metrics::spacing::HAIRLINE)
        .column_spacing(metrics::spacing::XS)
        .hexpand(true)
        .css_classes(["minga-agent-focus-meta-actions"])
        .build();
    actions_flow.set_can_focus(false);
    strip.append(&actions_flow);

    let meta_lbl = gtk::Label::builder()
        .label("")
        .xalign(0.0)
        .wrap(true)
        .wrap_mode(gtk::pango::WrapMode::WordChar)
        .visible(false)
        .css_classes(["minga-agent-focus-meta-text"])
        .build();
    strip.append(&meta_lbl);

    strip
}

/// Populates a focused metadata strip with clickable action buttons and trailing timestamp/usage text.
pub fn set_focus_meta_strip(
    strip: &gtk::Box,
    meta_text: &str,
    actions: &[FocusMetaAction],
    sink: &IntentSink,
    on_action: Option<&FocusMetaActionCallback>,
) {
    let Some(actions_flow) = strip
        .first_child()
        .and_then(|w| w.downcast::<gtk::FlowBox>().ok())
    else {
        return;
    };
    actions_flow.remove_all();

    let count = actions.len();
    for (idx, item) in actions.iter().enumerate() {
        let cell = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .build();
        let btn = gtk::Button::builder()
            .label(item.label)
            .focus_on_click(false)
            .sensitive(item.enabled)
            .css_classes(["minga-agent-focus-meta-btn"])
            .build();
        btn.update_property(&[gtk::accessible::Property::Label(item.accessible_name)]);
        let sink_click = sink.clone();
        let command = item.command.clone();
        let hook = on_action.cloned();
        btn.connect_clicked(move |_| {
            if let Some(cb) = hook.as_ref() {
                cb(&command);
            } else {
                sink_click.action(GuiAction::ExecuteCommand {
                    name: command.as_bytes().to_vec(),
                });
            }
        });
        cell.append(&btn);
        if idx + 1 < count {
            let sep = gtk::Label::builder()
                .label("\u{00b7}")
                .accessible_role(gtk::AccessibleRole::Presentation)
                .css_classes(["minga-agent-focus-meta-sep"])
                .build();
            cell.append(&sep);
        }
        actions_flow.insert(&cell, -1);
        if let Some(fb_child) = actions_flow.child_at_index(idx as i32) {
            fb_child.set_can_focus(false);
            fb_child.set_focusable(false);
        }
    }
    actions_flow.set_visible(!actions.is_empty());

    if let Some(meta_lbl) = strip
        .last_child()
        .and_then(|w| w.downcast::<gtk::Label>().ok())
    {
        meta_lbl.set_label(meta_text);
        meta_lbl.set_visible(!meta_text.is_empty());
    }

    strip.set_visible(!meta_text.is_empty() || !actions.is_empty());
}

const RUN_FLAG_BOLD: u8 = 0x01;
const RUN_FLAG_ITALIC: u8 = 0x02;
const RUN_FLAG_UNDERLINE: u8 = 0x04;
const RUN_FLAG_CODE: u8 = 0x10;
const BLOCK_FLAG_COMPLETE: u8 = 0x01;

/// Validates whether a styled-run link URL is an external web/mailto URL safe to open.
/// Local URLs (`file://`, relative paths, bare filenames) are intentionally non-actionable
/// in Markdown prose (`docs/design/surfaces.md`, `AgentStyledLine.swift:83-95`).
pub fn safe_link_url(raw: &str) -> Option<&str> {
    let trimmed = raw.trim();
    let (scheme, rest) = trimmed.split_once(':')?;
    if scheme.eq_ignore_ascii_case("http") || scheme.eq_ignore_ascii_case("https") {
        let after_slashes = rest.strip_prefix("//")?;
        let authority = after_slashes.split(['/', '?', '#']).next()?;
        let host = authority.rsplit('@').next().unwrap_or(authority);
        if host.is_empty() {
            return None;
        }
        Some(trimmed)
    } else if scheme.eq_ignore_ascii_case("mailto") {
        if rest.is_empty() {
            return None;
        }
        Some(trimmed)
    } else {
        None
    }
}

/// Builds Pango markup for one `StyledLine`.
pub fn styled_line_markup(runs: &[StyledRun], monospaced: bool) -> (String, bool) {
    styled_line_markup_with_softening(runs, monospaced, false, None)
}

/// Builds Pango markup for one `StyledLine`, optionally softening regular prose runs to `conversation::PROSE_OPACITY`
/// so bold spans, headings, links, and inline code remain at 100% brightness, and applying `code_bg`
/// to inline code runs whose wire background is `0`.
pub fn styled_line_markup_with_softening(
    runs: &[StyledRun],
    monospaced: bool,
    soften_prose: bool,
    code_bg: Option<Rgb>,
) -> (String, bool) {
    let mut markup = String::new();
    let mut has_links = false;
    for run in runs {
        let text = checked_text(&run.text);
        if text.is_empty() {
            continue;
        }
        let escaped_text = glib::markup_escape_text(text.as_ref());
        let is_bold = run.flags & RUN_FLAG_BOLD != 0;
        let is_italic = run.flags & RUN_FLAG_ITALIC != 0;
        let is_underline = run.flags & RUN_FLAG_UNDERLINE != 0;
        let is_code = monospaced || (run.flags & RUN_FLAG_CODE != 0);

        let link = if run.flags & RUN_FLAG_LINK != 0 {
            run.url
                .as_deref()
                .and_then(|bytes| std::str::from_utf8(bytes).ok())
                .and_then(safe_link_url)
        } else {
            None
        };

        let should_soften = soften_prose && !monospaced && !is_bold && !is_code && link.is_none();

        let mut span = String::from("<span");
        if run.fg != 0 {
            let r = (run.fg >> 16) & 0xFF;
            let g = (run.fg >> 8) & 0xFF;
            let b = run.fg & 0xFF;
            span.push_str(&format!(" foreground=\"#{r:02x}{g:02x}{b:02x}\""));
        }
        if should_soften {
            let alpha_pct = (metrics::conversation::PROSE_OPACITY * 100.0).round() as u32;
            span.push_str(&format!(" fgalpha=\"{alpha_pct}%\""));
        }
        if run.bg != 0 {
            let r = (run.bg >> 16) & 0xFF;
            let g = (run.bg >> 8) & 0xFF;
            let b = run.bg & 0xFF;
            span.push_str(&format!(" background=\"#{r:02x}{g:02x}{b:02x}\""));
        } else if is_code
            && !monospaced
            && let Some(bg) = code_bg
        {
            span.push_str(&format!(" background=\"{}\"", bg.to_hex()));
        }
        if is_bold {
            span.push_str(" weight=\"bold\"");
        }
        if is_italic {
            span.push_str(" style=\"italic\"");
        }
        if is_underline {
            span.push_str(" underline=\"single\"");
        }
        if is_code {
            span.push_str(" font_family=\"monospace\"");
        }
        span.push('>');
        span.push_str(&escaped_text);
        span.push_str("</span>");

        if let Some(url) = link {
            has_links = true;
            let escaped_url = glib::markup_escape_text(url);
            markup.push_str(&format!("<a href=\"{escaped_url}\">{span}</a>"));
        } else {
            markup.push_str(&span);
        }
    }
    (markup, has_links)
}

fn should_scroll_horizontally(runs: &[StyledRun]) -> bool {
    let mut any_non_empty = false;
    for run in runs {
        if !run.text.is_empty() {
            any_non_empty = true;
            if run.flags & RUN_FLAG_CODE == 0 {
                return false;
            }
        }
    }
    any_non_empty
}

/// Renders one `StyledLine` into a GTK widget (`AgentStyledLine`).
pub fn render_styled_line(
    line: &StyledLine,
    step: TypeStep,
    monospaced: bool,
    allow_horizontal_scroll: bool,
) -> gtk::Widget {
    build_single_block_label(
        std::slice::from_ref(line),
        step,
        monospaced,
        allow_horizontal_scroll,
        false,
        None,
    )
}

struct SelectionRestoreGuard {
    generation: u64,
    pc: gdk::Clipboard,
    handler_id: Option<glib::SignalHandlerId>,
    timer_id: Option<glib::SourceId>,
}

thread_local! {
    static NEXT_SELECTION_GUARD_GEN: Cell<u64> = const { Cell::new(0) };
    static SELECTION_GUARDS: RefCell<HashMap<usize, SelectionRestoreGuard>> =
        RefCell::new(HashMap::new());
}

fn cancel_selection_guard(label_key: usize) {
    let existing = SELECTION_GUARDS.with(|guards| guards.borrow_mut().remove(&label_key));
    if let Some(mut guard) = existing {
        if let Some(id) = guard.handler_id.take() {
            guard.pc.disconnect(id);
        }
        if let Some(tid) = guard.timer_id.take() {
            tid.remove();
        }
    }
}

fn is_selection_guard_active(label_key: usize, expected_gen: u64) -> bool {
    SELECTION_GUARDS.with(|guards| {
        guards
            .borrow()
            .get(&label_key)
            .is_some_and(|guard| guard.generation == expected_gen)
    })
}

/// Translates a character selection when leading whole lines are removed from a rolling tail preview.
///
/// Returns `None` when any part of the selected text scrolled off or when `new_text` does not begin with a line-aligned suffix of `old_text`.
pub fn translate_selection_after_line_trim(
    old_text: &str,
    new_text: &str,
    start: i32,
    end: i32,
) -> Option<(i32, i32)> {
    let (lo, hi, reversed) = if start <= end {
        (start, end, false)
    } else {
        (end, start, true)
    };
    if lo == hi {
        return None;
    }

    let mut dropped_bytes = 0usize;
    let mut dropped_chars = 0i32;
    let mut matched = false;
    if new_text.starts_with(old_text) {
        matched = true;
    } else {
        for line in old_text.split_inclusive('\n') {
            dropped_bytes += line.len();
            dropped_chars = dropped_chars
                .saturating_add(i32::try_from(line.chars().count()).unwrap_or(i32::MAX));
            let suffix = &old_text[dropped_bytes..];
            if !suffix.is_empty() && new_text.starts_with(suffix) {
                matched = true;
                break;
            }
        }
    }

    if !matched || lo < dropped_chars {
        return None;
    }

    let new_len = i32::try_from(new_text.chars().count()).unwrap_or(i32::MAX);
    let new_lo = (lo - dropped_chars).clamp(0, new_len);
    let new_hi = (hi - dropped_chars).clamp(0, new_len);
    if new_lo == new_hi {
        return None;
    }
    if reversed {
        Some((new_hi, new_lo))
    } else {
        Some((new_lo, new_hi))
    }
}

/// Updates a `gtk::Label`'s text or markup while preserving any active text selection within the updated character bounds.
///
/// On X11, GTK4's `gtk_label_set_text_internal` releases `PRIMARY` before we can call `select_region`, and the resulting asynchronous `SelectionClear` event arrives on a later main-loop iteration and clears the re-applied selection. When `lbl` held an active selection, we also restore it once if that stale `SelectionClear` clears `PRIMARY` immediately afterward.
pub fn update_label_preserving_selection(lbl: &gtk::Label, update: impl FnOnce(&gtk::Label)) {
    update_label_preserving_selection_with(lbl, update, |_old_text, new_text, start, end| {
        let len = i32::try_from(new_text.chars().count()).unwrap_or(i32::MAX);
        let new_start = start.clamp(0, len);
        let new_end = end.clamp(0, len);
        (new_start != new_end).then_some((new_start, new_end))
    });
}

/// Updates a `gtk::Label` and remaps its active character selection using `remap(old_text, new_text, start, end)`.
///
/// Returning `None` from `remap` clears the selection instead of keeping stale offsets pointing at different text.
pub fn update_label_preserving_selection_with(
    lbl: &gtk::Label,
    update: impl FnOnce(&gtk::Label),
    remap: impl FnOnce(&str, &str, i32, i32) -> Option<(i32, i32)>,
) {
    let label_key = lbl.as_ptr() as usize;
    cancel_selection_guard(label_key);

    let sel = lbl.selection_bounds();
    let old_text = sel.map(|_| lbl.text());
    update(lbl);
    if let (Some((start, end)), Some(old_text)) = (sel, old_text) {
        let new_text = lbl.text();
        if let Some((new_start, new_end)) = remap(old_text.as_str(), new_text.as_str(), start, end)
            && new_start != new_end
        {
            lbl.select_region(new_start, new_end);

            // Guard against the asynchronous X11 `SelectionClear` emitted by `update(lbl)`'s internal `select_region(0, 0)` arriving on the next event-loop turn.
            let pc = lbl.primary_clipboard();
            let lbl_w = lbl.downgrade();
            let seen_clear = Rc::new(Cell::new(false));
            let guard_gen = NEXT_SELECTION_GUARD_GEN.with(|cell| {
                let next = cell.get().wrapping_add(1);
                cell.set(next);
                next
            });

            let sig = pc.connect_changed(move |c| {
                if !is_selection_guard_active(label_key, guard_gen) {
                    return;
                }
                let Some(label) = lbl_w.upgrade() else {
                    cancel_selection_guard(label_key);
                    return;
                };
                if c.is_local() && c.content().is_some() {
                    if seen_clear.get() {
                        // A different widget in the app took selection after our restore; stop watching.
                        cancel_selection_guard(label_key);
                    }
                    return;
                }
                if !c.is_local() && c.content().is_none() && label.selection_bounds().is_none() {
                    seen_clear.set(true);
                    let lbl_idle = label.downgrade();
                    glib::idle_add_local_once(move || {
                        if !is_selection_guard_active(label_key, guard_gen) {
                            return;
                        }
                        if let Some(l) = lbl_idle.upgrade()
                            && l.selection_bounds().is_none()
                        {
                            let cur_len =
                                i32::try_from(l.text().chars().count()).unwrap_or(i32::MAX);
                            let s = new_start.clamp(0, cur_len);
                            let e = new_end.clamp(0, cur_len);
                            if s != e {
                                l.select_region(s, e);
                            }
                        }
                    });
                }
            });

            let tid =
                glib::timeout_add_local_once(std::time::Duration::from_millis(100), move || {
                    if is_selection_guard_active(label_key, guard_gen) {
                        cancel_selection_guard(label_key);
                    }
                });

            SELECTION_GUARDS.with(|guards| {
                guards.borrow_mut().insert(
                    label_key,
                    SelectionRestoreGuard {
                        generation: guard_gen,
                        pc,
                        handler_id: Some(sig),
                        timer_id: Some(tid),
                    },
                );
            });
        }
    }
}

fn collect_box_children(vbox: &gtk::Box) -> Vec<gtk::Widget> {
    let mut children = Vec::new();
    let mut cur = vbox.first_child();
    while let Some(child) = cur {
        cur = child.next_sibling();
        children.push(child);
    }
    children
}

/// Builds combined Pango markup for a contiguous multi-line block joined by newlines.
pub fn styled_lines_markup_with_softening(
    lines: &[StyledLine],
    monospaced: bool,
    soften_prose: bool,
    code_bg: Option<Rgb>,
) -> (String, bool) {
    let mut markup = String::new();
    let mut has_links = false;
    for (idx, line) in lines.iter().enumerate() {
        if idx > 0 {
            markup.push('\n');
        }
        let (line_markup, line_has_links) =
            styled_line_markup_with_softening(&line.runs, monospaced, soften_prose, code_bg);
        has_links |= line_has_links;
        markup.push_str(&line_markup);
    }
    (markup, has_links)
}

fn build_single_block_label(
    lines: &[StyledLine],
    step: TypeStep,
    monospaced: bool,
    allow_horizontal_scroll: bool,
    soften_prose: bool,
    code_bg: Option<Rgb>,
) -> gtk::Widget {
    let step_class = format!("minga-text-{}", step.name());
    let all_empty = lines
        .iter()
        .all(|l| l.runs.is_empty() || l.runs.iter().all(|r| r.text.is_empty()));
    if all_empty {
        let mut classes = vec![step_class.as_str()];
        if monospaced {
            classes.push("monospace");
            classes.push("minga-agent-code-body");
        } else if step == TypeStep::Title {
            classes.push("minga-agent-prose-line");
        }
        let filler = if lines.len() <= 1 {
            " ".to_string()
        } else {
            "\n".repeat(lines.len() - 1)
        };
        return gtk::Label::builder()
            .label(&filler)
            .xalign(0.0)
            .css_classes(classes)
            .build()
            .upcast();
    }

    let hscroll =
        lines.len() == 1 && allow_horizontal_scroll && should_scroll_horizontally(&lines[0].runs);
    let (markup, has_links) =
        styled_lines_markup_with_softening(lines, monospaced, soften_prose, code_bg);
    let mut classes = vec![step_class.as_str()];
    if monospaced {
        classes.push("monospace");
        classes.push("minga-agent-code-body");
    } else if step == TypeStep::Title {
        classes.push("minga-agent-prose-line");
    }

    let wrap = !hscroll && !monospaced;
    let label = gtk::Label::builder()
        .xalign(0.0)
        .selectable(true)
        .wrap(wrap)
        .wrap_mode(gtk::pango::WrapMode::WordChar)
        .css_classes(classes)
        .build();
    label.set_markup(&markup);

    if has_links {
        label.connect_activate_link(|lbl, uri| {
            if let Some(safe) = safe_link_url(uri) {
                let window = lbl.root().and_then(|r| r.downcast::<gtk::Window>().ok());
                gtk::UriLauncher::new(safe).launch(
                    window.as_ref(),
                    None::<&gio::Cancellable>,
                    |_| {},
                );
            }
            glib::Propagation::Stop
        });
    }

    if hscroll {
        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Automatic)
            .vscrollbar_policy(gtk::PolicyType::Never)
            .propagate_natural_height(true)
            .child(&label)
            .build();
        scroller.upcast()
    } else {
        label.upcast()
    }
}

/// Reconciles a `gtk::Box` holding a contiguous single-label `StyledLine` block in place while preserving active text selection across streaming appends.
#[allow(clippy::too_many_arguments)]
pub fn reconcile_styled_lines_box(
    vbox: &gtk::Box,
    old_lines: &[StyledLine],
    new_lines: &[StyledLine],
    step: TypeStep,
    monospaced: bool,
    allow_horizontal_scroll: bool,
    soften_prose: bool,
    code_bg: Option<Rgb>,
) {
    if new_lines.is_empty() {
        while let Some(child) = vbox.first_child() {
            vbox.remove(&child);
        }
        return;
    }

    let old_hscroll = old_lines.len() == 1
        && allow_horizontal_scroll
        && should_scroll_horizontally(&old_lines[0].runs);
    let new_hscroll = new_lines.len() == 1
        && allow_horizontal_scroll
        && should_scroll_horizontally(&new_lines[0].runs);
    let old_empty = old_lines.is_empty()
        || old_lines
            .iter()
            .all(|l| l.runs.is_empty() || l.runs.iter().all(|r| r.text.is_empty()));
    let new_empty = new_lines
        .iter()
        .all(|l| l.runs.is_empty() || l.runs.iter().all(|r| r.text.is_empty()));

    let children = collect_box_children(vbox);
    if children.len() == 1 && !old_empty && !new_empty && old_hscroll == new_hscroll {
        let (_, old_has_links) =
            styled_lines_markup_with_softening(old_lines, monospaced, soften_prose, code_bg);
        let (new_markup, new_has_links) =
            styled_lines_markup_with_softening(new_lines, monospaced, soften_prose, code_bg);
        if !old_has_links && !new_has_links {
            let label = if new_hscroll {
                children[0]
                    .downcast_ref::<gtk::ScrolledWindow>()
                    .and_then(|s| s.child())
                    .and_then(|c| c.downcast::<gtk::Label>().ok())
            } else {
                children[0].clone().downcast::<gtk::Label>().ok()
            };
            if let Some(lbl) = label {
                update_label_preserving_selection(&lbl, |l| l.set_markup(&new_markup));
                return;
            }
        }
    }

    for child in children {
        vbox.remove(&child);
    }
    vbox.append(&build_single_block_label(
        new_lines,
        step,
        monospaced,
        allow_horizontal_scroll,
        soften_prose,
        code_bg,
    ));
}

/// Renders a vertical stack of `StyledLine`s (`AgentChatView.markdownLines`).
pub fn render_styled_lines(
    lines: &[StyledLine],
    step: TypeStep,
    monospaced: bool,
    allow_horizontal_scroll: bool,
) -> gtk::Box {
    render_styled_lines_with_softening(
        lines,
        step,
        monospaced,
        allow_horizontal_scroll,
        false,
        None,
    )
}

/// Renders a contiguous block of `StyledLine`s inside one selectable multi-line label so drag-selection spans continuously across all lines.
pub fn render_styled_lines_with_softening(
    lines: &[StyledLine],
    step: TypeStep,
    monospaced: bool,
    allow_horizontal_scroll: bool,
    soften_prose: bool,
    code_bg: Option<Rgb>,
) -> gtk::Box {
    let vbox = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(0)
        .hexpand(true)
        .build();
    if !lines.is_empty() {
        vbox.append(&build_single_block_label(
            lines,
            step,
            monospaced,
            allow_horizontal_scroll,
            soften_prose,
            code_bg,
        ));
    }
    vbox
}

/// Strips leading indentation spaces and list marker prefix emitted by `markdown_highlight.ex`.
pub fn extract_list_marker(line: &StyledLine, fallback: &str) -> (String, StyledLine) {
    let Some(first) = line.runs.first() else {
        return (fallback.to_string(), line.clone());
    };
    let text = checked_text(&first.text);
    let trimmed = text.trim_start_matches(' ');
    let (marker, rest) = if let Some(after) = trimmed.strip_prefix("\u{2022} ") {
        ("\u{2022}".to_string(), after)
    } else if let Some(after) = trimmed.strip_prefix("- ") {
        ("\u{2022}".to_string(), after)
    } else if let Some(after) = trimmed.strip_prefix("* ") {
        ("\u{2022}".to_string(), after)
    } else if let Some((digits, after)) = trimmed.split_once(". ")
        && !digits.is_empty()
        && digits.bytes().all(|b| b.is_ascii_digit())
    {
        (format!("{digits}."), after)
    } else {
        return (fallback.to_string(), line.clone());
    };

    let mut runs = line.runs.clone();
    if rest.is_empty() {
        runs.remove(0);
    } else {
        runs[0].text = rest.as_bytes().to_vec();
    }
    (marker, StyledLine { runs })
}

fn extract_list_item_parts(
    ordered: bool,
    ordinal: u32,
    lines: &[StyledLine],
) -> (String, Vec<StyledLine>) {
    let fallback = if ordered {
        format!("{ordinal}.")
    } else {
        "\u{2022}".to_string()
    };
    if let Some(first) = lines.first() {
        let (m, stripped) = extract_list_marker(first, &fallback);
        let mut rest = Vec::with_capacity(lines.len());
        rest.push(stripped);
        rest.extend(lines.iter().skip(1).cloned());
        (m, rest)
    } else {
        (fallback, Vec::new())
    }
}

/// Returns the vertical gap in pixels placed above `current` after `previous` (ignoring single-line spacers).
pub fn markdown_block_top_spacing(
    previous: Option<&MarkdownContent>,
    current: &MarkdownContent,
) -> i32 {
    let Some(prev) = previous else {
        return 0;
    };
    match (prev, current) {
        (MarkdownContent::ListItem { .. }, MarkdownContent::ListItem { .. }) => {
            metrics::conversation::LIST_ITEM_GAP_PX as i32
        }
        (_, MarkdownContent::Heading { .. }) => metrics::conversation::HEADING_BEFORE_GAP_PX as i32,
        (MarkdownContent::Heading { .. }, _) => metrics::conversation::HEADING_AFTER_GAP_PX as i32,
        (_, MarkdownContent::ListItem { .. }) => metrics::conversation::LIST_BEFORE_GAP_PX as i32,
        (MarkdownContent::ListItem { .. }, _) => metrics::conversation::LIST_AFTER_GAP_PX as i32,
        (
            _,
            MarkdownContent::CodeBlock { .. }
            | MarkdownContent::Blockquote { .. }
            | MarkdownContent::Rule
            | MarkdownContent::Table { .. },
        ) => metrics::spacing::MD as i32,
        _ => metrics::conversation::PARAGRAPH_GAP_PX as i32,
    }
}

/// Renders BEAM-authored semantic `MarkdownBlock`s (`AgentChatView.assistantMarkdownBlock`).
pub fn render_markdown_blocks(blocks: &[MarkdownBlock], code_bg: Option<Rgb>) -> gtk::Box {
    render_markdown_blocks_with_actions(blocks, code_bg, None)
}

/// Renders BEAM-authored semantic `MarkdownBlock`s with clickable code-card Copy and Apply buttons.
pub fn render_markdown_blocks_with_actions(
    blocks: &[MarkdownBlock],
    code_bg: Option<Rgb>,
    ctx: Option<&CodeBlockContext>,
) -> gtk::Box {
    let vbox = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(0)
        .hexpand(true)
        .build();

    let mut code_idx = 0usize;
    for (block, top_spacing) in visible_markdown_blocks(blocks) {
        let current_code_idx = if matches!(&block.content, MarkdownContent::CodeBlock { .. }) {
            let idx = code_idx;
            code_idx += 1;
            idx
        } else {
            0
        };
        vbox.append(&render_visible_markdown_block(
            block,
            top_spacing,
            code_bg,
            current_code_idx,
            ctx,
        ));
    }

    vbox
}

/// Reconciles a `gtk::Box` built by `render_markdown_blocks` in place without rebuilding unchanged leading blocks or wiping active text selection inside streaming prose/code blocks.
pub fn reconcile_markdown_blocks_box(
    vbox: &gtk::Box,
    old_blocks: &[MarkdownBlock],
    new_blocks: &[MarkdownBlock],
    code_bg: Option<Rgb>,
) {
    reconcile_markdown_blocks_box_with_actions(vbox, old_blocks, new_blocks, code_bg, None);
}

/// Reconciles a `gtk::Box` built by `render_markdown_blocks_with_actions` in place.
pub fn reconcile_markdown_blocks_box_with_actions(
    vbox: &gtk::Box,
    old_blocks: &[MarkdownBlock],
    new_blocks: &[MarkdownBlock],
    code_bg: Option<Rgb>,
    ctx: Option<&CodeBlockContext>,
) {
    let old_visible = visible_markdown_blocks(old_blocks);
    let new_visible = visible_markdown_blocks(new_blocks);
    let mut children = collect_box_children(vbox);

    let code_indices = |items: &[(&MarkdownBlock, i32)]| {
        let mut idx = 0usize;
        items
            .iter()
            .map(|(block, _)| {
                if matches!(&block.content, MarkdownContent::CodeBlock { .. }) {
                    let cur = idx;
                    idx += 1;
                    cur
                } else {
                    0
                }
            })
            .collect::<Vec<_>>()
    };
    let old_code_indices = code_indices(&old_visible);
    let new_code_indices = code_indices(&new_visible);

    if children.len() != old_visible.len() {
        for child in children {
            vbox.remove(&child);
        }
        for (idx, (block, top_spacing)) in new_visible.into_iter().enumerate() {
            vbox.append(&render_visible_markdown_block(
                block,
                top_spacing,
                code_bg,
                new_code_indices[idx],
                ctx,
            ));
        }
        return;
    }

    while children.len() > new_visible.len() {
        if let Some(removed) = children.pop() {
            vbox.remove(&removed);
        }
    }

    for (idx, (new_block, new_spacing)) in new_visible.iter().enumerate() {
        let code_idx = new_code_indices[idx];
        if idx < children.len() {
            let (old_block, old_spacing) = old_visible[idx];
            let code_idx_changed = matches!(&new_block.content, MarkdownContent::CodeBlock { .. })
                && old_code_indices[idx] != code_idx;
            if !code_idx_changed && old_block == *new_block && old_spacing == *new_spacing {
                continue;
            }
            if !code_idx_changed
                && try_update_markdown_block_widget(
                    &children[idx],
                    old_block,
                    new_block,
                    *new_spacing,
                    code_bg,
                    ctx,
                )
            {
                continue;
            }
            let replacement =
                render_visible_markdown_block(new_block, *new_spacing, code_bg, code_idx, ctx);
            if idx == 0 {
                vbox.prepend(&replacement);
            } else {
                replacement.insert_after(vbox, Some(&children[idx - 1]));
            }
            vbox.remove(&children[idx]);
            children[idx] = replacement;
        } else {
            let added =
                render_visible_markdown_block(new_block, *new_spacing, code_bg, code_idx, ctx);
            vbox.append(&added);
            children.push(added);
        }
    }
}

fn visible_markdown_blocks(blocks: &[MarkdownBlock]) -> Vec<(&MarkdownBlock, i32)> {
    let mut out = Vec::with_capacity(blocks.len());
    let mut previous: Option<&MarkdownContent> = None;
    for block in blocks {
        if let MarkdownContent::Spacer { height } = &block.content {
            if *height > 1 {
                out.push((block, 0));
            }
            continue;
        }
        let top_spacing = markdown_block_top_spacing(previous, &block.content);
        out.push((block, top_spacing));
        previous = Some(&block.content);
    }
    out
}

fn try_update_markdown_block_widget(
    widget: &gtk::Widget,
    old_block: &MarkdownBlock,
    new_block: &MarkdownBlock,
    new_spacing: i32,
    code_bg: Option<Rgb>,
    ctx: Option<&CodeBlockContext>,
) -> bool {
    let updated = match (&old_block.content, &new_block.content) {
        (
            MarkdownContent::Paragraph { lines: old_lines },
            MarkdownContent::Paragraph { lines: new_lines },
        ) => {
            if let Some(b) = widget.downcast_ref::<gtk::Box>() {
                reconcile_styled_lines_box(
                    b,
                    old_lines,
                    new_lines,
                    TypeStep::Title,
                    false,
                    true,
                    true,
                    code_bg,
                );
                true
            } else {
                false
            }
        }
        (
            MarkdownContent::Heading {
                level: l1,
                lines: old_lines,
            },
            MarkdownContent::Heading {
                level: l2,
                lines: new_lines,
            },
        ) if l1 == l2 => {
            if let Some(b) = widget.downcast_ref::<gtk::Box>() {
                let step = match *l2 {
                    0 | 1 => TypeStep::Heading,
                    2 => TypeStep::Toolbar,
                    _ => TypeStep::Title,
                };
                reconcile_styled_lines_box(
                    b, old_lines, new_lines, step, false, true, false, code_bg,
                );
                true
            } else {
                false
            }
        }
        (
            MarkdownContent::ListItem {
                indent: i1,
                ordered: o1,
                ordinal: n1,
                lines: old_lines,
            },
            MarkdownContent::ListItem {
                indent: i2,
                ordered: o2,
                ordinal: n2,
                lines: new_lines,
            },
        ) if old_block.block_id == new_block.block_id && i1 == i2 && o1 == o2 && n1 == n2 => {
            let (old_marker, old_body) = extract_list_item_parts(*o1, *n1, old_lines);
            let (new_marker, new_body) = extract_list_item_parts(*o2, *n2, new_lines);
            if old_marker != new_marker {
                false
            } else if let Some(row) = widget.downcast_ref::<gtk::Box>()
                && let Some(body) = row
                    .first_child()
                    .and_then(|marker_lbl| marker_lbl.next_sibling())
                    .and_then(|w| w.downcast::<gtk::Box>().ok())
            {
                reconcile_styled_lines_box(
                    &body,
                    &old_body,
                    &new_body,
                    TypeStep::Title,
                    false,
                    true,
                    true,
                    code_bg,
                );
                true
            } else {
                false
            }
        }
        (
            MarkdownContent::Blockquote { lines: old_lines },
            MarkdownContent::Blockquote { lines: new_lines },
        ) => {
            if let Some(b) = widget.downcast_ref::<gtk::Box>() {
                reconcile_styled_lines_box(
                    b,
                    old_lines,
                    new_lines,
                    TypeStep::Title,
                    false,
                    true,
                    true,
                    code_bg,
                );
                true
            } else {
                false
            }
        }
        (
            MarkdownContent::CodeBlock {
                language: l1,
                label: lb1,
                target_path: p1,
                lines: old_lines,
                ..
            },
            MarkdownContent::CodeBlock {
                language: l2,
                label: lb2,
                target_path: p2,
                lines: new_lines,
                ..
            },
        ) if l1 == l2 && lb1 == lb2 && p1 == p2 => try_update_code_card(
            widget,
            l2,
            lb2,
            new_block.flags & BLOCK_FLAG_COMPLETE != 0,
            old_lines,
            new_lines,
            ctx,
        ),
        _ => false,
    };
    if updated {
        widget.set_margin_top(new_spacing);
    }
    updated
}

fn try_update_code_card(
    widget: &gtk::Widget,
    language: &[u8],
    label: &[u8],
    is_complete: bool,
    old_lines: &[StyledLine],
    new_lines: &[StyledLine],
    ctx: Option<&CodeBlockContext>,
) -> bool {
    let Some(card) = widget.downcast_ref::<gtk::Box>() else {
        return false;
    };
    let children = collect_box_children(card);
    let Some(scroller) = children
        .iter()
        .find_map(|c| c.downcast_ref::<gtk::ScrolledWindow>())
    else {
        return false;
    };
    let Some(code_lines) = scroller.child().and_then(|c| {
        if let Some(vp) = c.downcast_ref::<gtk::Viewport>() {
            vp.child()
                .and_then(|inner| inner.downcast::<gtk::Box>().ok())
        } else {
            c.downcast::<gtk::Box>().ok()
        }
    }) else {
        return false;
    };
    reconcile_styled_lines_box(
        &code_lines,
        old_lines,
        new_lines,
        TypeStep::Body,
        true,
        false,
        false,
        None,
    );
    let actions_enabled = ctx.is_some_and(|c| c.actions_enabled && c.entry_id > 0);
    if let Some(header) = children.first().and_then(|c| c.downcast_ref::<gtk::Box>()) {
        for child in collect_box_children(header) {
            if let Some(lbl) = child.downcast_ref::<gtk::Label>()
                && lbl.has_css_class("minga-agent-code-streaming")
            {
                lbl.set_visible(!is_complete);
            } else if let Some(btn) = child.downcast_ref::<gtk::Button>() {
                if btn.has_css_class("minga-agent-code-apply-btn") {
                    btn.set_sensitive(actions_enabled && is_complete);
                } else if btn.has_css_class("minga-agent-code-copy-btn") {
                    btn.set_sensitive(actions_enabled);
                }
            }
        }
    }
    let label_str = checked_text(label);
    let lang_str = checked_text(language);
    let title_str = if !label_str.is_empty() {
        label_str.as_ref()
    } else if !lang_str.is_empty() {
        lang_str.as_ref()
    } else {
        "Code"
    };
    let accessible = format!(
        "Code block, {title_str}, {} lines, {}",
        new_lines.len(),
        if is_complete { "complete" } else { "streaming" }
    );
    card.update_property(&[gtk::accessible::Property::Label(&accessible)]);
    true
}

fn render_visible_markdown_block(
    block: &MarkdownBlock,
    top_spacing: i32,
    code_bg: Option<Rgb>,
    code_idx: usize,
    ctx: Option<&CodeBlockContext>,
) -> gtk::Widget {
    if let MarkdownContent::Spacer { height } = &block.content {
        let px = i32::from(height.saturating_sub(1)) * metrics::spacing::SM as i32;
        return gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .height_request(px)
            .build()
            .upcast();
    }

    let widget: gtk::Widget = match &block.content {
        MarkdownContent::Paragraph { lines } => {
            render_styled_lines_with_softening(lines, TypeStep::Title, false, true, true, code_bg)
                .upcast()
        }
        MarkdownContent::Heading { level, lines } => {
            let step = match *level {
                0 | 1 => TypeStep::Heading,
                2 => TypeStep::Toolbar,
                _ => TypeStep::Title,
            };
            render_styled_lines_with_softening(lines, step, false, true, false, code_bg).upcast()
        }
        MarkdownContent::ListItem {
            indent,
            ordered,
            ordinal,
            lines,
        } => {
            let (marker, body_lines) = extract_list_item_parts(*ordered, *ordinal, lines);
            let row = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(0)
                .hexpand(true)
                .margin_start(
                    i32::from(*indent) * metrics::conversation::LIST_INDENT_STEP_PX as i32,
                )
                .build();
            let marker_lbl = gtk::Label::builder()
                .label(&marker)
                .xalign(0.0)
                .yalign(0.0)
                .valign(gtk::Align::Start)
                .width_request(metrics::conversation::LIST_INDENT_STEP_PX as i32)
                .margin_end(if *ordered {
                    metrics::spacing::XS as i32
                } else {
                    0
                })
                .css_classes(["minga-agent-list-marker"])
                .build();
            row.append(&marker_lbl);
            let body = render_styled_lines_with_softening(
                &body_lines,
                TypeStep::Title,
                false,
                true,
                true,
                code_bg,
            );
            row.append(&body);
            row.upcast()
        }
        MarkdownContent::Blockquote { lines } => {
            let quote = render_styled_lines_with_softening(
                lines,
                TypeStep::Title,
                false,
                true,
                true,
                code_bg,
            );
            quote.add_css_class("minga-agent-md-blockquote");
            quote.upcast()
        }
        MarkdownContent::Rule => gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .hexpand(true)
            .css_classes(["minga-agent-md-rule"])
            .build()
            .upcast(),
        MarkdownContent::Spacer { .. } => unreachable!("handled above"),
        MarkdownContent::CodeBlock {
            language,
            label,
            target_path,
            lines,
            ..
        } => render_code_card(
            language,
            label,
            target_path,
            block.flags & BLOCK_FLAG_COMPLETE != 0,
            lines,
            code_idx,
            ctx,
        )
        .upcast(),
        MarkdownContent::Table {
            alignments,
            header,
            rows,
        } => render_markdown_table(alignments, header, rows, code_bg).upcast(),
    };
    if top_spacing > 0 {
        widget.set_margin_top(top_spacing);
    }
    widget
}

fn table_alignment_xalign(alignment: TableAlignment) -> f32 {
    match alignment {
        TableAlignment::Center => 0.5,
        TableAlignment::Right => 1.0,
        TableAlignment::None | TableAlignment::Left => 0.0,
    }
}

fn table_alignment_halign(alignment: TableAlignment) -> gtk::Align {
    match alignment {
        TableAlignment::Center => gtk::Align::Center,
        TableAlignment::Right => gtk::Align::End,
        TableAlignment::None | TableAlignment::Left => gtk::Align::Start,
    }
}

fn render_table_cell(
    cell: &StyledLine,
    alignment: TableAlignment,
    is_header: bool,
    is_last_col: bool,
    is_last_row: bool,
    is_alt_row: bool,
    code_bg: Option<Rgb>,
) -> gtk::Box {
    let mut cell_classes = vec!["minga-agent-md-table-cell"];
    if is_header {
        cell_classes.push("minga-agent-md-table-header-cell");
    } else if is_alt_row {
        cell_classes.push("minga-agent-md-table-cell-alt");
    }
    if is_last_col {
        cell_classes.push("minga-agent-md-table-cell-last");
    }
    if is_last_row {
        cell_classes.push("minga-agent-md-table-row-last");
    }

    let container = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .halign(gtk::Align::Fill)
        .valign(gtk::Align::Fill)
        .hexpand(true)
        .css_classes(cell_classes)
        .build();

    let empty = cell.runs.is_empty() || cell.runs.iter().all(|r| r.text.is_empty());
    let label = if empty {
        gtk::Label::builder()
            .label(" ")
            .xalign(table_alignment_xalign(alignment))
            .halign(table_alignment_halign(alignment))
            .hexpand(true)
            .css_classes(["minga-text-body"])
            .build()
    } else {
        let (markup, has_links) =
            styled_line_markup_with_softening(&cell.runs, false, !is_header, code_bg);
        let lbl = gtk::Label::builder()
            .xalign(table_alignment_xalign(alignment))
            .halign(table_alignment_halign(alignment))
            .hexpand(true)
            .selectable(true)
            .wrap(false)
            .css_classes(["minga-text-body"])
            .build();
        lbl.set_markup(&markup);
        if has_links {
            lbl.connect_activate_link(|lbl, uri| {
                if let Some(safe) = safe_link_url(uri) {
                    let window = lbl.root().and_then(|r| r.downcast::<gtk::Window>().ok());
                    gtk::UriLauncher::new(safe).launch(
                        window.as_ref(),
                        None::<&gio::Cancellable>,
                        |_| {},
                    );
                }
                glib::Propagation::Stop
            });
        }
        lbl
    };
    container.append(&label);
    container
}

fn render_markdown_table(
    alignments: &[TableAlignment],
    header: &[StyledLine],
    rows: &[Vec<StyledLine>],
    code_bg: Option<Rgb>,
) -> gtk::ScrolledWindow {
    let col_count = alignments.len();
    let row_count = rows.len();

    let grid = gtk::Grid::builder()
        .column_spacing(0)
        .row_spacing(0)
        .hexpand(true)
        .css_classes(["minga-agent-md-table"])
        .build();

    let header_is_last_row = row_count == 0;
    for (col_idx, cell) in header.iter().enumerate() {
        let alignment = alignments
            .get(col_idx)
            .copied()
            .unwrap_or(TableAlignment::None);
        let widget = render_table_cell(
            cell,
            alignment,
            true,
            col_idx + 1 == col_count,
            header_is_last_row,
            false,
            code_bg,
        );
        grid.attach(&widget, col_idx as i32, 0, 1, 1);
    }

    for (row_idx, row) in rows.iter().enumerate() {
        let is_last_row = row_idx + 1 == row_count;
        let is_alt_row = !row_idx.is_multiple_of(2);
        for (col_idx, cell) in row.iter().enumerate() {
            let alignment = alignments
                .get(col_idx)
                .copied()
                .unwrap_or(TableAlignment::None);
            let widget = render_table_cell(
                cell,
                alignment,
                false,
                col_idx + 1 == col_count,
                is_last_row,
                is_alt_row,
                code_bg,
            );
            grid.attach(&widget, col_idx as i32, (row_idx + 1) as i32, 1, 1);
        }
    }

    let scroller = gtk::ScrolledWindow::builder()
        .hscrollbar_policy(gtk::PolicyType::Automatic)
        .vscrollbar_policy(gtk::PolicyType::Never)
        .propagate_natural_height(true)
        .hexpand(true)
        .css_classes(["minga-agent-md-table-scroll"])
        .child(&grid)
        .build();
    let accessible = format!("Table, {col_count} columns, {row_count} rows");
    scroller.update_property(&[gtk::accessible::Property::Label(&accessible)]);
    scroller
}

fn render_code_card(
    language: &[u8],
    label: &[u8],
    target_path: &[u8],
    is_complete: bool,
    lines: &[StyledLine],
    code_idx: usize,
    ctx: Option<&CodeBlockContext>,
) -> gtk::Box {
    let card = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::SM as i32)
        .hexpand(true)
        .css_classes(["minga-agent-code-card"])
        .build();

    let header = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::SM as i32)
        .build();

    let label_str = checked_text(label);
    let lang_str = checked_text(language);
    let title_str = if !label_str.is_empty() {
        label_str.as_ref()
    } else if !lang_str.is_empty() {
        lang_str.as_ref()
    } else {
        "Code"
    };

    let title_lbl = gtk::Label::builder()
        .label(title_str)
        .xalign(0.0)
        .css_classes(["minga-agent-code-header", "minga-medium"])
        .build();
    header.append(&title_lbl);

    let path_str = checked_text(target_path);
    let has_target_path = !path_str.is_empty();
    if has_target_path {
        let path_lbl = gtk::Label::builder()
            .label(path_str.as_ref())
            .xalign(0.0)
            .hexpand(true)
            .ellipsize(gtk::pango::EllipsizeMode::Middle)
            .css_classes(["minga-agent-code-meta"])
            .build();
        header.append(&path_lbl);
    }

    let streaming_lbl = gtk::Label::builder()
        .label("streaming")
        .xalign(0.0)
        .visible(!is_complete)
        .css_classes(["minga-agent-code-meta", "minga-agent-code-streaming"])
        .build();
    header.append(&streaming_lbl);

    if !has_target_path {
        let spacer = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .hexpand(true)
            .build();
        header.append(&spacer);
    }

    let can_target = ctx.is_some_and(|c| c.actions_enabled && c.entry_id > 0);
    let show_apply = has_target_path && ctx.is_none_or(|c| c.apply_enabled);
    if show_apply {
        let apply_btn = gtk::Button::builder()
            .label("Apply")
            .focus_on_click(false)
            .sensitive(can_target && is_complete)
            .tooltip_text("Compare proposed code (ga)")
            .css_classes(["minga-agent-code-action-btn", "minga-agent-code-apply-btn"])
            .build();
        apply_btn.update_property(&[gtk::accessible::Property::Label("Apply code block")]);
        if let Some(ctx) = ctx {
            let sink = ctx.sink.clone();
            let epoch = ctx.epoch;
            let entry_id = ctx.entry_id;
            apply_btn.connect_clicked(move |btn| {
                sink.action(GuiAction::ExecuteCommand {
                    name: format!("agent_apply_code_block:{epoch}:{entry_id}:{code_idx}")
                        .into_bytes(),
                });
                trigger_button_confirmation(
                    btn,
                    "Apply",
                    "Apply code block",
                    "Sent",
                    "Apply requested",
                );
            });
            apply_btn.connect_destroy(clear_button_confirm_timer);
        }
        header.append(&apply_btn);
    }

    let copy_btn = gtk::Button::builder()
        .label("Copy")
        .focus_on_click(false)
        .sensitive(can_target)
        .tooltip_text("Copy code block (y)")
        .css_classes(["minga-agent-code-action-btn", "minga-agent-code-copy-btn"])
        .build();
    copy_btn.update_property(&[gtk::accessible::Property::Label("Copy code block")]);
    if let Some(ctx) = ctx {
        let sink = ctx.sink.clone();
        let epoch = ctx.epoch;
        let entry_id = ctx.entry_id;
        let pending_copy = ctx.pending_copy_btn.clone();
        copy_btn.connect_clicked(move |btn| {
            if let Some(slot) = pending_copy.as_ref() {
                *slot.borrow_mut() = Some(btn.downgrade());
            }
            sink.action(GuiAction::ExecuteCommand {
                name: format!("agent_copy_code_block:{epoch}:{entry_id}:{code_idx}").into_bytes(),
            });
        });
        let pending_destroy = ctx.pending_copy_btn.clone();
        copy_btn.connect_destroy(move |btn| {
            clear_button_confirm_timer(btn);
            if let Some(slot) = pending_destroy.as_ref() {
                let matches = slot
                    .borrow()
                    .as_ref()
                    .and_then(|w| w.upgrade())
                    .is_some_and(|b| b == *btn);
                if matches {
                    *slot.borrow_mut() = None;
                }
            }
        });
    }
    header.append(&copy_btn);

    card.append(&header);

    let code_lines = render_styled_lines(lines, TypeStep::Body, true, false);
    code_lines.set_margin_top(metrics::spacing::HAIRLINE as i32);
    code_lines.set_margin_bottom(metrics::spacing::HAIRLINE as i32);

    let scroller = gtk::ScrolledWindow::builder()
        .hscrollbar_policy(gtk::PolicyType::Automatic)
        .vscrollbar_policy(gtk::PolicyType::Never)
        .propagate_natural_height(true)
        .hexpand(true)
        .child(&code_lines)
        .build();
    card.append(&scroller);

    let focus_meta = build_focus_meta_strip();
    card.append(&focus_meta);

    let accessible = format!(
        "Code block, {title_str}, {} lines, {}",
        lines.len(),
        if is_complete { "complete" } else { "streaming" }
    );
    card.update_property(&[gtk::accessible::Property::Label(&accessible)]);
    card
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn safe_link_url_accepts_external_web_and_mailto_only() {
        assert_eq!(
            safe_link_url("https://example.com/docs"),
            Some("https://example.com/docs")
        );
        assert_eq!(
            safe_link_url("http://localhost:4000/api"),
            Some("http://localhost:4000/api")
        );
        assert_eq!(
            safe_link_url("mailto:dev@example.com"),
            Some("mailto:dev@example.com")
        );

        assert_eq!(safe_link_url("file:///etc/passwd"), None);
        assert_eq!(safe_link_url("/Users/me/code/retry.ex"), None);
        assert_eq!(safe_link_url("lib/minga/retry.ex"), None);
        assert_eq!(safe_link_url("https://"), None);
        assert_eq!(safe_link_url("mailto:"), None);
        assert_eq!(safe_link_url("javascript:alert(1)"), None);
    }

    #[test]
    fn local_url_run_produces_no_anchor_markup() {
        let runs = vec![StyledRun {
            text: b"retry.ex".to_vec(),
            fg: 0x8CAAEE,
            bg: 0,
            flags: RUN_FLAG_UNDERLINE | RUN_FLAG_LINK,
            url: Some(b"file:///home/user/retry.ex".to_vec()),
        }];
        let (markup, has_links) = styled_line_markup(&runs, false);
        assert!(!has_links);
        assert!(!markup.contains("<a "));
        assert!(markup.contains("underline=\"single\""));
        assert!(markup.contains("retry.ex"));
    }

    #[test]
    fn https_url_run_produces_anchor_markup() {
        let runs = vec![StyledRun {
            text: b"docs".to_vec(),
            fg: 0x8CAAEE,
            bg: 0,
            flags: RUN_FLAG_UNDERLINE | RUN_FLAG_LINK,
            url: Some(b"https://example.com/guide?a=1&b=2".to_vec()),
        }];
        let (markup, has_links) = styled_line_markup(&runs, false);
        assert!(has_links);
        assert!(markup.contains("<a href=\"https://example.com/guide?a=1&amp;b=2\">"));
    }

    #[test]
    fn extract_list_marker_strips_indent_and_prefix() {
        let bullet = StyledLine {
            runs: vec![StyledRun {
                text: b"  \xe2\x80\xa2 Doubles each attempt".to_vec(),
                fg: 0,
                bg: 0,
                flags: 0,
                url: None,
            }],
        };
        let (marker, rest) = extract_list_marker(&bullet, "\u{2022}");
        assert_eq!(marker, "\u{2022}");
        assert_eq!(rest.runs[0].text, b"Doubles each attempt");

        let ordered = StyledLine {
            runs: vec![StyledRun {
                text: b"12. Cap at 30 s".to_vec(),
                fg: 0,
                bg: 0,
                flags: 0,
                url: None,
            }],
        };
        let (marker, rest) = extract_list_marker(&ordered, "12.");
        assert_eq!(marker, "12.");
        assert_eq!(rest.runs[0].text, b"Cap at 30 s");
    }

    #[test]
    fn styled_line_markup_softens_prose_without_dimming_bold_or_code() {
        let runs = vec![
            StyledRun {
                text: b"plain ".to_vec(),
                fg: 0,
                bg: 0,
                flags: 0,
                url: None,
            },
            StyledRun {
                text: b"bold".to_vec(),
                fg: 0,
                bg: 0,
                flags: RUN_FLAG_BOLD,
                url: None,
            },
            StyledRun {
                text: b"code".to_vec(),
                fg: 0,
                bg: 0,
                flags: RUN_FLAG_CODE,
                url: None,
            },
        ];
        let (markup, _) =
            styled_line_markup_with_softening(&runs, false, true, Some(Rgb(0x29, 0x2C, 0x3C)));
        let expected_alpha = (metrics::conversation::PROSE_OPACITY * 100.0).round() as u32;
        assert!(markup.contains(&format!(
            "<span fgalpha=\"{expected_alpha}%\">plain </span>"
        )));
        assert!(markup.contains("<span weight=\"bold\">bold</span>"));
        assert!(
            markup.contains("<span background=\"#292c3c\" font_family=\"monospace\">code</span>")
        );
        assert!(!markup.contains("foreground="));
        gtk::pango::parse_markup(&markup, '\0').expect("valid Pango markup");
    }

    #[test]
    fn styled_line_markup_handles_heading_inheritance_and_code_bg_fallback() {
        let heading = vec![StyledRun {
            text: b"Summary".to_vec(),
            fg: 0,
            bg: 0,
            flags: RUN_FLAG_BOLD,
            url: None,
        }];
        let (heading_markup, _) =
            styled_line_markup_with_softening(&heading, false, false, Some(Rgb(0xE6, 0xE9, 0xEF)));
        assert_eq!(heading_markup, "<span weight=\"bold\">Summary</span>");
        assert!(!heading_markup.contains("foreground="));

        let explicit_bg = vec![StyledRun {
            text: b"ok".to_vec(),
            fg: 0x388E25,
            bg: 0x112233,
            flags: RUN_FLAG_CODE,
            url: None,
        }];
        let (explicit_markup, _) = styled_line_markup_with_softening(
            &explicit_bg,
            false,
            true,
            Some(Rgb(0xE6, 0xE9, 0xEF)),
        );
        assert!(explicit_markup.contains("background=\"#112233\""));
        assert!(!explicit_markup.contains("background=\"#e6e9ef\""));

        let block_code = vec![StyledRun {
            text: b"def ok, do: :ok".to_vec(),
            fg: 0,
            bg: 0,
            flags: RUN_FLAG_CODE,
            url: None,
        }];
        let (block_markup, _) = styled_line_markup_with_softening(
            &block_code,
            true,
            false,
            Some(Rgb(0xE6, 0xE9, 0xEF)),
        );
        assert!(!block_markup.contains("background="));
    }

    #[test]
    fn markdown_block_top_spacing_matches_prose_rhythm() {
        let paragraph = MarkdownContent::Paragraph { lines: Vec::new() };
        let heading = MarkdownContent::Heading {
            level: 2,
            lines: Vec::new(),
        };
        let list_item = MarkdownContent::ListItem {
            indent: 0,
            ordered: false,
            ordinal: 0,
            lines: Vec::new(),
        };
        let code_block = MarkdownContent::CodeBlock {
            language: Vec::new(),
            label: Vec::new(),
            target_path: Vec::new(),
            capability_flags: 0,
            lines: Vec::new(),
        };
        let blockquote = MarkdownContent::Blockquote { lines: Vec::new() };
        let rule = MarkdownContent::Rule;

        assert_eq!(markdown_block_top_spacing(None, &paragraph), 0);
        assert_eq!(
            markdown_block_top_spacing(Some(&paragraph), &paragraph),
            metrics::conversation::PARAGRAPH_GAP_PX as i32
        );
        assert_eq!(
            markdown_block_top_spacing(Some(&list_item), &list_item),
            metrics::conversation::LIST_ITEM_GAP_PX as i32
        );
        assert_eq!(
            markdown_block_top_spacing(Some(&paragraph), &list_item),
            metrics::conversation::LIST_BEFORE_GAP_PX as i32
        );
        assert_eq!(
            markdown_block_top_spacing(Some(&list_item), &paragraph),
            metrics::conversation::LIST_AFTER_GAP_PX as i32
        );
        assert_eq!(
            markdown_block_top_spacing(Some(&paragraph), &heading),
            metrics::conversation::HEADING_BEFORE_GAP_PX as i32
        );
        assert_eq!(
            markdown_block_top_spacing(Some(&heading), &paragraph),
            metrics::conversation::HEADING_AFTER_GAP_PX as i32
        );
        assert_eq!(
            markdown_block_top_spacing(Some(&list_item), &heading),
            metrics::conversation::HEADING_BEFORE_GAP_PX as i32
        );
        assert_eq!(
            markdown_block_top_spacing(Some(&heading), &list_item),
            metrics::conversation::HEADING_AFTER_GAP_PX as i32
        );
        assert_eq!(
            markdown_block_top_spacing(Some(&paragraph), &code_block),
            metrics::spacing::MD as i32
        );
        assert_eq!(
            markdown_block_top_spacing(Some(&paragraph), &blockquote),
            metrics::spacing::MD as i32
        );
        assert_eq!(
            markdown_block_top_spacing(Some(&paragraph), &rule),
            metrics::spacing::MD as i32
        );
        let table = MarkdownContent::Table {
            alignments: vec![TableAlignment::Left],
            header: Vec::new(),
            rows: Vec::new(),
        };
        assert_eq!(
            markdown_block_top_spacing(Some(&paragraph), &table),
            metrics::spacing::MD as i32
        );
    }

    #[test]
    fn table_alignment_maps_to_expected_gtk_alignment() {
        assert_eq!(table_alignment_xalign(TableAlignment::None), 0.0);
        assert_eq!(table_alignment_xalign(TableAlignment::Left), 0.0);
        assert_eq!(table_alignment_xalign(TableAlignment::Center), 0.5);
        assert_eq!(table_alignment_xalign(TableAlignment::Right), 1.0);
        assert_eq!(
            table_alignment_halign(TableAlignment::None),
            gtk::Align::Start
        );
        assert_eq!(
            table_alignment_halign(TableAlignment::Left),
            gtk::Align::Start
        );
        assert_eq!(
            table_alignment_halign(TableAlignment::Center),
            gtk::Align::Center
        );
        assert_eq!(
            table_alignment_halign(TableAlignment::Right),
            gtk::Align::End
        );
    }

    #[test]
    fn translate_selection_after_line_trim_shifts_surviving_selection_and_clears_evicted() {
        // "Three" (4..9) shifts to (0..5) when "Two\n" rolls off.
        assert_eq!(
            translate_selection_after_line_trim("Two\nThree\nFour", "Three\nFour\nFive", 4, 9),
            Some((0, 5))
        );
        // Reversed selection keeps its direction.
        assert_eq!(
            translate_selection_after_line_trim("Two\nThree\nFour", "Three\nFour\nFive", 9, 4),
            Some((5, 0))
        );
        // Selection on multi-byte UTF-8 line shifts in char offsets.
        assert_eq!(
            translate_selection_after_line_trim("α\nβ\nγ", "β\nγ\nδ", 2, 3),
            Some((0, 1))
        );
        // Appending without trimming leaves offsets untouched.
        assert_eq!(
            translate_selection_after_line_trim("Two\nThree\nFour", "Two\nThree\nFour!", 4, 9),
            Some((4, 9))
        );
        // Selection fully or partially on scrolled-off line clears.
        assert_eq!(
            translate_selection_after_line_trim("Two\nThree\nFour", "Three\nFour\nFive", 0, 3),
            None
        );
        assert_eq!(
            translate_selection_after_line_trim("Two\nThree\nFour", "Three\nFour\nFive", 2, 9),
            None
        );
        // Unrelated text clears.
        assert_eq!(
            translate_selection_after_line_trim("Two\nThree\nFour", "Five\nSix\nSeven", 4, 9),
            None
        );
    }
}
