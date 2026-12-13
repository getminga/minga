//! Inline agent clarification card (`gui_agent_chat` section `0x0B`, `docs/design/surfaces.md`, "Questions", `macos/Sources/Views/Agent/AgentQuestionCard.swift`).
//!
//! Pinned between the transcript and composer (`question_slot`), never floating over files. Shows `"Minga asks"` in the `needs_you` role, multi-question step strip (`✓` / `○`, clickable tabs, `"N of M"` counter), fully wrapped prompt and option rows (`1` to `9` fixed key column, bold labels, hanging indent, neutral bordered `"Recommended"` pill glued to the label's final word), multi-select checkboxes, a typed answer field growing up to 6 lines before scrolling inside itself, clickable footer hints + Submit button, and the 300 ms single-key guard on card appearance.

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk::{gdk, glib, graphene, gsk, pango};
use gtk4 as gtk;
use minga_model::design_tokens::ColorRole;
use minga_wire::hand::gui_agent_chat::{QuestionCard, QuestionOption};
use minga_wire::outbound::{GuiAction, QuestionActionId, QuestionIndex, QuestionStep};

use super::IntentSink;
use super::agent_approval_card::{WrapFlow, build_halo_dot};
use crate::editor::accessible::{AccessibleModel, changed_middle};
use crate::editor::columns::checked_text;
use crate::editor::motion::Blink;
use crate::shell::keys::mods;
use crate::style::{self, Rgb, RoleColors, bundled_themes, metrics};
use crate::surface::minibuffer::{grapheme_byte_offset, grapheme_char_offset};

/// Duration after a question card opens during which single-key answers are ignored (`PendingQuestion.@guard_ms`, `surfaces.md#questions`).
pub const GUARD_DURATION: Duration = Duration::from_millis(300);

/// Maximum lines the typed answer field grows to before scrolling inside itself (`surfaces.md#questions`, `AgentQuestionCard.swift:494`).
pub const MAX_TYPED_LINES: i32 = 6;

const CARET_WIDTH_PX: f64 = 2.0;

/// Question action wire codes (`AgentQuestionOffer.Action` in `ProtocolTypes.swift:47-50`).
pub mod action_id {
    pub const CHOOSE: u8 = 0;
    pub const STEP: u8 = 1;
    pub const SUBMIT: u8 = 2;
    pub const DECLINE: u8 = 3;
    pub const LATER: u8 = 4;
    pub const PREVIOUS_ROW: u8 = 5;
    pub const NEXT_ROW: u8 = 6;
    pub const TYPE: u8 = 7;
    pub const CONFIRM: u8 = 8;
}

/// Guards single-key answer shortcuts for 300 ms after a question card appears so typing cannot accidentally answer it.
#[derive(Clone, Debug, Default)]
pub struct SingleKeyGuard {
    active_offer: Option<u64>,
    opened_at: Option<Instant>,
}

impl SingleKeyGuard {
    pub fn new() -> SingleKeyGuard {
        SingleKeyGuard::default()
    }

    /// Updates the tracked offer. Transitioning from `None` or a different `offer` starts a fresh 300 ms window.
    pub fn record_card(&mut self, offer: Option<u64>, now: Instant) {
        match offer {
            None => {
                self.active_offer = None;
                self.opened_at = None;
            }
            Some(id) => {
                if self.active_offer != Some(id) {
                    self.active_offer = Some(id);
                    self.opened_at = Some(now);
                }
            }
        }
    }

    /// Returns `true` when `codepoint` + `modifiers` is a single-key answer that must be ignored during the initial 300 ms guard window.
    ///
    /// Navigation (`j`, `k`, `i`, `esc`, `Tab`, `Shift-Tab`, arrows) and non-answer keys are never guarded.
    pub fn is_guarded(
        &self,
        codepoint: char,
        modifiers: u8,
        editing: bool,
        multi_select: bool,
        now: Instant,
    ) -> bool {
        let Some(opened_at) = self.opened_at else {
            return false;
        };
        if now.saturating_duration_since(opened_at) >= GUARD_DURATION {
            return false;
        }
        if editing {
            return codepoint == '\r' && (modifiers == 0 || modifiers == mods::SUPER);
        }
        match (codepoint, modifiers) {
            ('1'..='9', 0) => true,
            ('n', 0) => true,
            ('\r', m) if m == 0 || m == mods::SUPER => true,
            (' ', 0) => multi_select,
            _ => false,
        }
    }

    pub fn active_offer(&self) -> Option<u64> {
        self.active_offer
    }
}

fn default_role_rgb(role: ColorRole, fallback: Rgb) -> Rgb {
    bundled_themes()
        .ok()
        .and_then(|t| t.into_iter().find(|t| t.id == "catppuccin_frappe"))
        .map(|t| t.roles.get(role))
        .unwrap_or(fallback)
}

fn role_rgba(rgb: Rgb) -> gdk::RGBA {
    gdk::RGBA::new(
        f32::from(rgb.0) / 255.0,
        f32::from(rgb.1) / 255.0,
        f32::from(rgb.2) / 255.0,
        1.0,
    )
}

fn now_seconds() -> f64 {
    glib::monotonic_time() as f64 / 1e6
}

#[derive(Debug)]
struct AnswerState {
    text: String,
    cursor_grapheme: usize,
    editing: bool,
    scroll_y: f64,
    bg_color: gdk::RGBA,
    text_color: gdk::RGBA,
    placeholder_color: gdk::RGBA,
    caret_color: gdk::RGBA,
    blink: Blink,
    blink_timer: Option<glib::SourceId>,
    accessible: AccessibleModel,
}

impl Default for AnswerState {
    fn default() -> AnswerState {
        AnswerState {
            text: String::new(),
            cursor_grapheme: 0,
            editing: false,
            scroll_y: 0.0,
            bg_color: role_rgba(default_role_rgb(ColorRole::Surface, Rgb(0x30, 0x34, 0x46))),
            text_color: role_rgba(default_role_rgb(ColorRole::Text, Rgb(0xC6, 0xD0, 0xF5))),
            placeholder_color: role_rgba(default_role_rgb(
                ColorRole::TextMuted,
                Rgb(0x83, 0x8B, 0xA7),
            )),
            caret_color: role_rgba(default_role_rgb(ColorRole::Focus, Rgb(0x8C, 0xAA, 0xEE))),
            blink: Blink::default(),
            blink_timer: None,
            accessible: AccessibleModel::default(),
        }
    }
}

mod answer_imp {
    use super::*;

    #[derive(Default)]
    pub struct QuestionAnswerView {
        pub(super) state: RefCell<AnswerState>,
        pub(super) reduce_motion_handler: RefCell<Option<glib::SignalHandlerId>>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for QuestionAnswerView {
        const NAME: &'static str = "MingaQuestionAnswerView";
        type Type = super::QuestionAnswerView;
        type ParentType = gtk::Widget;
        type Interfaces = (gtk::AccessibleText,);

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-question-answer");
            klass.set_accessible_role(gtk::AccessibleRole::TextBox);
        }
    }

