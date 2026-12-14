//! Conversation transcript view: speaker turn boxes, incremental message updates,
//! live/folded thinking blocks, `UserSentNow`, follow-output gating, and smooth scroll-to-bottom
//! (`AgentChatView.swift`, `TranscriptFollow.swift`).

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::sync::Arc;

use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk::{cairo, gdk, glib, graphene, gsk};
use gtk4 as gtk;
use minga_model::conversation::HeldTranscript;
use minga_model::design_tokens::SpineState;
use minga_wire::generated::messages::{GuiSubagentPeek, SubagentPeekStep};
use minga_wire::hand::agent_conversation::{
    ApprovalCard, MessageBody, SystemLevel, TranscriptMessage, Usage,
};
use minga_wire::outbound::{GuiAction, SubagentPeekAction};

use super::markdown;
use super::pane_label::{MARK_SIZE_PX, build_state_mark};
use super::tool_card::{
    ToolGroupView, build_chevron, classify_groupable, extract_tool_parts, group_sentence,
    render_approval_fallback, render_tool_card, render_tool_group, total_duration_ms,
};
use crate::editor::columns::checked_text;
use crate::style::{self, metrics};
use crate::surface::IntentSink;

/// Distance from the bottom within which the transcript still counts as following (`TranscriptFollow.bottomSlack`).
pub const BOTTOM_SLACK: f64 = 50.0;
/// Minimum upward move that pauses auto-follow (`TranscriptFollow.scrollEpsilon`).
pub const SCROLL_EPSILON: f64 = 1.0;
/// Follow-output pill fade duration (`AgentChatView.swift:323`).
pub const PILL_FADE_MS: u32 = 200;
/// Scroll-to-bottom ease-out duration (`AgentChatView.swift:794`).
pub const SCROLL_DURATION_US: i64 = 150_000;
/// How many of its newest lines live thinking displays (`AgentChatView.liveThinkingLines`).
pub const LIVE_THINKING_LINES: usize = 3;

/// Hook allowing Wave 4A-3 (`approval_card.rs`) to replace the fallback inline approval card
/// without touching `transcript.rs`.
pub type ApprovalCardHook = Rc<dyn Fn(u32, &ApprovalCard, bool, &IntentSink) -> gtk::Widget>;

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
}

/// One display entry inside a turn box.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DisplayItem {
    Single {
        msg: Arc<TranscriptMessage>,
        is_last: bool,
    },
    ToolGroup {
        id: u32,
        calls: Vec<Arc<TranscriptMessage>>,
        sentence: String,
        total_duration_ms: u32,
    },
}

/// One visual speaker box containing either a `User` message or a contiguous run of `Minga` messages.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TurnGroup {
    pub speaker: Speaker,
    pub top_gap: i32,
    pub items: Vec<DisplayItem>,
}

type IndexedMessage = (usize, Arc<TranscriptMessage>);
type RawTurn = (Speaker, Vec<IndexedMessage>);

/// Groups resident messages into speaker turn boxes and collapses runs of 2+ consecutive
/// finished read/search/list calls into `DisplayItem::ToolGroup`.
pub fn build_turns<'a>(
    messages: impl IntoIterator<Item = &'a Arc<TranscriptMessage>>,
) -> Vec<TurnGroup> {
    let entries: Vec<&Arc<TranscriptMessage>> = messages.into_iter().collect();
    let total = entries.len();
    if total == 0 {
        return Vec::new();
    }

    let mut raw_turns: Vec<RawTurn> = Vec::new();
    for (idx, msg) in entries.into_iter().enumerate() {
        let speaker = match &msg.body {
            MessageBody::User { .. } => Speaker::You,
            _ => Speaker::Minga,
        };
        if speaker == Speaker::Minga
            && let Some((Speaker::Minga, items)) = raw_turns.last_mut()
        {
            items.push((idx, Arc::clone(msg)));
        } else {
            raw_turns.push((speaker, vec![(idx, Arc::clone(msg))]));
        }
    }

    let mut turns = Vec::with_capacity(raw_turns.len());
    let mut prev_speaker: Option<Speaker> = None;

    for (speaker, entries) in raw_turns {
        let top_gap = match (prev_speaker, speaker) {
            (None, _) => 0,
            (Some(Speaker::Minga), Speaker::You) => metrics::spacing::SECTION as i32,
            _ => metrics::spacing::MD as i32,
        };
        prev_speaker = Some(speaker);

        let items = group_consecutive_reads(entries, total);
        turns.push(TurnGroup {
            speaker,
            top_gap,
            items,
        });
    }

    turns
}

