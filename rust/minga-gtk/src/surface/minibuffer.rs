//! The command line and prompts (`gui_minibuffer`, 0x7F; `docs/design/surfaces.md`, "Live prompts", "Quitting"; `docs/design/anatomy.md`, "Prompt and minibuffer").
//!
//! Positioned above the modeline (`Placement::Over { halign: Fill, valign: End }` inside `panes`). Shows prompt, input text with a blinking cursor at grapheme boundaries (multi-byte and combining text), completion candidates above the input bar with the selected row marked, non-input messages/confirmations, and search/prompt errors.
//!
//! Motion matches `macos/Sources/ContentView.swift:869-875` (150 ms slide-up + fade, or immediate under Reduce Motion per `docs/design/runs.md:222` via `style::motion::reduce_motion()`) and `macos/Sources/Views/Editor/BlinkingCursor.swift` (530 ms blink fallback, solid under Reduce Motion). Clicking a candidate or prompt choice sends `SemanticItemActivate` (`CommandCompletionAccept`), matching `macos/Sources/Views/Overlays/MinibufferView.swift:440-447`.

use std::cell::{Cell, RefCell};
use std::collections::HashSet;
use std::rc::Rc;

use gtk::gdk;
use gtk::glib;
use gtk::graphene;
use gtk::pango;
use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk4 as gtk;
use minga_model::design_tokens::ColorRole;
use minga_wire::hand::gui_minibuffer::{Candidate, MinibufferMode, MinibufferPanel};
use minga_wire::outbound::{GuiAction, SemanticActivation};
use unicode_segmentation::UnicodeSegmentation;

use super::{IntentSink, Presented, Surface, SurfaceKind};
use crate::editor::accessible::{AccessibleModel, changed_middle};
use crate::editor::columns::checked_text;
use crate::editor::motion::Blink;
use crate::style::{self, Rgb, RoleColors, bundled_themes, metrics};

/// `ContentView.swift:874`: normal minibuffer transition is 150 ms.
pub const TRANSITION_MS: u32 = 150;
/// `MinibufferView.swift:32-34`.
const BAR_HEIGHT_PX: i32 = 32;
const CANDIDATE_HEIGHT_PX: i32 = 28;
const MAX_VISIBLE_CANDIDATES: usize = 15;
const CARET_WIDTH_PX: f64 = 2.0;
const CARET_HEIGHT_PX: f64 = 16.0;
const NO_CURSOR: u16 = 0xFFFF;
/// Pango foreground alpha for unmatched characters on a selected candidate row (`0.82` in `MinibufferView.swift:466`).
const SELECTED_UNMATCHED_ALPHA: u16 = 53739;

/// Whether `mode` accepts text input (`EditorSemanticTypes.swift:147-152`).
pub fn accepts_text_input(mode: MinibufferMode) -> bool {
    matches!(
        mode,
        MinibufferMode::Command
            | MinibufferMode::SearchForward
            | MinibufferMode::SearchBackward
            | MinibufferMode::SearchPrompt
            | MinibufferMode::Eval
            | MinibufferMode::TextPrompt
    )
}

/// Whether `mode` presents action keys instead of editable input (`EditorSemanticTypes.swift:155-160`).
pub fn presents_action_keys(mode: MinibufferMode) -> bool {
    matches!(
        mode,
        MinibufferMode::SubstituteConfirm
            | MinibufferMode::ExtensionConfirm
            | MinibufferMode::DescribeKey
            | MinibufferMode::DeleteConfirm
            | MinibufferMode::ReviewConfirm
    )
}

/// Whether `panel` is the "New background agent" prompt (`MinibufferState.swift:76-78`).
pub fn is_new_task(panel: &MinibufferPanel) -> bool {
    panel.mode == MinibufferMode::TextPrompt
        && panel
            .candidate_ids
            .first()
            .is_some_and(|id| id.as_slice() == b"Start")
}

/// Whether `panel` is a non-editable confirmation prompt (`quit_prompt` / `:confirm`) with `cursor_pos == NO_CURSOR`.
pub fn is_confirmation_prompt(panel: &MinibufferPanel) -> bool {
    panel.mode == MinibufferMode::TextPrompt
        && panel.cursor_pos == NO_CURSOR
        && !is_new_task(panel)
        && !panel.candidates.is_empty()
}

/// Whether `context` in `mode` represents an error rather than a neutral count or status.
pub fn is_error_context(mode: MinibufferMode, context: &str) -> bool {
    matches!(
        mode,
        MinibufferMode::SearchForward
            | MinibufferMode::SearchBackward
            | MinibufferMode::SearchPrompt
    ) && context.starts_with("no match")
}

/// Byte offset in `text` for the `grapheme_pos`-th extended grapheme cluster (`String.split_at/2` in `CommandState.ex` / `Prompt.ex`).
pub fn grapheme_byte_offset(text: &str, grapheme_pos: usize) -> usize {
    text.grapheme_indices(true)
        .nth(grapheme_pos)
        .map_or(text.len(), |(byte, _)| byte)
}

/// Character offset (for `gtk::AccessibleText`) corresponding to `grapheme_pos` in `text`.
pub fn grapheme_char_offset(text: &str, grapheme_pos: usize) -> u32 {
    let byte = grapheme_byte_offset(text, grapheme_pos);
    text[..byte].chars().count() as u32
}