    impl ObjectImpl for QuestionAnswerView {
        fn constructed(&self) {
            self.parent_constructed();
            let obj = self.obj();
            obj.set_focusable(false);
            obj.set_hexpand(true);
            obj.set_overflow(gtk::Overflow::Hidden);
            obj.update_property(&[
                gtk::accessible::Property::MultiLine(true),
                gtk::accessible::Property::Label("Type an answer"),
            ]);

            let weak = obj.downgrade();
            let handler = style::watch_reduce_motion(move |_| {
                if let Some(view) = weak.upgrade() {
                    view.refresh_blink();
                }
            });
            self.reduce_motion_handler.replace(handler);
        }

        fn dispose(&self) {
            if let (Some(handler), Some(settings)) =
                (self.reduce_motion_handler.take(), gtk::Settings::default())
            {
                settings.disconnect(handler);
            }
            if let Some(timer) = self.state.borrow_mut().blink_timer.take() {
                timer.remove();
            }
        }
    }

    impl WidgetImpl for QuestionAnswerView {
        fn request_mode(&self) -> gtk::SizeRequestMode {
            gtk::SizeRequestMode::HeightForWidth
        }

        fn measure(&self, orientation: gtk::Orientation, for_size: i32) -> (i32, i32, i32, i32) {
            match orientation {
                gtk::Orientation::Horizontal => (60, 220, -1, -1),
                gtk::Orientation::Vertical => {
                    let width = if for_size > 0 { for_size } else { 260 };
                    let (_, height) = self.obj().measure_height_for_width(width);
                    (height, height, -1, -1)
                }
                _ => (0, 0, -1, -1),
            }
        }

        fn size_allocate(&self, width: i32, height: i32, _baseline: i32) {
            self.obj().ensure_caret_visible(width, height);
        }

        fn snapshot(&self, snapshot: &gtk::Snapshot) {
            self.obj().draw(snapshot);
        }

        fn state_flags_changed(&self, previous: &gtk::StateFlags) {
            self.parent_state_flags_changed(previous);
            let obj = self.obj();
            let was_backdrop = previous.contains(gtk::StateFlags::BACKDROP);
            let now_backdrop = obj.state_flags().contains(gtk::StateFlags::BACKDROP);
            if was_backdrop != now_backdrop {
                obj.refresh_blink();
                obj.queue_draw();
            }
        }
    }

    impl AccessibleTextImpl for QuestionAnswerView {
        fn contents(&self, start: u32, end: u32) -> Option<glib::Bytes> {
            let state = self.state.borrow();
            Some(glib::Bytes::from(
                state.accessible.contents(start, end).as_bytes(),
            ))
        }

        fn contents_at(
            &self,
            offset: u32,
            granularity: gtk::AccessibleTextGranularity,
        ) -> Option<(u32, u32, glib::Bytes)> {
            let state = self.state.borrow();
            let (start, end) = state.accessible.contents_at(offset, granularity);
            Some((
                start,
                end,
                glib::Bytes::from(state.accessible.contents(start, end).as_bytes()),
            ))
        }

        fn caret_position(&self) -> u32 {
            self.state.borrow().accessible.caret
        }

        fn selection(&self) -> Vec<gtk::AccessibleTextRange> {
            Vec::new()
        }

        fn attributes(
            &self,
            _offset: u32,
        ) -> Vec<(gtk::AccessibleTextRange, glib::GString, glib::GString)> {
            Vec::new()
        }

        fn default_attributes(&self) -> Vec<(glib::GString, glib::GString)> {
            Vec::new()
        }
    }
}