fn group_consecutive_reads(
    entries: Vec<(usize, Arc<TranscriptMessage>)>,
    total_messages: usize,
) -> Vec<DisplayItem> {
    let mut out = Vec::new();
    let mut run: Vec<(usize, Arc<TranscriptMessage>)> = Vec::new();

    let flush_run = |run: &mut Vec<(usize, Arc<TranscriptMessage>)>, out: &mut Vec<DisplayItem>| {
        if run.is_empty() {
            return;
        }
        if run.len() >= 2 {
            let id = run[0].1.id;
            let calls: Vec<Arc<TranscriptMessage>> = run.drain(..).map(|(_, msg)| msg).collect();
            let sentence = group_sentence(&calls);
            let total_ms = total_duration_ms(&calls);
            out.push(DisplayItem::ToolGroup {
                id,
                calls,
                sentence,
                total_duration_ms: total_ms,
            });
        } else if let Some((idx, msg)) = run.pop() {
            out.push(DisplayItem::Single {
                msg,
                is_last: idx + 1 == total_messages,
            });
        }
    };

    for (idx, msg) in entries {
        if classify_groupable(&msg).is_some() {
            run.push((idx, msg));
        } else {
            flush_run(&mut run, &mut out);
            out.push(DisplayItem::Single {
                msg,
                is_last: idx + 1 == total_messages,
            });
        }
    }
    flush_run(&mut run, &mut out);
    out
}

#[derive(Clone, PartialEq, Eq)]
struct ItemSnapshot {
    item: DisplayItem,
    live_thinking: bool,
    expanded_group: bool,
    actions_enabled: bool,
    peek_step: Option<(u16, SubagentPeekStep)>,
}

impl ItemSnapshot {
    fn same_content(&self, other: &ItemSnapshot) -> bool {
        if self.live_thinking != other.live_thinking
            || self.expanded_group != other.expanded_group
            || self.actions_enabled != other.actions_enabled
            || self.peek_step != other.peek_step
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
                DisplayItem::ToolGroup {
                    id: ia,
                    calls: ca,
                    sentence: sa,
                    total_duration_ms: da,
                },
                DisplayItem::ToolGroup {
                    id: ib,
                    calls: cb,
                    sentence: sb,
                    total_duration_ms: db,
                },
            ) => {
                ia == ib
                    && sa == sb
                    && da == db
                    && ca.len() == cb.len()
                    && ca
                        .iter()
                        .zip(cb.iter())
                        .all(|(a, b)| Arc::ptr_eq(a, b) || a == b)
            }
            _ => false,
        }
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

struct RenderedItem {
    snapshot: ItemSnapshot,
    widget: gtk::Widget,
}