/// Byte ranges in `label` for 0-based grapheme `match_positions` (`MinibufferData.ex:642-659`).
pub fn match_byte_ranges(label: &str, match_positions: &[u16]) -> Vec<(u32, u32)> {
    if match_positions.is_empty() {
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

/// Revealer transition parameters for `reduce_motion` (`ContentView.swift:874` and `docs/design/runs.md:222`).
pub fn transition_spec(reduce_motion: bool) -> (gtk::RevealerTransitionType, u32) {
    if reduce_motion {
        (gtk::RevealerTransitionType::None, 0)
    } else {
        (gtk::RevealerTransitionType::SlideUp, TRANSITION_MS)
    }
}

fn default_focus_rgb() -> Rgb {
    bundled_themes()
        .ok()
        .and_then(|t| t.into_iter().find(|t| t.id == "catppuccin_frappe"))
        .map(|t| t.roles.get(ColorRole::Focus))
        .unwrap_or(Rgb(0xCA, 0x9E, 0xE6))
}

fn role_rgba(rgb: Rgb) -> gdk::RGBA {
    gdk::RGBA::new(
        f32::from(rgb.0) / 255.0,
        f32::from(rgb.1) / 255.0,
        f32::from(rgb.2) / 255.0,
        1.0,
    )
}

fn theme_rgb(model: Presented<'_>, role: ColorRole, fallback: Rgb) -> Rgb {
    model
        .committed
        .theme()
        .color(role.slot())
        .map(crate::editor::theme::rgb24)
        .unwrap_or(fallback)
}

fn now_seconds() -> f64 {
    glib::monotonic_time() as f64 / 1e6
}

struct InputState {
    text: String,
    prompt: String,
    accepts_input: bool,
    cursor_grapheme: usize,
    show_cursor: bool,
    scroll_x: f64,
    focus_color: gdk::RGBA,
    blink: Blink,
    blink_enabled: bool,
    blink_timer: Option<glib::SourceId>,
    accessible: AccessibleModel,
}

impl Default for InputState {
    fn default() -> InputState {
        InputState {
            text: String::new(),
            prompt: String::new(),
            accepts_input: true,
            cursor_grapheme: 0,
            show_cursor: false,
            scroll_x: 0.0,
            focus_color: role_rgba(default_focus_rgb()),
            blink: Blink::default(),
            blink_enabled: true,
            blink_timer: None,
            accessible: AccessibleModel::default(),
        }
    }
}

mod input_imp {
    use super::*;

    #[derive(Default)]
    pub struct MinibufferInput {
        pub(super) state: RefCell<InputState>,
        pub(super) reduce_motion_handler: RefCell<Option<glib::SignalHandlerId>>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for MinibufferInput {
        const NAME: &'static str = "MingaMinibufferInput";
        type Type = super::MinibufferInput;
        type ParentType = gtk::Widget;
        type Interfaces = (gtk::AccessibleText,);

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-minibuffer-input");
            klass.set_accessible_role(gtk::AccessibleRole::TextBox);
        }
    }

    impl ObjectImpl for MinibufferInput {
        fn constructed(&self) {
            self.parent_constructed();
            let obj = self.obj();
            obj.set_focusable(false);
            obj.set_hexpand(true);
            obj.set_valign(gtk::Align::Center);
            obj.set_overflow(gtk::Overflow::Hidden);
            obj.update_property(&[gtk::accessible::Property::MultiLine(false)]);

            let weak = obj.downgrade();
            let handler = style::watch_reduce_motion(move |_| {
                if let Some(input) = weak.upgrade() {
                    input.refresh_blink();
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

    impl WidgetImpl for MinibufferInput {
        fn snapshot(&self, snapshot: &gtk::Snapshot) {
            self.obj().draw(snapshot);
        }

        fn measure(&self, orientation: gtk::Orientation, _for_size: i32) -> (i32, i32, i32, i32) {
            match orientation {
                gtk::Orientation::Horizontal => (0, 120, -1, -1),
                gtk::Orientation::Vertical => (BAR_HEIGHT_PX, BAR_HEIGHT_PX, -1, -1),
                _ => (0, 0, -1, -1),
            }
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

    impl AccessibleTextImpl for MinibufferInput {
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
    /// The command line's text and grapheme-aligned blinking cursor, exposed to assistive technology as an editable `TextBox`.
    pub struct MinibufferInput(ObjectSubclass<input_imp::MinibufferInput>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::AccessibleText, gtk::Buildable, gtk::ConstraintTarget;
}

impl MinibufferInput {
    pub fn new() -> MinibufferInput {
        glib::Object::new()
    }

    pub fn set_state(
        &self,
        prompt: &str,
        text: &str,
        cursor_grapheme: usize,
        show_cursor: bool,
        accepts_input: bool,
        focus_color: gdk::RGBA,
    ) {
        let mut accessible = AccessibleModel::new(0, &[text.to_string()]);
        let caret = if show_cursor {
            grapheme_char_offset(text, cursor_grapheme)
        } else {
            text.chars().count() as u32
        };
        accessible.caret = caret;

        let (text_change, caret_changed, prompt_changed, accepts_changed) = {
            let mut state = self.imp().state.borrow_mut();
            let text_change = changed_middle(&state.accessible.text, &accessible.text);
            let caret_changed = state.accessible.caret != caret;
            let prompt_changed = state.prompt != prompt;
            let accepts_changed = state.accepts_input != accepts_input;

            state.text = text.to_string();
            state.prompt = prompt.to_string();
            state.accepts_input = accepts_input;
            state.cursor_grapheme = cursor_grapheme;
            state.show_cursor = show_cursor;
            state.focus_color = focus_color;
            state.accessible = accessible;
            (text_change, caret_changed, prompt_changed, accepts_changed)
        };

        if prompt_changed || accepts_changed {
            self.update_property(&[
                gtk::accessible::Property::Label(prompt),
                gtk::accessible::Property::ReadOnly(!accepts_input),
            ]);
        }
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
        if text_change.is_some() || caret_changed {
            self.update_caret_position();
        }

        self.refresh_blink();
        self.queue_draw();
    }

    pub fn set_cursor_blink(&self, enabled: bool) {
        self.imp().state.borrow_mut().blink_enabled = enabled;
        self.refresh_blink();
    }

    /// The text and caret reported through `AccessibleTextImpl`, for tests.
    pub fn accessible_text(&self) -> (String, u32) {
        let imp = self.imp();
        let len = imp.state.borrow().accessible.len();
        let bytes = imp
            .contents(0, len)
            .unwrap_or_else(|| glib::Bytes::from_static(b""));
        let text = String::from_utf8_lossy(bytes.as_ref()).into_owned();
        (text, imp.caret_position())
    }

    fn refresh_blink(&self) {
        let blinking_allowed = {
            let mut state = self.imp().state.borrow_mut();
            if let Some(timer) = state.blink_timer.take() {
                timer.remove();
            }
            let (desktop_blink, cycle_ms) = gtk::Settings::default().map_or((true, None), |s| {
                (s.is_gtk_cursor_blink(), Some(s.gtk_cursor_blink_time()))
            });
            state.blink.set_cycle_ms(cycle_ms);
            let allowed = state.show_cursor
                && state.blink_enabled
                && desktop_blink
                && !style::reduce_motion()
                && !self.state_flags().contains(gtk::StateFlags::BACKDROP);
            if allowed {
                state.blink.restart(now_seconds(), true);
            } else {
                state.blink.stop();
            }
            allowed
        };
        if blinking_allowed {
            self.schedule_blink();
        }
    }

    fn schedule_blink(&self) {
        let next = self
            .imp()
            .state
            .borrow()
            .blink
            .until_next_change(now_seconds());
        let Some(seconds) = next else { return };
        let ms = (seconds * 1000.0).ceil().max(1.0) as u64;
        let weak = self.downgrade();
        let id = glib::timeout_add_local_once(std::time::Duration::from_millis(ms), move || {
            let Some(view) = weak.upgrade() else { return };
            view.imp().state.borrow_mut().blink_timer = None;
            view.queue_draw();
            view.schedule_blink();
        });
        self.imp().state.borrow_mut().blink_timer = Some(id);
    }

    fn draw(&self, snapshot: &gtk::Snapshot) {
        let width = f64::from(self.width());
        let height = f64::from(self.height());
        if width <= 0.0 || height <= 0.0 {
            return;
        }

        let (text, cursor_grapheme, show_cursor, focus_color, blink_visible, old_scroll_x) = {
            let state = self.imp().state.borrow();
            (
                state.text.clone(),
                state.cursor_grapheme,
                state.show_cursor,
                state.focus_color,
                state.blink.visible(now_seconds()),
                state.scroll_x,
            )
        };

        let layout = self.create_pango_layout(Some(&text));
        let font = pango::FontDescription::from_string(&format!(
            "monospace {}px",
            metrics::TypeStep::Emphasis.px()
        ));
        layout.set_font_description(Some(&font));

        let (ink_w, layout_h) = {
            let (pw, ph) = layout.pixel_size();
            (f64::from(pw), f64::from(ph))
        };
        let cursor_byte = grapheme_byte_offset(&text, cursor_grapheme);
        let (strong_pos, _) = layout.cursor_pos(cursor_byte as i32);
        let cursor_x = f64::from(strong_pos.x()) / f64::from(pango::SCALE);

        let mut scroll_x = old_scroll_x;
        let max_scroll = (ink_w + CARET_WIDTH_PX - width).max(0.0);
        if cursor_x + CARET_WIDTH_PX > scroll_x + width {
            scroll_x = cursor_x + CARET_WIDTH_PX - width;
        }
        if cursor_x < scroll_x {
            scroll_x = cursor_x;
        }
        scroll_x = scroll_x.clamp(0.0, max_scroll);
        if (scroll_x - old_scroll_x).abs() > 0.01 {
            self.imp().state.borrow_mut().scroll_x = scroll_x;
        }

        let text_y = ((height - layout_h) / 2.0).max(0.0);
        let bounds = graphene::Rect::new(0.0, 0.0, width as f32, height as f32);
        snapshot.push_clip(&bounds);
        snapshot.save();
        snapshot.translate(&graphene::Point::new(-scroll_x as f32, text_y as f32));
        snapshot.append_layout(&layout, &self.color());
        snapshot.restore();

        if show_cursor {
            let backdrop = self.state_flags().contains(gtk::StateFlags::BACKDROP);
            if backdrop || blink_visible {
                let caret_x = (cursor_x - scroll_x).max(0.0);
                let caret_y = ((height - CARET_HEIGHT_PX) / 2.0).max(0.0);
                if backdrop {
                    let fg = self.color();
                    let muted = gdk::RGBA::new(fg.red(), fg.green(), fg.blue(), fg.alpha() * 0.5);
                    let caret_rect = graphene::Rect::new(
                        caret_x as f32,
                        caret_y as f32,
                        1.0,
                        CARET_HEIGHT_PX as f32,
                    );
                    snapshot.append_color(&muted, &caret_rect);
                } else {
                    let caret_rect = graphene::Rect::new(
                        caret_x as f32,
                        caret_y as f32,
                        CARET_WIDTH_PX as f32,
                        CARET_HEIGHT_PX as f32,
                    );
                    snapshot.append_color(&focus_color, &caret_rect);
                }
            }
        }
        snapshot.pop();
    }
}

impl Default for MinibufferInput {
    fn default() -> MinibufferInput {
        MinibufferInput::new()
    }
}

struct CandidateLabelMeta {
    label: gtk::Label,
    len: u32,
    ranges: Vec<(u32, u32)>,
}

/// The GTK4 minibuffer surface (`SurfaceKind::Minibuffer`).
pub struct Minibuffer {
    revealer: gtk::Revealer,
    candidate_scroll: gtk::ScrolledWindow,
    candidate_list: gtk::ListBox,
    count_label: gtk::Label,
    bar: gtk::Box,
    prompt_label: gtk::Label,
    input: MinibufferInput,
    bar_spacer: gtk::Box,
    context_box: gtk::Box,
    review_box: gtk::Box,
    review_prompt: gtk::Label,
    review_choices: gtk::Box,
    new_task_box: gtk::Box,
    new_task_context: gtk::Label,
    new_task_actions: gtk::Box,
    sink: IntentSink,
    current_panel: RefCell<Option<MinibufferPanel>>,
    current_colors: Rc<RefCell<(Rgb, Rgb, Rgb)>>,
    active_generation: Rc<RefCell<u32>>,
    candidate_ids: Rc<RefCell<Vec<Vec<u8>>>>,
    candidate_labels: Rc<RefCell<Vec<CandidateLabelMeta>>>,
    selected_index: Rc<Cell<Option<usize>>>,
}

impl Minibuffer {
    pub fn new(sink: IntentSink) -> Minibuffer {
        let (transition_type, duration) = transition_spec(style::reduce_motion());
        let revealer = gtk::Revealer::builder()
            .transition_type(transition_type)
            .transition_duration(duration)
            .reveal_child(false)
            .can_target(false)
            .halign(gtk::Align::Fill)
            .valign(gtk::Align::End)
            .build();

        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .css_classes(["minga-minibuffer"])
            .build();
        root.update_property(&[gtk::accessible::Property::Label("Minibuffer")]);

        let candidate_list = gtk::ListBox::builder()
            .selection_mode(gtk::SelectionMode::Single)
            .activate_on_single_click(true)
            .can_focus(false)
            .css_classes(["minga-mb-candidates"])
            .build();
        candidate_list.update_property(&[gtk::accessible::Property::Label("Minibuffer choices")]);

        let candidate_scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_height(true)
            .max_content_height((MAX_VISIBLE_CANDIDATES * CANDIDATE_HEIGHT_PX as usize) as i32)
            .child(&candidate_list)
            .visible(false)
            .build();

        let count_label = gtk::Label::builder()
            .halign(gtk::Align::End)
            .css_classes(["minga-mb-count", "minga-text-body"])
            .visible(false)
            .build();

        let bar = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .css_classes(["minga-mb-bar"])
            .build();

        let prompt_label = gtk::Label::builder()
            .xalign(0.0)
            .single_line_mode(true)
            .css_classes(["minga-mb-prompt", "minga-text-emphasis"])
            .build();

        let input = MinibufferInput::new();
        let bar_spacer = gtk::Box::builder().hexpand(true).visible(false).build();
        let context_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .visible(false)
            .build();

        bar.append(&prompt_label);
        bar.append(&input);
        bar.append(&bar_spacer);
        bar.append(&context_box);

        let review_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .css_classes(["minga-mb-review"])
            .visible(false)
            .build();
        let review_prompt = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .css_classes(["minga-text-emphasis", "minga-bold"])
            .build();
        let review_choices = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .halign(gtk::Align::End)
            .build();
        review_box.append(&review_prompt);
        review_box.append(&review_choices);

        let new_task_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .css_classes(["minga-mb-new-task-controls"])
            .visible(false)
            .build();
        let new_task_context = gtk::Label::builder()
            .xalign(0.0)
            .hexpand(true)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["monospace", "minga-text-body", "minga-mb-context"])
            .build();
        let new_task_actions = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();
        new_task_box.append(&new_task_context);
        new_task_box.append(&new_task_actions);

        root.append(&candidate_scroll);
        root.append(&count_label);
        root.append(&bar);
        root.append(&review_box);
        root.append(&new_task_box);
        revealer.set_child(Some(&root));

        let active_generation = Rc::new(RefCell::new(0u32));
        let candidate_ids: Rc<RefCell<Vec<Vec<u8>>>> = Rc::new(RefCell::new(Vec::new()));

        {
            let active_gen = Rc::clone(&active_generation);
            let ids = Rc::clone(&candidate_ids);
            let sink = sink.clone();
            candidate_list.connect_row_activated(move |_, row| {
                let idx = row.index();
                if idx < 0 {
                    return;
                }
                let generation = *active_gen.borrow();
                if let Some(item_id) = ids.borrow().get(idx as usize).cloned() {
                    sink.action(GuiAction::SemanticItemActivate {
                        activation: SemanticActivation::CommandCompletionAccept,
                        generation,
                        item_id,
                    });
                }
            });
        }

        let fallback_roles = bundled_themes()
            .ok()
            .and_then(|t| t.into_iter().find(|t| t.id == "catppuccin_frappe"))
            .map(|t| t.roles)
            .unwrap_or_else(|| RoleColors::from_fn(|_| Rgb(0x80, 0x80, 0x80)));
        let current_colors = Rc::new(RefCell::new((
            fallback_roles.get(ColorRole::Focus),
            fallback_roles.get(ColorRole::Text),
            fallback_roles.get(ColorRole::TextMuted),
        )));
        let candidate_labels: Rc<RefCell<Vec<CandidateLabelMeta>>> =
            Rc::new(RefCell::new(Vec::new()));
        let selected_index = Rc::new(Cell::new(None));

        {
            let labels = Rc::clone(&candidate_labels);
            let selected = Rc::clone(&selected_index);
            let colors = Rc::clone(&current_colors);
            candidate_list.connect_state_flags_changed(move |list, previous| {
                let was = previous.contains(gtk::StateFlags::BACKDROP);
                let now = list.state_flags().contains(gtk::StateFlags::BACKDROP);
                if was != now {
                    sync_candidate_label_attrs(
                        &labels.borrow(),
                        selected.get(),
                        now,
                        *colors.borrow(),
                    );
                }
            });
        }

        Minibuffer {
            revealer,
            candidate_scroll,
            candidate_list,
            count_label,
            bar,
            prompt_label,
            input,
            bar_spacer,
            context_box,
            review_box,
            review_prompt,
            review_choices,
            new_task_box,
            new_task_context,
            new_task_actions,
            sink,
            current_panel: RefCell::new(None),
            current_colors,
            active_generation,
            candidate_ids,
            candidate_labels,
            selected_index,
        }
    }

    pub fn is_open(&self) -> bool {
        self.revealer.reveals_child()
    }

    pub fn input_widget(&self) -> &MinibufferInput {
        &self.input
    }

    /// Presents one `MinibufferPanel` directly with explicit theme colours (`(focus, text, text_muted)`).
    pub fn set_panel(&self, panel: Option<&MinibufferPanel>, colors: Option<(Rgb, Rgb, Rgb)>) {
        if let Some(colors) = colors {
            *self.current_colors.borrow_mut() = colors;
        }
        let previous = self.current_panel.borrow().clone();
        if previous.as_ref() == panel && colors.is_none() {
            return;
        }
        *self.current_panel.borrow_mut() = panel.cloned();

        let (transition_type, duration) = transition_spec(style::reduce_motion());
        self.revealer.set_transition_type(transition_type);
        self.revealer.set_transition_duration(duration);

        let Some(panel) = panel else {
            *self.active_generation.borrow_mut() = 0;
            self.candidate_ids.borrow_mut().clear();
            self.candidate_labels.borrow_mut().clear();
            self.selected_index.set(None);
            self.bar.remove_css_class("minga-mb-divided");
            self.input.set_state(
                "",
                "",
                0,
                false,
                false,
                role_rgba(self.current_colors.borrow().0),
            );
            self.revealer.set_can_target(false);
            self.revealer.set_reveal_child(false);
            return;
        };

        *self.active_generation.borrow_mut() = panel.generation;
        let (focus_rgb, text_rgb, muted_rgb) = *self.current_colors.borrow();
        let focus_rgba = role_rgba(focus_rgb);

        let new_task = is_new_task(panel);
        let is_confirm_prompt = is_confirmation_prompt(panel);
        let show_candidates = !new_task
            && !panel.candidates.is_empty()
            && panel.mode != MinibufferMode::ReviewConfirm;

        if show_candidates {
            let candidates_changed = previous.as_ref().is_none_or(|prev| {
                prev.mode != panel.mode
                    || prev.candidates != panel.candidates
                    || prev.candidate_ids != panel.candidate_ids
                    || prev.generation != panel.generation
            }) || colors.is_some();
            if candidates_changed {
                self.rebuild_candidates(panel, focus_rgb, text_rgb, muted_rgb);
            } else if previous.as_ref().map(|p| p.selected_index) != Some(panel.selected_index) {
                self.select_candidate(panel);
            }
            self.candidate_scroll.set_visible(true);
            if is_confirm_prompt {
                self.bar.remove_css_class("minga-mb-divided");
                self.bar.add_css_class("minga-mb-confirm-header");
                if let Some(root) = self
                    .bar
                    .parent()
                    .and_then(|p| p.downcast::<gtk::Box>().ok())
                {
                    root.reorder_child_after(&self.bar, None::<&gtk::Widget>);
                }
            } else {
                self.bar.remove_css_class("minga-mb-confirm-header");
                self.bar.add_css_class("minga-mb-divided");
                if let Some(root) = self
                    .bar
                    .parent()
                    .and_then(|p| p.downcast::<gtk::Box>().ok())
                {
                    root.reorder_child_after(&self.bar, Some(&self.count_label));
                }
            }
        } else {
            clear_list_box(&self.candidate_list);
            self.candidate_ids.borrow_mut().clear();
            self.candidate_labels.borrow_mut().clear();
            self.selected_index.set(None);
            self.candidate_scroll.set_visible(false);
            self.bar.remove_css_class("minga-mb-divided");
            self.bar.remove_css_class("minga-mb-confirm-header");
        }

        if show_candidates
            && !is_confirm_prompt
            && usize::from(panel.total_candidates) > panel.candidates.len()
        {
            self.count_label.set_label(&format!(
                "↕ {} of {}",
                panel.candidates.len(),
                panel.total_candidates
            ));
            self.count_label.set_visible(true);
        } else {
            self.count_label.set_visible(false);
        }

        if panel.mode == MinibufferMode::ReviewConfirm {
            self.bar.set_visible(false);
            self.new_task_box.set_visible(false);
            self.rebuild_review_confirm(panel);
            self.review_box.set_visible(true);
            self.input.set_state("", "", 0, false, false, focus_rgba);
        } else {
            self.review_box.set_visible(false);
            self.bar.set_visible(true);
            self.update_input_bar(panel, new_task, is_confirm_prompt, focus_rgba);
            if new_task {
                self.rebuild_new_task_controls(panel);
                self.new_task_box.set_visible(true);
            } else {
                self.new_task_box.set_visible(false);
            }
        }

        self.revealer.set_can_target(true);
        self.revealer.set_reveal_child(true);
    }

    fn update_input_bar(
        &self,
        panel: &MinibufferPanel,
        new_task: bool,
        is_confirm_prompt: bool,
        focus_rgba: gdk::RGBA,
    ) {
        let prompt = checked_text(&panel.prompt);
        let input_text = checked_text(&panel.input);
        let context = checked_text(&panel.context);
        let accepts = accepts_text_input(panel.mode) && !is_confirm_prompt;
        let show_cursor = accepts && panel.cursor_pos != NO_CURSOR;

        self.prompt_label.set_label(prompt.as_ref());
        if panel.mode == MinibufferMode::TextPrompt {
            self.prompt_label.remove_css_class("minga-mb-prompt");
            self.prompt_label.add_css_class("minga-mb-prompt-text");
        } else {
            self.prompt_label.remove_css_class("minga-mb-prompt-text");
            self.prompt_label.add_css_class("minga-mb-prompt");
        }

        if accepts {
            self.input.set_visible(true);
            self.bar_spacer.set_visible(false);
            self.input.set_state(
                prompt.as_ref(),
                input_text.as_ref(),
                usize::from(panel.cursor_pos),
                show_cursor,
                true,
                focus_rgba,
            );
        } else {
            self.input.set_visible(false);
            self.bar_spacer.set_visible(true);
            self.input
                .set_state(prompt.as_ref(), "", 0, false, false, focus_rgba);
        }

        clear_box(&self.context_box);
        if !context.is_empty() && !new_task {
            if presents_action_keys(panel.mode) && context.contains('/') {
                let mut parts = context.splitn(2, ' ');
                let keys_part = parts.next().unwrap_or(context.as_ref());
                let count_part = parts.next().unwrap_or("");
                for key in keys_part.split('/') {
                    let badge = gtk::Label::builder()
                        .label(key)
                        .css_classes([
                            "minga-mb-badge",
                            "monospace",
                            "minga-text-body",
                            "minga-medium",
                        ])
                        .build();
                    badge.update_property(&[gtk::accessible::Property::Label(&format!(
                        "Press {key}"
                    ))]);
                    self.context_box.append(&badge);
                }
                if !count_part.is_empty() {
                    let count_lbl = gtk::Label::builder()
                        .label(count_part)
                        .css_classes(["minga-mb-context", "minga-text-body"])
                        .build();
                    self.context_box.append(&count_lbl);
                }
            } else {
                let css_class = if is_error_context(panel.mode, context.as_ref()) {
                    "minga-mb-error"
                } else {
                    "minga-mb-context"
                };
                let ctx_lbl = gtk::Label::builder()
                    .label(context.as_ref())
                    .single_line_mode(true)
                    .css_classes(["monospace", "minga-text-body", css_class])
                    .build();
                self.context_box.append(&ctx_lbl);
            }
            self.context_box.set_visible(true);
        } else {
            self.context_box.set_visible(false);
        }
    }

    fn rebuild_candidates(
        &self,
        panel: &MinibufferPanel,
        focus_rgb: Rgb,
        text_rgb: Rgb,
        muted_rgb: Rgb,
    ) {
        clear_list_box(&self.candidate_list);
        self.candidate_labels.borrow_mut().clear();
        let is_prompt_action = panel.mode == MinibufferMode::TextPrompt;
        let is_backdrop = self
            .candidate_list
            .state_flags()
            .contains(gtk::StateFlags::BACKDROP);
        self.candidate_list.set_selection_mode(if is_prompt_action {
            gtk::SelectionMode::None
        } else {
            gtk::SelectionMode::Single
        });
        *self.candidate_ids.borrow_mut() = panel.candidate_ids.clone();

        let selected = (!is_prompt_action).then_some(usize::from(panel.selected_index));
        self.selected_index.set(selected);

        let mut metas = Vec::with_capacity(panel.candidates.len());
        for (index, candidate) in panel.candidates.iter().enumerate() {
            let is_selected = selected == Some(index);
            let (row, meta) = build_candidate_row(
                candidate,
                is_prompt_action,
                is_selected,
                is_backdrop,
                (focus_rgb, text_rgb, muted_rgb),
            );
            metas.push(meta);
            self.candidate_list.append(&row);
        }
        *self.candidate_labels.borrow_mut() = metas;
        self.select_candidate(panel);
    }

    fn select_candidate(&self, panel: &MinibufferPanel) {
        if panel.mode == MinibufferMode::TextPrompt {
            self.selected_index.set(None);
            return;
        }
        let selected_idx = usize::from(panel.selected_index);
        self.selected_index.set(Some(selected_idx));
        let is_backdrop = self
            .candidate_list
            .state_flags()
            .contains(gtk::StateFlags::BACKDROP);
        sync_candidate_label_attrs(
            &self.candidate_labels.borrow(),
            Some(selected_idx),
            is_backdrop,
            *self.current_colors.borrow(),
        );
        let selected = i32::from(panel.selected_index);
        if let Some(row) = self.candidate_list.row_at_index(selected) {
            self.candidate_list.select_row(Some(&row));
            scroll_row_into_view(&self.candidate_scroll, &self.candidate_list, &row);
        }
    }

    fn rebuild_review_confirm(&self, panel: &MinibufferPanel) {
        clear_box(&self.review_choices);
        let prompt = checked_text(&panel.prompt);
        let input = checked_text(&panel.input);
        self.review_prompt.set_label(&format!("{prompt}{input}"));

        for (candidate, id) in panel.candidates.iter().zip(&panel.candidate_ids) {
            let btn = self.action_button(candidate, id, panel.generation, true);
            self.review_choices.append(&btn);
        }
    }

    fn rebuild_new_task_controls(&self, panel: &MinibufferPanel) {
        clear_box(&self.new_task_actions);
        let context = checked_text(&panel.context);
        self.new_task_context.set_label(context.as_ref());
        self.new_task_context
            .update_property(&[gtk::accessible::Property::Label(&format!(
                "Attached context: {context}"
            ))]);

        // Reading order from `MinibufferView.swift:94-98`: Context, Start, Cancel.
        for target_id in [
            b"Context".as_slice(),
            b"Start".as_slice(),
            b"Cancel".as_slice(),
        ] {
            if let Some(idx) = panel
                .candidate_ids
                .iter()
                .position(|id| id.as_slice() == target_id)
            {
                let btn = self.action_button(
                    &panel.candidates[idx],
                    &panel.candidate_ids[idx],
                    panel.generation,
                    false,
                );
                self.new_task_actions.append(&btn);
            }
        }
    }

    fn action_button(
        &self,
        candidate: &Candidate,
        item_id: &[u8],
        offered_generation: u32,
        emphasis_label: bool,
    ) -> gtk::Button {
        let label_str = checked_text(&candidate.label);
        let annotation_str = checked_text(&candidate.annotation);
        let desc_str = checked_text(&candidate.description);

        let content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .build();
        if !annotation_str.is_empty() {
            let key_lbl = gtk::Label::builder()
                .label(annotation_str.as_ref())
                .css_classes(["monospace", "minga-text-body"])
                .build();
            content.append(&key_lbl);
        }
        let text_class = if emphasis_label {
            "minga-text-emphasis"
        } else {
            "minga-text-body"
        };
        let text_lbl = gtk::Label::builder()
            .label(label_str.as_ref())
            .css_classes([text_class])
            .build();
        content.append(&text_lbl);

        let button = gtk::Button::builder()
            .child(&content)
            .focus_on_click(false)
            .can_focus(false)
            .css_classes(["minga-mb-action"])
            .build();
        button.set_cursor_from_name(Some("pointer"));
        if !desc_str.is_empty() {
            button.set_tooltip_text(Some(desc_str.as_ref()));
        }
        button.update_property(&[gtk::accessible::Property::Label(label_str.as_ref())]);

        let active_gen = Rc::clone(&self.active_generation);
        let item_id = item_id.to_vec();
        let sink = self.sink.clone();
        button.connect_clicked(move |_| {
            if *active_gen.borrow() == offered_generation {
                sink.action(GuiAction::SemanticItemActivate {
                    activation: SemanticActivation::CommandCompletionAccept,
                    generation: offered_generation,
                    item_id: item_id.clone(),
                });
            }
        });
        button
    }
}

impl Surface for Minibuffer {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::Minibuffer
    }

    fn widget(&self) -> gtk::Widget {
        self.revealer.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        let (prev_focus, prev_text, prev_muted) = *self.current_colors.borrow();
        let focus_rgb = theme_rgb(model, ColorRole::Focus, prev_focus);
        let text_rgb = theme_rgb(model, ColorRole::Text, prev_text);
        let muted_rgb = theme_rgb(model, ColorRole::TextMuted, prev_muted);
        let colors = ((focus_rgb, text_rgb, muted_rgb) != (prev_focus, prev_text, prev_muted))
            .then_some((focus_rgb, text_rgb, muted_rgb));

        self.input
            .set_cursor_blink(model.chrome.cursor_animation().unwrap_or(true));
        self.set_panel(model.chrome.minibuffer(), colors);
    }
}

fn candidate_label_attrs(
    label_len: u32,
    ranges: &[(u32, u32)],
    is_selected: bool,
    is_backdrop: bool,
    (focus_rgb, text_rgb, muted_rgb): (Rgb, Rgb, Rgb),
) -> Option<pango::AttrList> {
    if ranges.is_empty() {
        return None;
    }
    let attrs = pango::AttrList::new();
    if is_selected {
        let mut cursor = 0u32;
        for &(start, end) in ranges {
            if cursor < start {
                let mut alpha = pango::AttrInt::new_foreground_alpha(SELECTED_UNMATCHED_ALPHA);
                alpha.set_start_index(cursor);
                alpha.set_end_index(start);
                attrs.insert(alpha);
            }
            cursor = end;
        }
        if cursor < label_len {
            let mut alpha = pango::AttrInt::new_foreground_alpha(SELECTED_UNMATCHED_ALPHA);
            alpha.set_start_index(cursor);
            alpha.set_end_index(label_len);
            attrs.insert(alpha);
        }
    }

    let match_rgb = if is_backdrop {
        muted_rgb
    } else if is_selected {
        text_rgb
    } else {
        focus_rgb
    };
    let (r, g, b) = (
        u16::from(match_rgb.0) * 257,
        u16::from(match_rgb.1) * 257,
        u16::from(match_rgb.2) * 257,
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

fn sync_candidate_label_attrs(
    labels: &[CandidateLabelMeta],
    selected: Option<usize>,
    is_backdrop: bool,
    colors: (Rgb, Rgb, Rgb),
) {
    for (idx, meta) in labels.iter().enumerate() {
        let is_selected = selected == Some(idx);
        let attrs = candidate_label_attrs(meta.len, &meta.ranges, is_selected, is_backdrop, colors);
        meta.label.set_attributes(attrs.as_ref());
    }
}

fn build_candidate_row(
    candidate: &Candidate,
    is_prompt_action: bool,
    is_selected: bool,
    is_backdrop: bool,
    colors: (Rgb, Rgb, Rgb),
) -> (gtk::ListBoxRow, CandidateLabelMeta) {
    let label_str = checked_text(&candidate.label);
    let desc_str = checked_text(&candidate.description);
    let ann_str = checked_text(&candidate.annotation);

    let row_box = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::MD as i32)
        .build();

    let label_widget = gtk::Label::builder()
        .label(label_str.as_ref())
        .xalign(0.0)
        .single_line_mode(true)
        .ellipsize(pango::EllipsizeMode::End)
        .css_classes(["monospace", "minga-text-emphasis"])
        .build();

    let label_len = label_str.len() as u32;
    let ranges = match_byte_ranges(label_str.as_ref(), &candidate.match_positions);
    let attrs = candidate_label_attrs(label_len, &ranges, is_selected, is_backdrop, colors);
    label_widget.set_attributes(attrs.as_ref());
    row_box.append(&label_widget);
    let meta = CandidateLabelMeta {
        label: label_widget,
        len: label_len,
        ranges,
    };

    if is_prompt_action && !ann_str.is_empty() {
        let ann_widget = gtk::Label::builder()
            .label(ann_str.as_ref())
            .single_line_mode(true)
            .css_classes(["monospace", "minga-text-small", "minga-mb-prompt-key"])
            .build();
        row_box.append(&ann_widget);
    }

    if !desc_str.is_empty() {
        let desc_widget = gtk::Label::builder()
            .label(desc_str.as_ref())
            .xalign(0.0)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .hexpand(true)
            .css_classes(["minga-text-body", "minga-mb-desc"])
            .build();
        row_box.append(&desc_widget);
    } else {
        let spacer = gtk::Box::builder().hexpand(true).build();
        row_box.append(&spacer);
    }

    if !is_prompt_action && !ann_str.is_empty() {
        let ann_widget = gtk::Label::builder()
            .label(ann_str.as_ref())
            .single_line_mode(true)
            .css_classes(["monospace", "minga-text-body", "minga-mb-annotation"])
            .build();
        row_box.append(&ann_widget);
    }

    let row = gtk::ListBoxRow::builder()
        .child(&row_box)
        .activatable(true)
        .focus_on_click(false)
        .can_focus(false)
        .build();
    row.set_cursor_from_name(Some("pointer"));

    let mut accessible_value = if is_selected { "selected" } else { "available" }.to_string();
    if !desc_str.is_empty() {
        accessible_value.push_str(", ");
        accessible_value.push_str(desc_str.as_ref());
    }
    if is_prompt_action && !ann_str.is_empty() {
        accessible_value.push_str(", ");
        accessible_value.push_str(ann_str.as_ref());
    }
    row.update_property(&[
        gtk::accessible::Property::Label(label_str.as_ref()),
        gtk::accessible::Property::Description(&accessible_value),
    ]);
    (row, meta)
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

    #[test]
    fn grapheme_cursor_stops_on_combining_and_emoji_cluster_boundaries() {
        // "e\u{0301}" is one grapheme (3 UTF-8 bytes, 2 chars), followed by "a".
        let combined = "e\u{0301}a";
        assert_eq!(grapheme_byte_offset(combined, 0), 0);
        assert_eq!(grapheme_byte_offset(combined, 1), 3);
        assert_eq!(grapheme_byte_offset(combined, 2), 4);
        assert_eq!(grapheme_byte_offset(combined, 99), 4);
        assert_eq!(grapheme_char_offset(combined, 1), 2);

        // "👍🏽" is one grapheme (8 UTF-8 bytes, 2 chars), followed by "!".
        let emoji = "👍🏽!";
        assert_eq!(grapheme_byte_offset(emoji, 0), 0);
        assert_eq!(grapheme_byte_offset(emoji, 1), 8);
        assert_eq!(grapheme_byte_offset(emoji, 2), 9);
        assert_eq!(grapheme_char_offset(emoji, 1), 2);
    }

    #[test]
    fn match_byte_ranges_merges_adjacent_graphemes_and_keeps_multibyte_bounds() {
        assert_eq!(
            match_byte_ranges("e\u{0301}x-mod", &[0, 1, 3]),
            vec![(0, 4), (5, 6)]
        );
        assert_eq!(match_byte_ranges("write", &[]), Vec::new());
    }

    #[test]
    fn transition_spec_matches_macos_normal_and_reduce_motion() {
        assert_eq!(
            transition_spec(false),
            (gtk::RevealerTransitionType::SlideUp, 150)
        );
        assert_eq!(
            transition_spec(true),
            (gtk::RevealerTransitionType::None, 0)
        );
    }

    #[test]
    fn search_no_match_context_is_flagged_as_error() {
        assert!(is_error_context(
            MinibufferMode::SearchForward,
            "no matches in this buffer"
        ));
        assert!(is_error_context(
            MinibufferMode::SearchBackward,
            "no matches"
        ));
        assert!(!is_error_context(MinibufferMode::SearchForward, "1 of 4"));
        assert!(!is_error_context(MinibufferMode::Command, "no matches"));
    }

    #[test]
    fn confirmation_prompt_requires_no_cursor_so_editable_text_prompts_keep_input_bar() {
        let candidate = |label: &[u8]| Candidate {
            match_score: 100,
            label: label.to_vec(),
            description: Vec::new(),
            annotation: Vec::new(),
            match_positions: Vec::new(),
        };
        let mut panel = MinibufferPanel {
            mode: MinibufferMode::TextPrompt,
            cursor_pos: NO_CURSOR,
            prompt: b"Quit Minga? 1 unsaved file".to_vec(),
            input: Vec::new(),
            context: Vec::new(),
            selected_index: 0,
            total_candidates: 2,
            generation: 1,
            candidates: vec![candidate(b"Save all and quit"), candidate(b"Cancel")],
            candidate_ids: vec![b"Save all and quit".to_vec(), b"Cancel".to_vec()],
        };
        assert!(is_confirmation_prompt(&panel));

        // Editable :text and :review_value prompts carry a real cursor index.
        panel.cursor_pos = 0;
        assert!(!is_confirmation_prompt(&panel));
        panel.cursor_pos = 4;
        assert!(!is_confirmation_prompt(&panel));

        // New-task prompts stay on the new-task layout even without a cursor.
        panel.cursor_pos = NO_CURSOR;
        panel.candidate_ids = vec![b"Start".to_vec(), b"Cancel".to_vec()];
        assert!(!is_confirmation_prompt(&panel));
    }

    #[test]
    fn candidate_label_attrs_respect_selection_and_backdrop() {
        let focus = Rgb(0x8C, 0xAA, 0xEE);
        let text = Rgb(0xC6, 0xD0, 0xF5);
        let muted = Rgb(0x73, 0x79, 0x94);
        let label = "write-quit";
        let ranges = match_byte_ranges(label, &[0, 5]);
        assert_eq!(ranges, vec![(0, 1), (5, 6)]);

        let attr_colors = |attrs: &pango::AttrList| -> Vec<(u32, u32, pango::Color)> {
            let mut out = Vec::new();
            for slice in attrs.iterator() {
                for attr in slice {
                    if let Some(color) = attr.downcast_ref::<pango::AttrColor>() {
                        out.push((attr.start_index(), attr.end_index(), color.color()));
                    }
                }
            }
            out
        };
        let attr_alphas = |attrs: &pango::AttrList| -> Vec<(u32, u32, u16)> {
            let mut out = Vec::new();
            for slice in attrs.iterator() {
                for attr in slice {
                    if attr.type_() == pango::AttrType::ForegroundAlpha
                        && let Some(alpha) = attr.downcast_ref::<pango::AttrInt>()
                    {
                        out.push((attr.start_index(), attr.end_index(), alpha.value() as u16));
                    }
                }
            }
            out
        };

        // Focused, unselected: matches get focus colour, no unmatched alpha dim.
        let unfocused_attrs = candidate_label_attrs(
            label.len() as u32,
            &ranges,
            false,
            false,
            (focus, text, muted),
        )
        .expect("attrs");
        assert!(attr_alphas(&unfocused_attrs).is_empty());
        let colors = attr_colors(&unfocused_attrs);
        assert_eq!(colors.len(), 2);
        assert_eq!(colors[0].2.red(), u16::from(focus.0) * 257);

        // Focused, selected: unmatched slices dimmed (~82%), matches get text colour.
        let selected_attrs = candidate_label_attrs(
            label.len() as u32,
            &ranges,
            true,
            false,
            (focus, text, muted),
        )
        .expect("attrs");
        let alphas = attr_alphas(&selected_attrs);
        assert_eq!(
            alphas,
            vec![
                (1, 5, SELECTED_UNMATCHED_ALPHA),
                (6, 10, SELECTED_UNMATCHED_ALPHA)
            ]
        );
        let sel_colors = attr_colors(&selected_attrs);
        assert_eq!(sel_colors[0].2.red(), u16::from(text.0) * 257);

        // Backdrop (both selected and unselected): match highlights use muted colour.
        let backdrop_unselected = candidate_label_attrs(
            label.len() as u32,
            &ranges,
            false,
            true,
            (focus, text, muted),
        )
        .expect("attrs");
        assert_eq!(
            attr_colors(&backdrop_unselected)[0].2.red(),
            u16::from(muted.0) * 257
        );
        let backdrop_selected = candidate_label_attrs(
            label.len() as u32,
            &ranges,
            true,
            true,
            (focus, text, muted),
        )
        .expect("attrs");
        assert_eq!(
            attr_colors(&backdrop_selected)[0].2.red(),
            u16::from(muted.0) * 257
        );
    }
}