glib::wrapper! {
    /// Display-only wrapping text input for the question card's typed answer row.
    ///
    /// The BEAM owns the draft string and grapheme cursor. This widget wraps text at its allocated width, grows up to 6 lines, and scrolls internally to keep the caret line in view.
    pub struct QuestionAnswerView(ObjectSubclass<answer_imp::QuestionAnswerView>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::AccessibleText, gtk::Buildable, gtk::ConstraintTarget;
}

impl Default for QuestionAnswerView {
    fn default() -> Self {
        Self::new()
    }
}

impl QuestionAnswerView {
    pub fn new() -> QuestionAnswerView {
        glib::Object::new()
    }

    pub fn update(
        &self,
        text: &str,
        cursor_grapheme: usize,
        editing: bool,
        roles: Option<&RoleColors>,
    ) {
        let (old_text, old_caret, old_editing) = {
            let state = self.imp().state.borrow();
            (state.text.clone(), state.accessible.caret, state.editing)
        };
        let new_caret = grapheme_char_offset(text, cursor_grapheme);
        let mut next_accessible = AccessibleModel::new(0, &[text.to_string()]);
        next_accessible.caret = new_caret;
        let text_change = {
            let mut state = self.imp().state.borrow_mut();
            let change = changed_middle(&state.accessible.text, &next_accessible.text);
            state.text = text.to_string();
            state.cursor_grapheme = cursor_grapheme;
            state.editing = editing;
            if let Some(roles) = roles {
                state.bg_color = role_rgba(roles.get(ColorRole::Surface));
                state.text_color = role_rgba(roles.get(ColorRole::Text));
                state.placeholder_color = role_rgba(roles.get(ColorRole::TextMuted));
                state.caret_color = role_rgba(roles.get(ColorRole::Focus));
            }
            if editing && (text != old_text || new_caret != old_caret || !old_editing) {
                state.blink.restart(now_seconds(), !style::reduce_motion());
            }
            state.accessible = next_accessible;
            change
        };

        if let Some(change) = text_change {
            if change.removed_end > change.start {
                self.update_contents(
                    gtk::AccessibleTextContentChange::Remove,
                    change.start,
                    change.removed_end,
                );
            }
            if change.inserted_end > change.start {
                self.update_contents(
                    gtk::AccessibleTextContentChange::Insert,
                    change.start,
                    change.inserted_end,
                );
            }
        }
        if old_text != text {
            self.queue_resize();
        }
        if new_caret != old_caret {
            self.update_caret_position();
        }
        let width = self.width();
        let height = self.height();
        if width > 0 && height > 0 {
            self.ensure_caret_visible(width, height);
        }
        self.refresh_blink();
        self.queue_draw();
    }

    /// Returns `(single_line_height, clamped_height)` in CSS pixels when wrapped to `width`.
    pub fn measure_height_for_width(&self, width: i32) -> (i32, i32) {
        let layout = self.build_layout(width.max(1));
        let line_h = self.line_height();
        let (_, ink_h) = layout.pixel_size();
        let max_h = self.max_lines_height().max(line_h);
        let clamped = ink_h.max(line_h).min(max_h);
        (line_h, clamped)
    }

    pub fn scroll_offset(&self) -> f64 {
        self.imp().state.borrow().scroll_y
    }

    fn line_height(&self) -> i32 {
        let layout = self.create_pango_layout(Some("Mg"));
        let (_, h) = layout.pixel_size();
        h.max(18)
    }

    fn max_lines_height(&self) -> i32 {
        let sample = std::iter::repeat_n("Mg", MAX_TYPED_LINES as usize)
            .collect::<Vec<_>>()
            .join("\n");
        let layout = self.create_pango_layout(Some(&sample));
        let (_, h) = layout.pixel_size();
        h.max(self.line_height().saturating_mul(MAX_TYPED_LINES - 1))
    }

    fn build_layout(&self, width: i32) -> pango::Layout {
        let state = self.imp().state.borrow();
        let show_placeholder = state.text.is_empty() && !state.editing;
        let displayed = if show_placeholder {
            "Type an answer\u{2026}"
        } else {
            state.text.as_str()
        };
        let layout = self.create_pango_layout(Some(displayed));
        let wrap_w = (width.saturating_sub(CARET_WIDTH_PX as i32 + 2)).max(1);
        layout.set_width(wrap_w * pango::SCALE);
        layout.set_wrap(pango::WrapMode::WordChar);
        layout
    }

    fn caret_rect(&self, layout: &pango::Layout) -> (f64, f64, f64) {
        let state = self.imp().state.borrow();
        let byte_idx = grapheme_byte_offset(&state.text, state.cursor_grapheme) as i32;
        let (strong, _) = layout.cursor_pos(byte_idx);
        let x = f64::from(strong.x()) / f64::from(pango::SCALE);
        let y = f64::from(strong.y()) / f64::from(pango::SCALE);
        let strong_h = f64::from(strong.height()) / f64::from(pango::SCALE);
        let h = if strong_h > 0.0 {
            strong_h
        } else {
            f64::from(self.line_height())
        };
        (x, y, h)
    }

    fn ensure_caret_visible(&self, width: i32, height: i32) {
        let layout = self.build_layout(width.max(1));
        let (_, total_h) = layout.pixel_size();
        let max_scroll = (f64::from(total_h) - f64::from(height)).max(0.0);
        let (_, caret_y, caret_h) = self.caret_rect(&layout);
        let mut state = self.imp().state.borrow_mut();
        let mut scroll = state.scroll_y.clamp(0.0, max_scroll);
        if state.editing {
            if caret_y < scroll {
                scroll = caret_y;
            } else if caret_y + caret_h > scroll + f64::from(height) {
                scroll = (caret_y + caret_h - f64::from(height)).clamp(0.0, max_scroll);
            }
        }
        // Snap scroll to the nearest enclosing line top when scrolled down so the prior line's descenders do not peek in.
        if scroll > 0.0 {
            for line_idx in 0..layout.line_count() {
                if let Some(line) = layout.line(line_idx) {
                    let pos = layout.index_to_pos(line.start_index());
                    let line_y = f64::from(pos.y()) / f64::from(pango::SCALE);
                    if line_y >= scroll - 2.0 {
                        let pad = if line_idx > 0 { 2.0 } else { 0.0 };
                        scroll = (line_y + pad).min(max_scroll + pad);
                        break;
                    }
                }
            }
        }
        state.scroll_y = scroll;
    }

    fn refresh_blink(&self) {
        let should_blink = {
            let state = self.imp().state.borrow();
            let active = !self.state_flags().contains(gtk::StateFlags::BACKDROP);
            state.editing && active && !style::reduce_motion()
        };
        let mut state = self.imp().state.borrow_mut();
        if !should_blink {
            if let Some(timer) = state.blink_timer.take() {
                timer.remove();
            }
            return;
        }
        if state.blink_timer.is_none() {
            let weak = self.downgrade();
            let id = glib::timeout_add_local(Duration::from_millis(260), move || {
                let Some(view) = weak.upgrade() else {
                    return glib::ControlFlow::Break;
                };
                view.queue_draw();
                glib::ControlFlow::Continue
            });
            state.blink_timer = Some(id);
        }
    }

    fn draw(&self, snapshot: &gtk::Snapshot) {
        let width = self.width();
        let height = self.height();
        if width <= 0 || height <= 0 {
            return;
        }
        let layout = self.build_layout(width);
        let (_, total_h) = layout.pixel_size();
        let (caret_x, caret_y, caret_h) = self.caret_rect(&layout);
        let (
            show_placeholder,
            editing,
            scroll_y,
            bg_color,
            text_color,
            placeholder_color,
            caret_color,
            blink,
        ) = {
            let state = self.imp().state.borrow();
            (
                state.text.is_empty() && !state.editing,
                state.editing,
                state.scroll_y,
                state.bg_color,
                state.text_color,
                state.placeholder_color,
                state.caret_color,
                state.blink,
            )
        };

        let clip = graphene::Rect::new(0.0, 0.0, width as f32, height as f32);
        snapshot.push_clip(&clip);
        snapshot.save();
        snapshot.translate(&graphene::Point::new(0.0, -(scroll_y as f32)));

        let fg = if show_placeholder {
            placeholder_color
        } else {
            text_color
        };
        snapshot.append_layout(&layout, &fg);

        let active = !self.state_flags().contains(gtk::StateFlags::BACKDROP);
        let caret_visible = if !editing || !active {
            false
        } else if style::reduce_motion() {
            true
        } else {
            blink.visible(now_seconds())
        };
        if caret_visible {
            let rect = graphene::Rect::new(
                (caret_x as f32)
                    .min((width as f32) - CARET_WIDTH_PX as f32)
                    .max(0.0),
                caret_y as f32,
                CARET_WIDTH_PX as f32,
                caret_h as f32,
            );
            snapshot.append_color(&caret_color, &rect);
        }

        snapshot.restore();

        let clipped_above = scroll_y > 1.0;
        let clipped_below = f64::from(total_h) > f64::from(height) + 1.0
            && scroll_y + f64::from(height) < f64::from(total_h) - 1.0;
        let fade_h = (metrics::spacing::XL as f32).min(height as f32 / 3.0);
        let mut opaque = bg_color;
        opaque.set_alpha(0.98);
        let mut mid = bg_color;
        mid.set_alpha(0.82);
        let mut clear = bg_color;
        clear.set_alpha(0.0);
        if clipped_above {
            snapshot.append_linear_gradient(
                &graphene::Rect::new(0.0, 0.0, width as f32, fade_h),
                &graphene::Point::new(0.0, 0.0),
                &graphene::Point::new(0.0, fade_h),
                &[
                    gsk::ColorStop::new(0.0, opaque),
                    gsk::ColorStop::new(0.35, mid),
                    gsk::ColorStop::new(1.0, clear),
                ],
            );
        }
        if clipped_below {
            let y0 = (height as f32) - fade_h;
            snapshot.append_linear_gradient(
                &graphene::Rect::new(0.0, y0, width as f32, fade_h),
                &graphene::Point::new(0.0, y0),
                &graphene::Point::new(0.0, height as f32),
                &[
                    gsk::ColorStop::new(0.0, clear),
                    gsk::ColorStop::new(0.65, mid),
                    gsk::ColorStop::new(1.0, opaque),
                ],
            );
        }

        snapshot.pop();
    }
}

/// Pure helper that returns the footer hints to display for `question`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FooterHintSpec {
    pub key: String,
    pub label: String,
    pub action: u8,
    pub index: u8,
}