struct RenderedTurn {
    speaker: Speaker,
    top_gap: i32,
    wrapper: TurnBox,
    container: gtk::Box,
    header_widget: gtk::Widget,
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

struct PeekStepsState {
    window_id: u16,
    steps: Vec<SubagentPeekStep>,
    by_entry_id: HashMap<u32, SubagentPeekStep>,
}

/// Scrollable transcript surface with turn boxes, incremental patching, and Follow output pill.
pub struct TranscriptView {
    root: gtk::Overlay,
    scroller: gtk::ScrolledWindow,
    list_box: gtk::Box,
    earlier_btn: gtk::Button,
    follow_pill: gtk::Button,
    sink: IntentSink,
    last_transcript: RefCell<Option<HeldTranscript>>,
    last_turn_active: Cell<bool>,
    last_actions_enabled: Cell<bool>,
    rendered_turns: RefCell<Vec<RenderedTurn>>,
    expanded_groups: Rc<RefCell<HashSet<u32>>>,
    approval_hook: RefCell<Option<ApprovalCardHook>>,
    peek_steps: RefCell<Option<PeekStepsState>>,
    peek_steps_dirty: Cell<bool>,
    follow: Rc<RefCell<FollowState>>,
    pending_catch_up: Rc<Cell<bool>>,
    pill_hide_timer: Rc<RefCell<Option<glib::SourceId>>>,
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

        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .hexpand(true)
            .vexpand(true)
            .child(&list_box)
            .build();
        root.set_child(Some(&scroller));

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

        let view = Rc::new(TranscriptView {
            root,
            scroller,
            list_box,
            earlier_btn,
            follow_pill,
            sink,
            last_transcript: RefCell::new(None),
            last_turn_active: Cell::new(false),
            last_actions_enabled: Cell::new(true),
            rendered_turns: RefCell::new(Vec::new()),
            expanded_groups: Rc::new(RefCell::new(HashSet::new())),
            approval_hook: RefCell::new(None),
            peek_steps: RefCell::new(None),
            peek_steps_dirty: Cell::new(false),
            follow: Rc::new(RefCell::new(FollowState {
                following: true,
                last_geometry: None,
                turn_active: false,
                row_count: 0,
                programmatic_scroll: false,
                scroll_anim_tick: None,
            })),
            pending_catch_up: Rc::new(Cell::new(false)),
            pill_hide_timer: Rc::new(RefCell::new(None)),
        });

        view.connect_follow_signals();
        view
    }

    pub fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    pub fn set_approval_hook(&self, hook: ApprovalCardHook) {
        *self.approval_hook.borrow_mut() = Some(hook);
    }

    /// Configures this transcript for embedding inside a compact pane such as Subagent Peek.
    pub fn set_compact(&self, compact: bool) {
        if compact {
            self.list_box.set_valign(gtk::Align::Start);
            self.list_box
                .remove_css_class("minga-agent-transcript-list");
            self.list_box
                .add_css_class("minga-agent-transcript-embedded");
        } else {
            self.list_box.set_valign(gtk::Align::End);
            self.list_box
                .remove_css_class("minga-agent-transcript-embedded");
            self.list_box.add_css_class("minga-agent-transcript-list");
        }
    }

    /// Updates `Started` step offers from the active `GuiSubagentPeek`.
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

    pub fn is_following(&self) -> bool {
        self.follow.borrow().following
    }

    pub fn follow_pill_visible(&self) -> bool {
        self.follow_pill.is_visible() && !self.follow.borrow().following
    }

    pub fn scroll_adjustment(&self) -> gtk::Adjustment {
        self.scroller.vadjustment()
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
                }
            }
        }
        decision
    }

    pub fn resume_follow(self: &Rc<Self>) {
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
            self.sink.action(GuiAction::ChatReturnedToBottom);
        } else {
            self.sink.action(GuiAction::ChatScrolledAwayFromBottom);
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
        actions_enabled: bool,
    ) {
        let epoch_changed = self
            .last_transcript
            .borrow()
            .as_ref()
            .is_some_and(|prev| prev.epoch() != transcript.epoch());

        if epoch_changed {
            self.expanded_groups.borrow_mut().clear();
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

        let same = !epoch_changed
            && !self.peek_steps_dirty.get()
            && self.last_turn_active.get() == turn_active
            && self.last_actions_enabled.get() == actions_enabled
            && self
                .last_transcript
                .borrow()
                .as_ref()
                .is_some_and(|prev| prev == transcript);
        if same {
            return;
        }
        self.peek_steps_dirty.set(false);

        let prev_count = self
            .last_transcript
            .borrow()
            .as_ref()
            .map_or(0, |t| t.messages().len());
        let new_count = transcript.messages().len();
        *self.last_transcript.borrow_mut() = Some(transcript.clone());
        self.last_turn_active.set(turn_active);
        self.last_actions_enabled.set(actions_enabled);

        {
            let mut state = self.follow.borrow_mut();
            state.turn_active = turn_active;
            state.row_count = new_count;
        }

        self.earlier_btn
            .set_visible(transcript.truncated() && actions_enabled);

        self.reconcile_turns(transcript, turn_active, actions_enabled);

        if self.is_following() && (new_count > prev_count || turn_active || epoch_changed) {
            self.schedule_scroll_to_bottom();
        }
    }

    fn reconcile_turns(
        self: &Rc<Self>,
        transcript: &HeldTranscript,
        turn_active: bool,
        actions_enabled: bool,
    ) {
        let turns = build_turns(transcript.messages());
        let expanded = self.expanded_groups.borrow().clone();
        let peek_steps = self.peek_steps.borrow();
        let mut rendered = self.rendered_turns.borrow_mut();

        let make_snapshot = |item: DisplayItem| -> ItemSnapshot {
            let live_thinking = matches!(
                &item,
                DisplayItem::Single { msg, is_last: true }
                    if turn_active && matches!(msg.body, MessageBody::Thinking { collapsed: false, .. })
            );
            let expanded_group = match &item {
                DisplayItem::ToolGroup { id, .. } => expanded.contains(id),
                DisplayItem::Single { .. } => false,
            };
            let peek_step = match (&item, peek_steps.as_ref()) {
                (DisplayItem::Single { msg, .. }, Some(state)) => state
                    .by_entry_id
                    .get(&msg.id)
                    .map(|step| (state.window_id, step.clone())),
                _ => None,
            };
            ItemSnapshot {
                item,
                live_thinking,
                expanded_group,
                actions_enabled,
                peek_step,
            }
        };

        let new_snapshots: Vec<(Speaker, i32, Vec<ItemSnapshot>)> = turns
            .into_iter()
            .map(|t| {
                let snaps = t.items.into_iter().map(make_snapshot).collect();
                (t.speaker, t.top_gap, snaps)
            })
            .collect();

        // Find longest unchanged prefix of turns.
        let mut prefix_turns = 0usize;
        while prefix_turns < rendered.len() && prefix_turns < new_snapshots.len() {
            let old_turn = &rendered[prefix_turns];
            let (new_speaker, new_gap, new_items) = &new_snapshots[prefix_turns];
            let matches = old_turn.speaker == *new_speaker
                && old_turn.top_gap == *new_gap
                && old_turn.items.len() == new_items.len()
                && old_turn
                    .items
                    .iter()
                    .zip(new_items.iter())
                    .all(|(old_i, new_i)| old_i.snapshot.same_content(new_i));
            if !matches {
                break;
            }
            prefix_turns += 1;
        }

        // Drop turns past `new_snapshots.len()`.
        while rendered.len() > new_snapshots.len() {
            if let Some(removed) = rendered.pop() {
                self.list_box.remove(&removed.wrapper);
            }
        }

        // Update or replace turns from `prefix_turns` onwards.
        for (turn_idx, (speaker, top_gap, new_items)) in
            new_snapshots.into_iter().enumerate().skip(prefix_turns)
        {
            if turn_idx < rendered.len()
                && rendered[turn_idx].speaker == speaker
                && rendered[turn_idx].top_gap == top_gap
            {
                let turn = &mut rendered[turn_idx];
                self.reconcile_turn_items(turn, new_items);
            } else {
                // Remove old turn from `turn_idx` onwards if speaker/gap changed.
                while rendered.len() > turn_idx {
                    if let Some(removed) = rendered.pop() {
                        self.list_box.remove(&removed.wrapper);
                    }
                }
                let turn = self.build_turn_widget(speaker, top_gap, new_items);
                self.list_box.append(&turn.wrapper);
                rendered.push(turn);
            }
        }
    }

    fn reconcile_turn_items(
        self: &Rc<Self>,
        turn: &mut RenderedTurn,
        new_items: Vec<ItemSnapshot>,
    ) {
        let mut prefix = 0usize;
        while prefix < turn.items.len() && prefix < new_items.len() {
            if !turn.items[prefix].snapshot.same_content(&new_items[prefix]) {
                break;
            }
            prefix += 1;
        }

        while turn.items.len() > new_items.len() {
            if let Some(removed) = turn.items.pop() {
                turn.container.remove(&removed.widget);
            }
        }

        for (idx, snap) in new_items.into_iter().enumerate().skip(prefix) {
            let new_widget = self.build_item_widget(&snap);
            if idx < turn.items.len() {
                let anchor: gtk::Widget = if idx == 0 {
                    turn.header_widget.clone()
                } else {
                    turn.items[idx - 1].widget.clone()
                };
                new_widget.insert_after(&turn.container, Some(&anchor));
                turn.container.remove(&turn.items[idx].widget);
                turn.items[idx] = RenderedItem {
                    snapshot: snap,
                    widget: new_widget,
                };
            } else {
                turn.container.append(&new_widget);
                turn.items.push(RenderedItem {
                    snapshot: snap,
                    widget: new_widget,
                });
            }
        }
    }

    fn build_turn_widget(
        self: &Rc<Self>,
        speaker: Speaker,
        top_gap: i32,
        items: Vec<ItemSnapshot>,
    ) -> RenderedTurn {
        let (turn_class, fill_alpha) = match speaker {
            Speaker::You => ("minga-agent-turn-you", 0.08_f32),
            Speaker::Minga => ("minga-agent-turn-minga", 0.035_f32),
        };
        let card_radius = (metrics::spacing::MD + metrics::spacing::HAIRLINE) as f32;
        let edge_width = (metrics::spacing::PIXEL * 3) as f32;
        let wrapper = TurnBox::new(card_radius, fill_alpha, edge_width, turn_class);
        wrapper.set_margin_top(top_gap);

        let container = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing((metrics::spacing::XS + metrics::spacing::PIXEL) as i32)
            .hexpand(true)
            .css_classes(["minga-agent-turn-content"])
            .build();
        wrapper.set_child(&container);

        let speaker_lbl = gtk::Label::builder()
            .label(match speaker {
                Speaker::You => "You",
                Speaker::Minga => "Minga",
            })
            .xalign(0.0)
            .css_classes([match speaker {
                Speaker::You => "minga-agent-speaker-you",
                Speaker::Minga => "minga-agent-speaker-minga",
            }])
            .build();
        speaker_lbl.update_property(&[gtk::accessible::Property::Label(match speaker {
            Speaker::You => "You",
            Speaker::Minga => "Minga",
        })]);
        let header_widget: gtk::Widget = speaker_lbl.upcast();
        container.append(&header_widget);

        let mut rendered_items = Vec::with_capacity(items.len());
        for snap in items {
            let widget = self.build_item_widget(&snap);
            container.append(&widget);
            rendered_items.push(RenderedItem {
                snapshot: snap,
                widget,
            });
        }

        RenderedTurn {
            speaker,
            top_gap,
            wrapper,
            container,
            header_widget,
            items: rendered_items,
        }
    }

    fn build_item_widget(self: &Rc<Self>, snap: &ItemSnapshot) -> gtk::Widget {
        match &snap.item {
            DisplayItem::ToolGroup {
                id,
                calls,
                sentence,
                total_duration_ms,
            } => {
                let weak = Rc::downgrade(self);
                let on_toggle: Rc<dyn Fn(u32)> = Rc::new(move |group_id| {
                    if let Some(view) = weak.upgrade() {
                        view.toggle_tool_group(group_id);
                    }
                });
                render_tool_group(
                    &ToolGroupView {
                        group_id: *id,
                        calls,
                        sentence,
                        total_ms: *total_duration_ms,
                        expanded: snap.expanded_group,
                        actions_enabled: snap.actions_enabled,
                    },
                    &self.sink,
                    on_toggle,
                )
                .upcast()
            }
            DisplayItem::Single { msg, .. } => {
                if let Some((window_id, step)) = &snap.peek_step {
                    build_started_step_row(*window_id, step, msg, snap.actions_enabled, &self.sink)
                } else {
                    self.build_message_widget(msg, snap.live_thinking, snap.actions_enabled)
                }
            }
        }
    }

    fn toggle_tool_group(self: &Rc<Self>, group_id: u32) {
        {
            let mut expanded = self.expanded_groups.borrow_mut();
            if !expanded.remove(&group_id) {
                expanded.insert(group_id);
            }
        }
        if let Some(transcript) = self.last_transcript.borrow().clone() {
            self.reconcile_turns(
                &transcript,
                self.last_turn_active.get(),
                self.last_actions_enabled.get(),
            );
        }
    }

    fn build_message_widget(
        &self,
        msg: &TranscriptMessage,
        live_thinking: bool,
        actions_enabled: bool,
    ) -> gtk::Widget {
        match &msg.body {
            MessageBody::User { text } => {
                let s = checked_text(text);
                let lbl = gtk::Label::builder()
                    .label(s.as_ref())
                    .xalign(0.0)
                    .hexpand(true)
                    .wrap(true)
                    .wrap_mode(gtk::pango::WrapMode::WordChar)
                    .selectable(true)
                    .css_classes(["minga-agent-user-text"])
                    .build();
                lbl.update_property(&[gtk::accessible::Property::Label(&format!("You: {s}"))]);
                lbl.upcast()
            }
            MessageBody::UserSentNow { text } => build_sent_now_box(&checked_text(text)).upcast(),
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
            MessageBody::StyledAssistant { lines } => {
                markdown::render_styled_lines(lines, metrics::TypeStep::Title, false, true).upcast()
            }
            MessageBody::AssistantMarkdown { blocks } => {
                markdown::render_markdown_blocks(blocks).upcast()
            }
            MessageBody::Thinking { collapsed, text } => build_thinking_block(
                msg.id,
                &checked_text(text),
                *collapsed,
                live_thinking,
                actions_enabled,
                &self.sink,
            )
            .upcast(),
            MessageBody::ApprovalToolCall(card) => {
                if let Some(hook) = self.approval_hook.borrow().as_ref() {
                    hook(msg.id, card, actions_enabled, &self.sink)
                } else {
                    render_approval_fallback(msg.id, card, actions_enabled, &self.sink).upcast()
                }
            }
            MessageBody::System { level, text } => {
                build_system_message(*level, &checked_text(text)).upcast()
            }
            MessageBody::Usage(usage) => build_usage_row(*usage).upcast(),
            other => {
                if let Some(parts) = extract_tool_parts(other) {
                    render_tool_card(msg.id, &parts, actions_enabled, &self.sink).upcast()
                } else {
                    gtk::Box::new(gtk::Orientation::Vertical, 0).upcast()
                }
            }
        }
    }

    pub fn clear(&self) {
        *self.last_transcript.borrow_mut() = None;
        self.expanded_groups.borrow_mut().clear();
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
}

fn build_sent_now_box(text: &str) -> TurnBox {
    let wrapper = TurnBox::new(
        metrics::radius::MD as f32,
        0.08,
        (metrics::spacing::PIXEL * 3) as f32,
        "minga-agent-sent-now",
    );
    wrapper.set_margin_top(metrics::spacing::XS as i32);
    wrapper.set_margin_bottom(metrics::spacing::XS as i32);

    let box_root = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::XS as i32)
        .hexpand(true)
        .css_classes(["minga-agent-sent-now-content"])
        .build();
    wrapper.set_child(&box_root);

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

    let body = gtk::Label::builder()
        .label(text)
        .xalign(0.0)
        .hexpand(true)
        .wrap(true)
        .wrap_mode(gtk::pango::WrapMode::WordChar)
        .selectable(true)
        .css_classes(["minga-agent-user-text"])
        .build();
    box_root.append(&body);

    wrapper.update_property(&[gtk::accessible::Property::Label(&format!(
        "You, sent now: {text}"
    ))]);
    wrapper
}