/// Computes the footer hints in display order (`AgentQuestionCard.swift:351-374`).
pub fn footer_hints(question: &QuestionCard) -> Vec<FooterHintSpec> {
    let mut hints = Vec::new();
    let on_submit = usize::from(question.step) >= question.steps.len();

    if question.editing {
        hints.push(FooterHintSpec {
            key: "\u{21a9}".to_string(),
            label: "keep".to_string(),
            action: action_id::CONFIRM,
            index: 0,
        });
        hints.push(FooterHintSpec {
            key: "esc".to_string(),
            label: "options".to_string(),
            action: action_id::LATER,
            index: 0,
        });
    } else if !on_submit {
        if !question.options.is_empty() {
            let range_key = if question.options.len() == 1 {
                "1".to_string()
            } else {
                format!("1\u{2013}{}", question.options.len())
            };
            let verb = if question.multi_select {
                "tick"
            } else {
                "choose"
            };
            hints.push(FooterHintSpec {
                key: range_key,
                label: verb.to_string(),
                action: action_id::CHOOSE,
                index: question.highlight,
            });
        }
        hints.push(FooterHintSpec {
            key: "j".to_string(),
            label: "\u{2193}".to_string(),
            action: action_id::NEXT_ROW,
            index: 0,
        });
        hints.push(FooterHintSpec {
            key: "k".to_string(),
            label: "\u{2191}".to_string(),
            action: action_id::PREVIOUS_ROW,
            index: 0,
        });
        if question.multi_select {
            hints.push(FooterHintSpec {
                key: "space".to_string(),
                label: "tick".to_string(),
                action: action_id::CHOOSE,
                index: question.highlight,
            });
        }
        hints.push(FooterHintSpec {
            key: "i".to_string(),
            label: "type".to_string(),
            action: action_id::TYPE,
            index: 0,
        });
    }

    if question.steps.len() > 1 {
        let total = question.steps.len() + 1;
        let step = usize::from(question.step);
        let next_step = ((step + 1) % total) as u8;
        let prev_step = ((step + total - 1) % total) as u8;
        hints.push(FooterHintSpec {
            key: "Tab".to_string(),
            label: "next".to_string(),
            action: action_id::STEP,
            index: next_step,
        });
        hints.push(FooterHintSpec {
            key: "\u{21e7}Tab".to_string(),
            label: "previous".to_string(),
            action: action_id::STEP,
            index: prev_step,
        });
    }

    if !question.editing {
        hints.push(FooterHintSpec {
            key: "n".to_string(),
            label: "Don't answer".to_string(),
            action: action_id::DECLINE,
            index: 0,
        });
        hints.push(FooterHintSpec {
            key: "esc".to_string(),
            label: "later".to_string(),
            action: action_id::LATER,
            index: 0,
        });
    }

    hints
}

/// Emits a `GuiAction::AgentQuestionAction` when `step`, `action`, and `index` fall within protocol bounds.
pub fn send_question_action(
    sink: &IntentSink,
    offer: u64,
    step: u8,
    action: u8,
    index: u8,
) -> bool {
    let (Some(step), Some(action), Some(index)) = (
        QuestionStep::new(step),
        QuestionActionId::new(action),
        QuestionIndex::new(index),
    ) else {
        return false;
    };
    sink.action(GuiAction::AgentQuestionAction {
        offer,
        step,
        action,
        index,
    })
}

/// Interactive GTK4 question card (`SurfaceKind::AgentChat` `question_slot`).
pub struct AgentQuestionCard {
    root: gtk::Box,
    header_box: gtk::Box,
    body_scroll: gtk::ScrolledWindow,
    body_box: gtk::Box,
    fade_top: gtk::Box,
    fade_bottom: gtk::Box,
    footer_box: gtk::Box,
    sink: IntentSink,
    current: RefCell<Option<QuestionCard>>,
    last_roles: RefCell<Option<RoleColors>>,
    guard: Rc<RefCell<SingleKeyGuard>>,
    row_widgets: Rc<RefCell<Vec<gtk::Widget>>>,
    pending_highlight_scroll: Rc<Cell<Option<usize>>>,
    scroll_tick_active: Rc<Cell<bool>>,
    answer_view: QuestionAnswerView,
}

impl AgentQuestionCard {
    pub fn new(sink: IntentSink) -> AgentQuestionCard {
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .vexpand(false)
            .visible(false)
            .css_classes(["minga-question-card"])
            .build();
        root.set_accessible_role(gtk::AccessibleRole::Group);
        root.update_property(&[gtk::accessible::Property::Label("Minga asks")]);

        let header_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .build();

        let body_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::XS as i32)
            .hexpand(true)
            .build();

        let body_scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_height(true)
            .propagate_natural_width(false)
            .vexpand(true)
            .child(&body_box)
            .build();

        let fade_top = gtk::Box::builder()
            .css_classes(["minga-question-fade-top"])
            .valign(gtk::Align::Start)
            .hexpand(true)
            .can_target(false)
            .visible(false)
            .build();
        let fade_bottom = gtk::Box::builder()
            .css_classes(["minga-question-fade-bottom"])
            .valign(gtk::Align::End)
            .hexpand(true)
            .can_target(false)
            .visible(false)
            .build();

        let body_overlay = gtk::Overlay::builder()
            .hexpand(true)
            .vexpand(true)
            .child(&body_scroll)
            .build();
        body_overlay.add_overlay(&fade_top);
        body_overlay.add_overlay(&fade_bottom);

        let row_widgets: Rc<RefCell<Vec<gtk::Widget>>> = Rc::new(RefCell::new(Vec::new()));
        let pending_highlight_scroll: Rc<Cell<Option<usize>>> = Rc::new(Cell::new(None));
        let scroll_tick_active: Rc<Cell<bool>> = Rc::new(Cell::new(false));

        let vadj = body_scroll.vadjustment();
        let top_weak = fade_top.downgrade();
        let bottom_weak = fade_bottom.downgrade();
        let update_fades = move |adj: &gtk::Adjustment| {
            let Some(top) = top_weak.upgrade() else {
                return;
            };
            let Some(bottom) = bottom_weak.upgrade() else {
                return;
            };
            let val = adj.value();
            let page = adj.page_size();
            let upper = adj.upper();
            top.set_visible(val > 1.0);
            bottom.set_visible(upper > page + 1.0 && val + page < upper - 1.0);
        };
        let f1 = update_fades.clone();
        vadj.connect_value_changed(move |adj| f1(adj));
        let f2 = update_fades;
        let scroll_weak = body_scroll.downgrade();
        let box_weak = body_box.downgrade();
        let rows_ref = Rc::clone(&row_widgets);
        let pending_ref = Rc::clone(&pending_highlight_scroll);
        vadj.connect_changed(move |adj| {
            f2(adj);
            if let (Some(scroll), Some(body_box)) = (scroll_weak.upgrade(), box_weak.upgrade()) {
                flush_highlight_scroll(&scroll, &body_box, &rows_ref, &pending_ref);
            }
        });

        let footer_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .css_classes(["minga-question-footer"])
            .build();

        root.append(&header_box);
        root.append(&body_overlay);
        root.append(&footer_box);

        AgentQuestionCard {
            root,
            header_box,
            body_scroll,
            body_box,
            fade_top,
            fade_bottom,
            footer_box,
            sink,
            current: RefCell::new(None),
            last_roles: RefCell::new(None),
            guard: Rc::new(RefCell::new(SingleKeyGuard::new())),
            row_widgets,
            pending_highlight_scroll,
            scroll_tick_active,
            answer_view: QuestionAnswerView::new(),
        }
    }

    pub fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    pub fn guard(&self) -> &Rc<RefCell<SingleKeyGuard>> {
        &self.guard
    }

    pub fn answer_view(&self) -> &QuestionAnswerView {
        &self.answer_view
    }

    pub fn body_vadjustment(&self) -> gtk::Adjustment {
        self.body_scroll.vadjustment()
    }

    /// Updates the theme role colours used by the card's typed answer view.
    pub fn set_theme(&self, roles: &RoleColors) {
        if self.last_roles.borrow().as_ref() == Some(roles) {
            return;
        }
        *self.last_roles.borrow_mut() = Some(roles.clone());
        if let Some(question) = self.current.borrow().as_ref() {
            let typed_text = checked_text(&question.typed);
            self.answer_view.update(
                typed_text.as_ref(),
                usize::from(question.cursor),
                question.editing,
                Some(roles),
            );
        }
    }

    /// Updates the card for `question`. Hides the card when `None`.
    pub fn set_question(&self, question: Option<&QuestionCard>, roles: Option<&RoleColors>) {
        self.guard
            .borrow_mut()
            .record_card(question.map(|q| q.offer), Instant::now());

        let roles_changed = match roles {
            Some(r) if self.last_roles.borrow().as_ref() != Some(r) => {
                *self.last_roles.borrow_mut() = Some(r.clone());
                true
            }
            _ => false,
        };

        let Some(question) = question else {
            self.pending_highlight_scroll.set(None);
            if self.current.borrow().is_some() {
                *self.current.borrow_mut() = None;
                clear_box(&self.header_box);
                clear_box(&self.body_box);
                clear_box(&self.footer_box);
                self.row_widgets.borrow_mut().clear();
            }
            self.root.set_visible(false);
            return;
        };

        if self.current.borrow().as_ref() == Some(question) && !roles_changed {
            return;
        }
        *self.current.borrow_mut() = Some(question.clone());
        self.root.set_visible(true);

        if question.focused {
            self.root.remove_css_class("minga-question-unfocused");
        } else {
            self.root.add_css_class("minga-question-unfocused");
        }

        let stored_roles = self.last_roles.borrow().clone();
        let active_roles = roles.or(stored_roles.as_ref());
        self.rebuild_header(question);
        self.rebuild_body(question, active_roles);
        self.rebuild_footer(question);

        let on_submit = usize::from(question.step) >= question.steps.len();
        if question.focused && !on_submit {
            self.schedule_highlight_scroll(question.highlight as usize);
        } else {
            self.pending_highlight_scroll.set(None);
        }
    }

    fn rebuild_header(&self, q: &QuestionCard) {
        clear_box(&self.header_box);
        let on_submit = usize::from(q.step) >= q.steps.len();

        let top_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .build();

        let asks_group = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .valign(gtk::Align::Baseline)
            .build();
        asks_group.append(&build_halo_dot(12, "minga-role-needs_you"));
        let asks_label = gtk::Label::builder()
            .label("Minga asks")
            .valign(gtk::Align::Baseline)
            .css_classes(["minga-question-asks"])
            .build();
        asks_group.append(&asks_label);
        top_row.append(&asks_group);

        let step_title = if on_submit {
            "Submit".to_string()
        } else {
            q.steps
                .get(usize::from(q.step))
                .map_or_else(String::new, |s| checked_text(&s.header).into_owned())
        };
        if !step_title.is_empty() {
            let meta = gtk::Label::builder()
                .label(format!("\u{b7} {step_title}"))
                .xalign(0.0)
                .hexpand(true)
                .wrap(true)
                .wrap_mode(pango::WrapMode::WordChar)
                .valign(gtk::Align::Baseline)
                .css_classes(["minga-question-header-meta"])
                .build();
            top_row.append(&meta);
        } else {
            let spacer = gtk::Box::builder().hexpand(true).build();
            top_row.append(&spacer);
        }

        if q.steps.len() > 1 && !on_submit {
            let counter = gtk::Label::builder()
                .label(format!("{} of {}", usize::from(q.step) + 1, q.steps.len()))
                .valign(gtk::Align::Baseline)
                .css_classes(["minga-question-step-counter"])
                .build();
            top_row.append(&counter);
        }
        self.header_box.append(&top_row);

        if q.steps.len() > 1 {
            let strip = WrapFlow::new(metrics::spacing::XS as i32, metrics::spacing::XS as i32);
            strip.set_hexpand(true);
            for (idx, step) in q.steps.iter().enumerate() {
                let header = checked_text(&step.header);
                strip.append(&self.build_step_button(
                    q,
                    idx as u8,
                    header.as_ref(),
                    Some(step.answered),
                ));
            }
            strip.append(&self.build_step_button(q, q.steps.len() as u8, "Submit", None));
            self.header_box.append(&strip);
        }
    }

    fn build_step_button(
        &self,
        q: &QuestionCard,
        index: u8,
        label: &str,
        answered: Option<bool>,
    ) -> gtk::Button {
        let content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .build();
        if let Some(done) = answered {
            let mark = gtk::Label::builder()
                .label(if done { "\u{2713}" } else { "\u{25cb}" })
                .css_classes([if done {
                    "minga-question-step-check-done"
                } else {
                    "minga-question-step-check-pending"
                }])
                .build();
            content.append(&mark);
        }
        let text = gtk::Label::builder()
            .label(label)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .build();
        content.append(&text);

        let active = q.step == index;
        let btn = gtk::Button::builder()
            .child(&content)
            .can_focus(false)
            .focus_on_click(false)
            .css_classes(if active {
                vec!["minga-question-step", "minga-question-step-active"]
            } else {
                vec!["minga-question-step"]
            })
            .build();
        btn.set_cursor_from_name(Some("pointer"));
        let status_desc = match answered {
            Some(true) => "Answered",
            Some(false) => "Not answered",
            None => "Submit answers",
        };
        btn.update_property(&[gtk::accessible::Property::Label(&format!(
            "{label}, {status_desc}"
        ))]);

        let sink = self.sink.clone();
        let offer = q.offer;
        let current_step = q.step;
        btn.connect_clicked(move |_| {
            send_question_action(&sink, offer, current_step, action_id::STEP, index);
        });
        btn
    }

    fn rebuild_body(&self, q: &QuestionCard, roles: Option<&RoleColors>) {
        clear_box(&self.body_box);
        self.row_widgets.borrow_mut().clear();

        let on_submit = usize::from(q.step) >= q.steps.len();
        self.body_scroll.set_visible(!on_submit);
        if on_submit {
            self.fade_top.set_visible(false);
            self.fade_bottom.set_visible(false);
            return;
        }

        let prompt_text = checked_text(&q.prompt);
        let prompt = gtk::Label::builder()
            .label(prompt_text.as_ref())
            .xalign(0.0)
            .hexpand(true)
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .margin_bottom(metrics::spacing::XS as i32)
            .css_classes(["minga-question-prompt"])
            .build();
        self.body_box.append(&prompt);

        let key_group = gtk::SizeGroup::new(gtk::SizeGroupMode::Horizontal);
        for (idx, option) in q.options.iter().enumerate() {
            let row = self.build_option_row(q, option, idx, &key_group);
            self.row_widgets.borrow_mut().push(row.clone().upcast());
            self.body_box.append(&row);
        }

        let typed_row = self.build_typed_row(q, &key_group, roles);
        self.row_widgets
            .borrow_mut()
            .push(typed_row.clone().upcast());
        self.body_box.append(&typed_row);
    }

    fn build_option_row(
        &self,
        q: &QuestionCard,
        option: &QuestionOption,
        index: usize,
        key_group: &gtk::SizeGroup,
    ) -> gtk::Button {
        let is_selected = usize::from(q.highlight) == index;
        let is_focused_sel = is_selected && q.focused;
        let row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(0)
            .hexpand(true)
            .build();

        let accent = gtk::Box::builder()
            .vexpand(true)
            .css_classes(["minga-question-accent-bar"])
            .visible(is_focused_sel)
            .build();
        row.append(&accent);

        let inner = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .hexpand(true)
            .css_classes(["minga-question-row-inner"])
            .build();

        let num = gtk::Label::builder()
            .label(format!("{}", index + 1))
            .xalign(0.0)
            .valign(gtk::Align::Start)
            .width_request(20)
            .css_classes(["minga-question-num", "monospace"])
            .build();
        key_group.add_widget(&num);
        inner.append(&num);

        if q.multi_select {
            inner.append(&build_checkbox(option.checked, roles_focus_flag(q.focused)));
        }

        let content_col = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::HAIRLINE as i32)
            .hexpand(true)
            .build();

        let label_text = checked_text(&option.label);
        if option.recommended {
            content_col.append(&build_recommended_label(label_text.as_ref()));
        } else {
            let lbl = gtk::Label::builder()
                .label(label_text.as_ref())
                .xalign(0.0)
                .hexpand(true)
                .wrap(true)
                .wrap_mode(pango::WrapMode::WordChar)
                .css_classes(["minga-question-label"])
                .build();
            content_col.append(&lbl);
        }

        let desc_text = checked_text(&option.description);
        if !desc_text.is_empty() {
            let desc = gtk::Label::builder()
                .label(desc_text.as_ref())
                .xalign(0.0)
                .hexpand(true)
                .wrap(true)
                .wrap_mode(pango::WrapMode::WordChar)
                .css_classes(["minga-question-desc"])
                .build();
            content_col.append(&desc);
        }
        inner.append(&content_col);
        row.append(&inner);

        let btn = gtk::Button::builder()
            .child(&row)
            .can_focus(false)
            .focus_on_click(false)
            .hexpand(true)
            .overflow(gtk::Overflow::Hidden)
            .css_classes(if is_selected {
                vec!["minga-question-row", "minga-question-row-selected"]
            } else {
                vec!["minga-question-row"]
            })
            .build();
        btn.set_cursor_from_name(Some("pointer"));
        let mut a11y_parts = vec![label_text.to_string()];
        if option.recommended {
            a11y_parts.push("Recommended".to_string());
        }
        if q.multi_select {
            a11y_parts.push(
                if option.checked {
                    "Checked"
                } else {
                    "Unchecked"
                }
                .to_string(),
            );
        }
        btn.update_property(&[gtk::accessible::Property::Label(&a11y_parts.join(", "))]);

        let sink = self.sink.clone();
        let offer = q.offer;
        let step = q.step;
        let idx = index as u8;
        btn.connect_clicked(move |_| {
            send_question_action(&sink, offer, step, action_id::CHOOSE, idx);
        });
        btn
    }

    fn build_typed_row(
        &self,
        q: &QuestionCard,
        key_group: &gtk::SizeGroup,
        roles: Option<&RoleColors>,
    ) -> gtk::Button {
        let index = q.options.len();
        let is_selected = usize::from(q.highlight) == index;
        let is_focused_sel = is_selected && q.focused;
        let is_editing = q.focused && q.editing;

        let row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(0)
            .hexpand(true)
            .build();

        let accent = gtk::Box::builder()
            .vexpand(true)
            .css_classes(["minga-question-accent-bar"])
            .visible(is_focused_sel)
            .build();
        row.append(&accent);

        let inner = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .hexpand(true)
            .css_classes(["minga-question-row-inner"])
            .build();

        let num = gtk::Label::builder()
            .label(format!("{}", index + 1))
            .xalign(0.0)
            .valign(gtk::Align::Start)
            .margin_top(metrics::spacing::XS as i32)
            .width_request(20)
            .css_classes(["minga-question-num", "monospace"])
            .build();
        key_group.add_widget(&num);
        inner.append(&num);

        if q.multi_select {
            let spacer = gtk::Box::builder().width_request(18).build();
            inner.append(&spacer);
        }

        let typed_text = checked_text(&q.typed);
        self.answer_view.update(
            typed_text.as_ref(),
            usize::from(q.cursor),
            is_editing,
            roles,
        );
        // Reparent safely if previously mounted inside an earlier rebuilt typed_row.
        if let Some(prev_parent) = self.answer_view.parent()
            && let Ok(prev_box) = prev_parent.downcast::<gtk::Box>()
        {
            prev_box.remove(&self.answer_view);
        }

        let answer_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .css_classes(if is_editing {
                vec!["minga-question-answer-box", "minga-question-editing"]
            } else {
                vec!["minga-question-answer-box"]
            })
            .build();
        answer_box.append(&self.answer_view);
        inner.append(&answer_box);
        row.append(&inner);

        let btn = gtk::Button::builder()
            .child(&row)
            .can_focus(false)
            .focus_on_click(false)
            .hexpand(true)
            .overflow(gtk::Overflow::Hidden)
            .css_classes(if is_selected {
                vec!["minga-question-row", "minga-question-row-selected"]
            } else {
                vec!["minga-question-row"]
            })
            .build();
        btn.set_cursor_from_name(Some("pointer"));
        btn.update_property(&[gtk::accessible::Property::Label("Type an answer")]);

        let sink = self.sink.clone();
        let offer = q.offer;
        let step = q.step;
        let idx = index as u8;
        btn.connect_clicked(move |_| {
            send_question_action(&sink, offer, step, action_id::CHOOSE, idx);
        });
        btn
    }

    fn rebuild_footer(&self, q: &QuestionCard) {
        clear_box(&self.footer_box);

        let submit_text = checked_text(&q.submit_label);
        let hints_flow = if !submit_text.is_empty() {
            WrapFlow::new_with_trailing(
                metrics::spacing::MD as i32,
                metrics::spacing::XS as i32,
                metrics::spacing::MD as i32,
            )
        } else {
            WrapFlow::new(metrics::spacing::MD as i32, metrics::spacing::XS as i32)
        };
        hints_flow.set_hexpand(true);

        for spec in footer_hints(q) {
            let content = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .valign(gtk::Align::Baseline)
                .build();
            let k = gtk::Label::builder()
                .label(&spec.key)
                .valign(gtk::Align::Baseline)
                .single_line_mode(true)
                .css_classes(["minga-question-hint-key", "monospace"])
                .build();
            let l = gtk::Label::builder()
                .label(&spec.label)
                .valign(gtk::Align::Baseline)
                .single_line_mode(true)
                .css_classes(["minga-question-hint-label"])
                .build();
            content.append(&k);
            content.append(&l);

            let btn = gtk::Button::builder()
                .child(&content)
                .can_focus(false)
                .focus_on_click(false)
                .css_classes(["minga-question-hint"])
                .build();
            btn.set_cursor_from_name(Some("pointer"));
            btn.update_property(&[gtk::accessible::Property::Label(&format!(
                "{} {}",
                spec.key, spec.label
            ))]);

            let sink = self.sink.clone();
            let offer = q.offer;
            let step = q.step;
            let action = spec.action;
            let index = spec.index;
            btn.connect_clicked(move |_| {
                send_question_action(&sink, offer, step, action, index);
            });
            hints_flow.append(&btn);
        }

        if !submit_text.is_empty() {
            let content = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .valign(gtk::Align::Center)
                .build();
            let key = gtk::Label::builder()
                .label("\u{21a9}")
                .single_line_mode(true)
                .css_classes(["monospace"])
                .build();
            let label = gtk::Label::builder()
                .label(submit_text.as_ref())
                .single_line_mode(true)
                .build();
            content.append(&key);
            content.append(&label);

            let submit_btn = gtk::Button::builder()
                .child(&content)
                .can_focus(false)
                .focus_on_click(false)
                .valign(gtk::Align::Center)
                .css_classes(["minga-question-submit"])
                .build();
            submit_btn.set_cursor_from_name(Some("pointer"));
            submit_btn.update_property(&[gtk::accessible::Property::Label(submit_text.as_ref())]);

            let sink = self.sink.clone();
            let offer = q.offer;
            let step = q.step;
            let act = if q.steps.len() > 1 {
                action_id::SUBMIT
            } else {
                action_id::CONFIRM
            };
            submit_btn.connect_clicked(move |_| {
                send_question_action(&sink, offer, step, act, 0);
            });
            hints_flow.append(&submit_btn);
        }

        self.footer_box.append(&hints_flow);
    }

    fn schedule_highlight_scroll(&self, index: usize) {
        self.pending_highlight_scroll.set(Some(index));
        if flush_highlight_scroll(
            &self.body_scroll,
            &self.body_box,
            &self.row_widgets,
            &self.pending_highlight_scroll,
        ) {
            return;
        }
        if self.scroll_tick_active.replace(true) {
            return;
        }
        let scroll_weak = self.body_scroll.downgrade();
        let box_weak = self.body_box.downgrade();
        let rows = Rc::clone(&self.row_widgets);
        let pending = Rc::clone(&self.pending_highlight_scroll);
        let tick_active = Rc::clone(&self.scroll_tick_active);
        self.body_box.add_tick_callback(move |_, _| {
            let (Some(scroll), Some(body_box)) = (scroll_weak.upgrade(), box_weak.upgrade()) else {
                tick_active.set(false);
                return glib::ControlFlow::Break;
            };
            if flush_highlight_scroll(&scroll, &body_box, &rows, &pending) {
                tick_active.set(false);
                glib::ControlFlow::Break
            } else {
                glib::ControlFlow::Continue
            }
        });
    }
}