fn build_brain_icon() -> gtk::DrawingArea {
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

fn build_thinking_block(
    message_id: u32,
    text: &str,
    collapsed: bool,
    live: bool,
    actions_enabled: bool,
    sink: &IntentSink,
) -> gtk::Box {
    let vbox = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::XS as i32)
        .hexpand(true)
        .build();

    let row_content = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing((metrics::spacing::MD + metrics::spacing::HAIRLINE) as i32)
        .hexpand(true)
        .build();

    if live {
        row_content.append(&build_state_mark(SpineState::Working, MARK_SIZE_PX));
    } else {
        row_content.append(&build_brain_icon());
    }

    let title_lbl = gtk::Label::builder()
        .label(if live { "Thinking\u{2026}" } else { "Thought" })
        .xalign(0.0)
        .valign(gtk::Align::Center)
        .hexpand(true)
        .build();
    row_content.append(&title_lbl);

    if !live {
        row_content.append(&build_chevron(collapsed));
    }

    let can_toggle = !live && actions_enabled && message_id != 0;
    let btn = gtk::Button::builder()
        .child(&row_content)
        .halign(gtk::Align::Fill)
        .hexpand(true)
        .focus_on_click(false)
        .can_focus(false)
        .sensitive(can_toggle)
        .css_classes(if live {
            vec!["minga-agent-thinking-btn", "minga-agent-thinking-live"]
        } else {
            vec!["minga-agent-thinking-btn"]
        })
        .build();
    if can_toggle {
        btn.set_cursor_from_name(Some("pointer"));
        let sink_t = sink.clone();
        btn.connect_clicked(move |_| {
            sink_t.action(GuiAction::AgentToolToggle { message_id });
        });
    }
    let acc_label = if live {
        "Thinking"
    } else if collapsed {
        "Thought, folded"
    } else {
        "Thought"
    };
    btn.update_property(&[gtk::accessible::Property::Label(acc_label)]);
    vbox.append(&btn);

    if !collapsed && !text.is_empty() {
        let shown = if live {
            last_lines(text, LIVE_THINKING_LINES)
        } else {
            text.to_string()
        };
        if !shown.is_empty() {
            let body_lbl = gtk::Label::builder()
                .label(&shown)
                .xalign(0.0)
                .wrap(true)
                .wrap_mode(gtk::pango::WrapMode::WordChar)
                .selectable(true)
                .css_classes(if live {
                    vec!["minga-agent-thinking-body", "minga-agent-thinking-live"]
                } else {
                    vec!["minga-agent-thinking-body"]
                })
                .build();
            vbox.append(&body_lbl);
        }
    }

    vbox
}