fn flush_highlight_scroll(
    body_scroll: &gtk::ScrolledWindow,
    body_box: &gtk::Box,
    row_widgets: &Rc<RefCell<Vec<gtk::Widget>>>,
    pending: &Rc<Cell<Option<usize>>>,
) -> bool {
    let Some(index) = pending.get() else {
        return true;
    };
    let widgets = row_widgets.borrow();
    let Some(target) = widgets.get(index) else {
        pending.set(None);
        return true;
    };
    let adj = body_scroll.vadjustment();
    let page = adj.page_size();
    if page <= 0.0 || target.height() <= 0 {
        return false;
    }
    let Some(bounds) = target.compute_bounds(body_box) else {
        return false;
    };
    if bounds.height() <= 0.0 {
        return false;
    }
    let top = f64::from(bounds.y());
    let bottom = top + f64::from(bounds.height());
    let val = adj.value();
    let target_top = if index == 0 { 0.0 } else { top };
    if target_top < val {
        adj.set_value(target_top);
    } else if bottom > val + page {
        adj.set_value((bottom - page).max(0.0));
    }
    pending.set(None);
    true
}

fn roles_focus_flag(focused: bool) -> &'static str {
    if focused {
        "minga-role-focus"
    } else {
        "minga-muted"
    }
}

/// Builds a 14x14 multi-select checkbox inside an 18px column matching `AgentQuestionCard.swift:224-228`.
fn build_checkbox(checked: bool, focus_class: &str) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(18)
        .content_height(18)
        .valign(gtk::Align::Start)
        .can_focus(false)
        .css_classes([if checked { focus_class } else { "minga-muted" }])
        .build();
    area.set_accessible_role(gtk::AccessibleRole::Presentation);
    area.set_draw_func(move |widget, cr, w, h| {
        let color = widget.color();
        let size = 14.0;
        let x = (f64::from(w) - size) / 2.0;
        let y = (f64::from(h) - size) / 2.0;
        let r = 3.5;
        let _ = cr.save();
        rounded_rect_path(cr, x, y, size, size, r);
        if checked {
            cr.set_source_rgba(
                f64::from(color.red()),
                f64::from(color.green()),
                f64::from(color.blue()),
                f64::from(color.alpha()),
            );
            let _ = cr.fill();
            // Draw crisp white/dark checkmark contrasting with the filled box.
            let lum = 0.299 * f64::from(color.red())
                + 0.587 * f64::from(color.green())
                + 0.114 * f64::from(color.blue());
            if lum > 0.55 {
                cr.set_source_rgb(0.14, 0.15, 0.20);
            } else {
                cr.set_source_rgb(0.96, 0.96, 0.98);
            }
            cr.set_line_width(1.8);
            cr.set_line_cap(gtk::cairo::LineCap::Round);
            cr.set_line_join(gtk::cairo::LineJoin::Round);
            cr.move_to(x + 3.2, y + 7.2);
            cr.line_to(x + 6.0, y + 10.0);
            cr.line_to(x + 10.8, y + 4.2);
            let _ = cr.stroke();
        } else {
            cr.set_source_rgba(
                f64::from(color.red()),
                f64::from(color.green()),
                f64::from(color.blue()),
                f64::from(color.alpha()) * 0.8,
            );
            cr.set_line_width(1.5);
            let _ = cr.stroke();
        }
        let _ = cr.restore();
    });
    area
}

fn rounded_rect_path(cr: &gtk::cairo::Context, x: f64, y: f64, w: f64, h: f64, r: f64) {
    let pi = std::f64::consts::PI;
    cr.new_sub_path();
    cr.arc(x + w - r, y + r, r, -pi / 2.0, 0.0);
    cr.arc(x + w - r, y + h - r, r, 0.0, pi / 2.0);
    cr.arc(x + r, y + h - r, r, pi / 2.0, pi);
    cr.arc(x + r, y + r, r, pi, 1.5 * pi);
    cr.close_path();
}