fn build_system_message(level: SystemLevel, text: &str) -> gtk::Box {
    let is_error = level == SystemLevel::Error;
    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::SM as i32)
        .hexpand(true)
        .css_classes([if is_error {
            "minga-agent-system-error"
        } else {
            "minga-agent-system"
        }])
        .build();

    let icon = build_system_icon(is_error);
    icon.set_valign(gtk::Align::Start);
    icon.set_margin_top(2);
    row.append(&icon);

    let lbl = gtk::Label::builder()
        .label(text)
        .xalign(0.0)
        .wrap(true)
        .wrap_mode(gtk::pango::WrapMode::WordChar)
        .selectable(true)
        .hexpand(true)
        .build();
    row.append(&lbl);
    row
}

fn build_usage_row(usage: Usage) -> gtk::Box {
    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::LG as i32)
        .hexpand(true)
        .css_classes(["minga-agent-usage"])
        .build();
    let spacer = gtk::Box::builder().hexpand(true).build();
    row.append(&spacer);

    let in_lbl = gtk::Label::builder()
        .label(format!("\u{2191} {}", usage.input))
        .build();
    in_lbl.update_property(&[gtk::accessible::Property::Label(&format!(
        "{} input tokens",
        usage.input
    ))]);
    row.append(&in_lbl);

    let out_lbl = gtk::Label::builder()
        .label(format!("\u{2193} {}", usage.output))
        .build();
    out_lbl.update_property(&[gtk::accessible::Property::Label(&format!(
        "{} output tokens",
        usage.output
    ))]);
    row.append(&out_lbl);

    if usage.cost_micros > 0 {
        let cost = reported_cost(usage.cost_micros);
        let cost_lbl = gtk::Label::builder().label(&cost).build();
        cost_lbl.update_property(&[gtk::accessible::Property::Label(&format!(
            "Reported cost {cost}"
        ))]);
        row.append(&cost_lbl);
    }

    row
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

fn build_started_step_row(
    window_id: u16,
    step: &SubagentPeekStep,
    msg: &TranscriptMessage,
    actions_enabled: bool,
    sink: &IntentSink,
) -> gtk::Widget {
    let wire_state = extract_tool_parts(&msg.body).map_or(0, |parts| parts.header.state);
    let spine = SpineState::from_wire(wire_state).unwrap_or(SpineState::Working);
    let label_text = checked_text(&step.label);
    let report_text = checked_text(&step.report);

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
    btn_content.append(&build_state_mark(spine, MARK_SIZE_PX));
    let lbl = gtk::Label::builder()
        .label(label_text.as_ref())
        .xalign(0.0)
        .single_line_mode(true)
        .ellipsize(gtk::pango::EllipsizeMode::Middle)
        .css_classes(["minga-text-body"])
        .build();
    btn_content.append(&lbl);

    let btn = gtk::Button::builder()
        .child(&btn_content)
        .focus_on_click(false)
        .can_focus(false)
        .sensitive(actions_enabled)
        .css_classes(["minga-agent-started-btn"])
        .build();
    btn.set_cursor_from_name(Some("pointer"));
    if !label_text.is_empty() {
        btn.set_tooltip_text(Some(label_text.as_ref()));
    }
    let accessible = if report_text.is_empty() {
        format!("{}: {label_text}", spine.token().word)
    } else {
        format!("{}: {label_text}, {report_text}", spine.token().word)
    };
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

    let spacer = gtk::Box::builder().hexpand(true).build();
    row.append(&spacer);

    if !report_text.is_empty() {
        let report_lbl = gtk::Label::builder()
            .label(report_text.as_ref())
            .single_line_mode(true)
            .valign(gtk::Align::Center)
            .css_classes(["minga-text-small", "minga-muted"])
            .build();
        row.append(&report_lbl);
    }

    row.upcast()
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
    fn build_turns_groups_speakers_gaps_and_consecutive_reads() {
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

        let turns = build_turns(model.committed().conversation().transcript().messages());
        assert_eq!(turns.len(), 3);
        assert_eq!(turns[0].speaker, Speaker::You);
        assert_eq!(turns[0].top_gap, 0);
        assert_eq!(turns[1].speaker, Speaker::Minga);
        assert_eq!(turns[1].top_gap, metrics::spacing::MD as i32);
        assert_eq!(turns[1].items.len(), 3); // assistant, ToolGroup(read+grep), bash
        assert!(matches!(
            &turns[1].items[1],
            DisplayItem::ToolGroup { sentence, calls, .. }
                if sentence == "Read 1 file and searched for 1 pattern" && calls.len() == 2
        ));
        assert_eq!(turns[2].speaker, Speaker::You);
        assert_eq!(turns[2].top_gap, metrics::spacing::SECTION as i32);
    }

    #[test]
    fn last_lines_and_reported_cost_match_macos() {
        assert_eq!(last_lines("a\n\nb\nc\nd\n", 3), "b\nc\nd");
        assert_eq!(reported_cost(45000), "$0.045");
        assert_eq!(reported_cost(1_200_000), "$1.20");
    }
}