/// Builds a wrapping label whose `"Recommended"` pill is glued to the final word so wrapping never strands the pill alone (`surfaces.md#questions`).
fn build_recommended_label(label: &str) -> WrapFlow {
    let flow = WrapFlow::new(
        metrics::spacing::XS as i32,
        metrics::spacing::HAIRLINE as i32,
    );
    flow.set_hexpand(true);
    let words: Vec<&str> = label.split(' ').collect();
    if let Some((last, rest)) = words.split_last() {
        for word in rest {
            let w = gtk::Label::builder()
                .label(*word)
                .valign(gtk::Align::Baseline)
                .css_classes(["minga-question-label"])
                .build();
            flow.append(&w);
        }
        let tail = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .valign(gtk::Align::Baseline)
            .build();
        let last_lbl = gtk::Label::builder()
            .label(*last)
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .valign(gtk::Align::Baseline)
            .css_classes(["minga-question-label"])
            .build();
        let pill = gtk::Label::builder()
            .label("Recommended")
            .valign(gtk::Align::Baseline)
            .css_classes(["minga-question-recommended"])
            .build();
        tail.append(&last_lbl);
        tail.append(&pill);
        flow.append(&tail);
    }
    flow
}

fn clear_box(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use minga_wire::hand::gui_agent_chat::QuestionStep as WireStep;
    use minga_wire::outbound::Outbound;

    fn sample_question(multi_select: bool, steps: usize, editing: bool) -> QuestionCard {
        QuestionCard {
            offer: 42,
            focused: true,
            step: 0,
            steps: (0..steps)
                .map(|i| WireStep {
                    header: format!("Step {}", i + 1).into_bytes(),
                    answered: i == 0,
                })
                .collect(),
            prompt: b"Where should Minga show the reset time?".to_vec(),
            multi_select,
            options: vec![
                QuestionOption {
                    label: b"Clock time".to_vec(),
                    description: b"Resets 14:30".to_vec(),
                    recommended: true,
                    checked: multi_select,
                },
                QuestionOption {
                    label: b"Countdown".to_vec(),
                    description: b"Resets in 40 min".to_vec(),
                    recommended: false,
                    checked: false,
                },
            ],
            highlight: 0,
            typed: Vec::new(),
            editing,
            cursor: 0,
            submit_label: if multi_select {
                b"Send recommended".to_vec()
            } else if steps > 1 {
                b"Submit \xc2\xb7 1 of 4 answered".to_vec()
            } else {
                Vec::new()
            },
            queue_note: Vec::new(),
        }
    }

    #[test]
    fn single_key_guard_blocks_answer_keys_for_300ms_and_allows_navigation() {
        let mut guard = SingleKeyGuard::new();
        let t0 = Instant::now();
        guard.record_card(Some(100), t0);

        let t_before = t0 + Duration::from_millis(299);
        assert!(guard.is_guarded('1', 0, false, false, t_before));
        assert!(guard.is_guarded('9', 0, false, false, t_before));
        assert!(guard.is_guarded('n', 0, false, false, t_before));
        assert!(guard.is_guarded('\r', 0, false, false, t_before));
        assert!(guard.is_guarded('\r', mods::SUPER, false, false, t_before));
        // Space is guarded in multi-select, passthrough otherwise.
        assert!(guard.is_guarded(' ', 0, false, true, t_before));
        assert!(!guard.is_guarded(' ', 0, false, false, t_before));

        // Navigation and edit entry are never guarded.
        assert!(!guard.is_guarded('j', 0, false, false, t_before));
        assert!(!guard.is_guarded('k', 0, false, false, t_before));
        assert!(!guard.is_guarded('i', 0, false, false, t_before));
        assert!(!guard.is_guarded('\u{1b}', 0, false, false, t_before));
        assert!(!guard.is_guarded('\t', 0, false, false, t_before));

        // While editing typed text, digits and 'n' are allowed; only Return is guarded.
        assert!(!guard.is_guarded('1', 0, true, false, t_before));
        assert!(!guard.is_guarded('n', 0, true, false, t_before));
        assert!(guard.is_guarded('\r', 0, true, false, t_before));

        // At 300 ms the guard expires.
        let t_after = t0 + Duration::from_millis(300);
        assert!(!guard.is_guarded('1', 0, false, false, t_after));
        assert!(!guard.is_guarded('n', 0, false, false, t_after));
        assert!(!guard.is_guarded('\r', 0, false, false, t_after));

        // Re-recording the same offer keeps the original timestamp; a new offer resets it.
        guard.record_card(Some(100), t_after);
        assert!(!guard.is_guarded('1', 0, false, false, t_after));

        guard.record_card(Some(101), t_after);
        assert!(guard.is_guarded('1', 0, false, false, t_after + Duration::from_millis(50)));

        guard.record_card(None, t_after + Duration::from_millis(100));
        assert_eq!(guard.active_offer(), None);
    }

    #[test]
    fn footer_hints_match_single_choice_multi_select_multi_step_and_editing() {
        let single = sample_question(false, 1, false);
        let single_hints = footer_hints(&single);
        let single_keys: Vec<(&str, &str)> = single_hints
            .iter()
            .map(|h| (h.key.as_str(), h.label.as_str()))
            .collect();
        assert_eq!(
            single_keys,
            vec![
                ("1\u{2013}2", "choose"),
                ("j", "\u{2193}"),
                ("k", "\u{2191}"),
                ("i", "type"),
                ("n", "Don't answer"),
                ("esc", "later"),
            ]
        );

        let multi = sample_question(true, 4, false);
        let multi_hints = footer_hints(&multi);
        let multi_keys: Vec<&str> = multi_hints.iter().map(|h| h.key.as_str()).collect();
        assert_eq!(
            multi_keys,
            vec![
                "1\u{2013}2",
                "j",
                "k",
                "space",
                "i",
                "Tab",
                "\u{21e7}Tab",
                "n",
                "esc"
            ]
        );

        let editing = sample_question(false, 2, true);
        let edit_hints = footer_hints(&editing);
        let edit_keys: Vec<(&str, &str)> = edit_hints
            .iter()
            .map(|h| (h.key.as_str(), h.label.as_str()))
            .collect();
        assert_eq!(
            edit_keys,
            vec![
                ("\u{21a9}", "keep"),
                ("esc", "options"),
                ("Tab", "next"),
                ("\u{21e7}Tab", "previous"),
            ]
        );
    }

    #[test]
    fn send_question_action_validates_bounds_and_emits_exact_payload() {
        let sent = Rc::new(RefCell::new(Vec::<Outbound>::new()));
        let log = Rc::clone(&sent);
        let sink = IntentSink::new(move |m| {
            log.borrow_mut().push(m.clone());
            true
        });

        assert!(send_question_action(&sink, 99, 2, action_id::CHOOSE, 1));
        assert!(!send_question_action(&sink, 99, 5, action_id::CHOOSE, 0));
        assert!(!send_question_action(&sink, 99, 0, 99, 0));
        assert!(!send_question_action(&sink, 99, 0, action_id::CHOOSE, 9));

        assert_eq!(
            sent.borrow().as_slice(),
            &[Outbound::GuiAction(GuiAction::AgentQuestionAction {
                offer: 99,
                step: QuestionStep::new(2).unwrap(),
                action: QuestionActionId::new(action_id::CHOOSE).unwrap(),
                index: QuestionIndex::new(1).unwrap(),
            })]
        );
    }
}
