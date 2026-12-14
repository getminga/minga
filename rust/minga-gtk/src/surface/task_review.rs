//! Native GTK4 Task Review surface (`gui_task_review`, 0xB6; `macos/Sources/Views/EditorChrome/TaskReviewPaneView.swift`; `TaskReviewPaneState.swift`; `design/boards/V41Review.dc.html`; `docs/design/surfaces.md`, "Review").
//!
//! Renders the BEAM's committed `GuiTaskReview` document paired with its window's committed row store in the exact split cell rectangle, with pinned header & action toolbar (with overflow menu), collapsible file tree, change/hunk selection, inline diff preview, conflict/incomplete and all-decided outcome banners, empty-state actions, BEAM-backed scrolling, fit reporting, Orca accessibility, Reduce Motion, and `:backdrop` dimming.

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::rc::Rc;

use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk::{gdk, glib, graphene, pango};
use gtk4 as gtk;
use minga_model::design_tokens::{ColorRole, SpineState};
use minga_model::window::Window;
use minga_wire::generated::enums::{TaskReviewFieldRole, TaskReviewNodeKind};
use minga_wire::generated::messages::{GuiTaskReview, Rect, TaskReviewField, TaskReviewNode};
use minga_wire::outbound::{GuiAction, TaskReviewCommand, TaskReviewDecision};

use super::agent::pane_label::{MARK_SIZE_PX, build_state_mark};
use super::agent::tool_card::build_chevron;
use super::editor::fit as fit_editor_grid;
use super::{IntentSink, Presented, Surface, SurfaceKind};
use crate::editor::columns::{RowColumns, checked_text};
use crate::editor::source::{EditorSource, SelectionKind};
use crate::editor::{CellMetrics, FontSpec, GridSize};
use crate::shell::source::ModelSource;
use crate::style::{self, Rgb, RoleColors, metrics};

/// Sentinel `selected_line` sent when no change is selected (`TaskReviewEncoder.ex`, `@no_selection`).
pub const NO_SELECTION: u32 = u32::MAX;

/// Logical line numbers at or above this value belong to pinned stationary chrome (`Presentation.ex`, `@chrome_first`).
pub const CHROME_FIRST: u32 = 0xFFFFFFF0;

const FLAG_EXPANDABLE: u8 = 0x01;
const ACTION_DISCLOSE: u8 = 2;
const ACTION_COMMAND: u8 = 3;
const ACTION_REQUIRES_SELECTION: u8 = 4;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SplitEdge {
    None,
    Left,
    Right,
    Both,
}

/// Pure pane pixel projection matching `AgentChatFrame::compute_layout` and macOS `ConversationPaneGeometry.frame`.
pub fn compute_pane_rect(
    placement: Option<&Rect>,
    metrics: CellMetrics,
    grid: GridSize,
    avail_w: i32,
    avail_h: i32,
) -> (i32, i32, i32, i32, SplitEdge) {
    let avail_w = avail_w.max(1);
    let avail_h = avail_h.max(1);
    let Some(r) = placement.filter(|r| r.width > 0 && r.height > 0) else {
        return (0, 0, avail_w, avail_h, SplitEdge::None);
    };
    let x = (f64::from(r.col) * metrics.cell_w).round() as i32;
    let y = (f64::from(r.row) * metrics.pitch).round() as i32;
    let end_col = u32::from(r.col) + u32::from(r.width);
    let end_row = u32::from(r.row) + u32::from(r.height);
    let right = if end_col >= u32::from(grid.cols) {
        avail_w
    } else {
        (f64::from(end_col) * metrics.cell_w).round() as i32
    };
    let bottom = if end_row >= u32::from(grid.rows) {
        avail_h
    } else {
        (f64::from(end_row) * metrics.pitch).round() as i32
    };
    let w = (right.min(avail_w) - x).max(1);
    let h = (bottom.min(avail_h) - y).max(1);
    let has_left = r.col > 0;
    let has_right = end_col < u32::from(grid.cols);
    let edge = match (has_left, has_right) {
        (true, true) => SplitEdge::Both,
        (true, false) => SplitEdge::Left,
        (false, true) => SplitEdge::Right,
        (false, false) => SplitEdge::None,
    };
    (x, y, w, h, edge)
}

/// Computes `(columns, rows)` fit matching macOS `TaskReviewFit` (`TaskReviewPaneState.swift:159-169`).
pub fn compute_fit(width: i32, height: i32, header_rows: usize, column_width: f64) -> (u16, u16) {
    let pitch = f64::from(metrics::ROW_PITCH);
    let body_height = (f64::from(height) - (header_rows as f64) * pitch).max(0.0);
    let rows = (body_height / pitch)
        .floor()
        .clamp(0.0, f64::from(u16::MAX)) as u16;
    let inset = 2.0 * f64::from(metrics::spacing::LG);
    let cols = ((f64::from(width) - inset).max(0.0) / column_width.max(1.0))
        .floor()
        .clamp(0.0, f64::from(u16::MAX)) as u16;
    (cols, rows)
}

pub fn is_pinned(node: &TaskReviewNode) -> bool {
    node.line >= CHROME_FIRST
        || matches!(
            node.kind,
            TaskReviewNodeKind::Header | TaskReviewNodeKind::Actions
        )
}

pub fn is_expandable(node: &TaskReviewNode) -> bool {
    node.flags & FLAG_EXPANDABLE != 0
}

pub fn is_key_role(role: TaskReviewFieldRole) -> bool {
    matches!(
        role,
        TaskReviewFieldRole::Key
            | TaskReviewFieldRole::PrimaryKey
            | TaskReviewFieldRole::KeepKey
            | TaskReviewFieldRole::RejectKey
    )
}

pub fn is_essential_hint(field: &TaskReviewField) -> bool {
    matches!(
        field.role,
        TaskReviewFieldRole::KeepKey | TaskReviewFieldRole::RejectKey
    ) || field.text == b"="
}

pub fn is_bulk_decision(field: &TaskReviewField) -> bool {
    field.action == ACTION_COMMAND && field.role == TaskReviewFieldRole::Key && field.text == b"Y"
}

pub fn field_available(field: &TaskReviewField, offer: u64, selection_visible: bool) -> bool {
    if field.action == ACTION_REQUIRES_SELECTION {
        offer != 0 && selection_visible
    } else if is_bulk_decision(field) {
        offer != 0
    } else {
        true
    }
}

/// Maps a keyboard character + modifier mask to a `TaskReviewDecision` (`EditorNSView+Keyboard.swift:336-343`).
pub fn review_decision_for_key(codepoint: char, modifiers: u8) -> Option<TaskReviewDecision> {
    if modifiers & !0x01 != 0 {
        return None;
    }
    match codepoint {
        'y' => Some(TaskReviewDecision::Keep),
        'n' => Some(TaskReviewDecision::Reject),
        'Y' => Some(TaskReviewDecision::KeepAll),
        _ => None,
    }
}

fn action_keys(node: &TaskReviewNode) -> Vec<usize> {
    node.fields
        .iter()
        .enumerate()
        .filter_map(|(idx, f)| is_key_role(f.role).then_some(idx))
        .collect()
}

fn action_label_index(node: &TaskReviewNode, key_index: usize) -> Option<usize> {
    node.fields
        .iter()
        .enumerate()
        .skip(key_index + 1)
        .take_while(|(_, f)| !is_key_role(f.role))
        .find_map(|(idx, f)| {
            matches!(
                f.role,
                TaskReviewFieldRole::Action | TaskReviewFieldRole::PrimaryAction
            )
            .then_some(idx)
        })
}

fn is_trailing_file_field(field: &TaskReviewField, node: &TaskReviewNode) -> bool {
    if node.kind != TaskReviewNodeKind::File {
        return false;
    }
    matches!(
        field.role,
        TaskReviewFieldRole::Meta | TaskReviewFieldRole::Addition | TaskReviewFieldRole::Removal
    )
}

fn is_mono_field(field: &TaskReviewField, node: &TaskReviewNode) -> bool {
    matches!(
        field.role,
        TaskReviewFieldRole::File
            | TaskReviewFieldRole::Hunk
            | TaskReviewFieldRole::Position
            | TaskReviewFieldRole::Current
            | TaskReviewFieldRole::Added
            | TaskReviewFieldRole::Removed
            | TaskReviewFieldRole::DiffCode
            | TaskReviewFieldRole::Connector
    ) || is_key_role(field.role)
        || node.kind == TaskReviewNodeKind::Header
}

fn font_step_for(field: &TaskReviewField, node: &TaskReviewNode) -> metrics::TypeStep {
    if node.kind == TaskReviewNodeKind::Outcome && field.role == TaskReviewFieldRole::Done {
        return metrics::TypeStep::Completion;
    }
    if node.kind == TaskReviewNodeKind::EmptyAction
        && matches!(
            field.role,
            TaskReviewFieldRole::Action | TaskReviewFieldRole::PrimaryAction
        )
    {
        return metrics::TypeStep::Body;
    }
    if matches!(
        node.kind,
        TaskReviewNodeKind::Task | TaskReviewNodeKind::Outcome
    ) && field.role == TaskReviewFieldRole::Title
    {
        return metrics::TypeStep::Title;
    }
    if matches!(
        field.role,
        TaskReviewFieldRole::Meta | TaskReviewFieldRole::Action
    ) || node.kind == TaskReviewNodeKind::Summary
    {
        return metrics::TypeStep::Small;
    }
    metrics::TypeStep::Body
}

fn role_class_for(field: &TaskReviewField, node: &TaskReviewNode) -> &'static str {
    if node.kind == TaskReviewNodeKind::File
        && !is_expandable(node)
        && field.role == TaskReviewFieldRole::File
    {
        return "minga-muted";
    }
    match field.role {
        TaskReviewFieldRole::Done | TaskReviewFieldRole::Added | TaskReviewFieldRole::Addition => {
            "minga-role-done"
        }
        TaskReviewFieldRole::KeepKey => "minga-review-keep-key",
        TaskReviewFieldRole::Removed | TaskReviewFieldRole::Removal => "minga-role-failure",
        TaskReviewFieldRole::RejectKey => "minga-review-reject-key",
        TaskReviewFieldRole::Blocked => "minga-review-blocked",
        TaskReviewFieldRole::Key
        | TaskReviewFieldRole::PrimaryKey
        | TaskReviewFieldRole::PrimaryAction => "minga-review-key",
        TaskReviewFieldRole::Action => {
            if node.kind == TaskReviewNodeKind::EmptyAction {
                "minga-review-fg"
            } else {
                "minga-muted"
            }
        }
        TaskReviewFieldRole::Meta
        | TaskReviewFieldRole::Connector
        | TaskReviewFieldRole::Position => "minga-muted",
        TaskReviewFieldRole::Section => "minga-review-section",
        TaskReviewFieldRole::Title => "minga-review-title",
        TaskReviewFieldRole::State => match SpineState::from_wire(field.state) {
            Some(SpineState::Working) => "minga-role-minga",
            Some(SpineState::NeedsYou) => "minga-role-needs_you",
            Some(SpineState::Waiting | SpineState::Stopped) => "minga-role-waiting",
            Some(SpineState::Failed) => "minga-role-failure",
            Some(SpineState::Done) => "minga-role-done",
            None => "minga-muted",
        },
        _ => "minga-review-fg",
    }
}

/// One resolved body row paired with its logical line text and viewport row index.
#[derive(Clone, Debug)]
struct BodyRow<'a> {
    node: &'a TaskReviewNode,
    logical_text: String,
    viewport_row: usize,
}

type AllocCallback = Box<dyn Fn(i32, i32)>;

mod frame_imp {
    use super::*;

    #[derive(Default)]
    pub struct TaskReviewFrame {
        pub(super) pane_box: RefCell<Option<gtk::Widget>>,
        pub(super) placement: RefCell<Option<Rect>>,
        pub(super) pane_metrics: RefCell<Option<(CellMetrics, Option<GridSize>)>>,
        pub(super) last_alloc: Cell<(i32, i32)>,
        pub(super) on_alloc: RefCell<Option<AllocCallback>>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for TaskReviewFrame {
        const NAME: &'static str = "MingaTaskReviewFrame";
        type Type = super::TaskReviewFrame;
        type ParentType = gtk::Widget;

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-task-review-frame");
        }
    }

    impl ObjectImpl for TaskReviewFrame {
        fn dispose(&self) {
            while let Some(child) = self.obj().first_child() {
                child.unparent();
            }
        }
    }

    impl WidgetImpl for TaskReviewFrame {
        fn request_mode(&self) -> gtk::SizeRequestMode {
            gtk::SizeRequestMode::ConstantSize
        }

        fn measure(&self, _orientation: gtk::Orientation, _for_size: i32) -> (i32, i32, i32, i32) {
            (0, 0, -1, -1)
        }

        fn contains(&self, x: f64, y: f64) -> bool {
            let Some(pane) = self.pane_box.borrow().clone() else {
                return false;
            };
            if !pane.is_visible() {
                return false;
            }
            pane.compute_bounds(&*self.obj()).is_some_and(|bounds| {
                bounds.contains_point(&graphene::Point::new(x as f32, y as f32))
            })
        }

        fn size_allocate(&self, width: i32, height: i32, _baseline: i32) {
            let obj = self.obj();
            let (metrics, grid_opt) = match *self.pane_metrics.borrow() {
                Some((m, g)) => (m, g),
                None => (
                    CellMetrics::measure(&obj.pango_context(), &FontSpec::default()),
                    None,
                ),
            };
            let grid = grid_opt
                .unwrap_or_else(|| fit_editor_grid(f64::from(width), f64::from(height), &metrics));

            let placement = self.placement.borrow().clone();
            let (bx, by, bw, bh, edge) =
                compute_pane_rect(placement.as_ref(), metrics, grid, width, height);

            if let Some(pane) = self.pane_box.borrow().as_ref() {
                match edge {
                    SplitEdge::Left => {
                        pane.add_css_class("minga-review-split-right");
                        pane.remove_css_class("minga-review-split-left");
                    }
                    SplitEdge::Right => {
                        pane.add_css_class("minga-review-split-left");
                        pane.remove_css_class("minga-review-split-right");
                    }
                    SplitEdge::Both => {
                        pane.add_css_class("minga-review-split-left");
                        pane.add_css_class("minga-review-split-right");
                    }
                    SplitEdge::None => {
                        pane.remove_css_class("minga-review-split-left");
                        pane.remove_css_class("minga-review-split-right");
                    }
                }
                let _ = pane.measure(gtk::Orientation::Horizontal, -1);
                let _ = pane.measure(gtk::Orientation::Vertical, bw);
                pane.size_allocate(&gtk::Allocation::new(bx, by, bw, bh), -1);
            }

            if self.last_alloc.get() != (bw, bh) {
                self.last_alloc.set((bw, bh));
                if let Some(cb) = self.on_alloc.borrow().as_ref() {
                    cb(bw, bh);
                }
            }
        }
    }
}

glib::wrapper! {
    pub struct TaskReviewFrame(ObjectSubclass<frame_imp::TaskReviewFrame>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl TaskReviewFrame {
    pub fn new(pane_box: &gtk::Widget) -> TaskReviewFrame {
        let obj: TaskReviewFrame = glib::Object::new();
        pane_box.set_parent(&obj);
        *obj.imp().pane_box.borrow_mut() = Some(pane_box.clone());
        obj
    }

    pub fn set_placement(&self, placement: Option<Rect>) {
        let imp = self.imp();
        if *imp.placement.borrow() != placement {
            *imp.placement.borrow_mut() = placement;
            self.queue_allocate();
        }
    }

    pub fn set_pane_metrics(&self, metrics: CellMetrics, grid: Option<GridSize>) {
        let imp = self.imp();
        if *imp.pane_metrics.borrow() != Some((metrics, grid)) {
            *imp.pane_metrics.borrow_mut() = Some((metrics, grid));
            self.queue_allocate();
        }
    }

    pub fn allocated_size(&self) -> (i32, i32) {
        self.imp().last_alloc.get()
    }

    pub fn connect_alloc(&self, cb: impl Fn(i32, i32) + 'static) {
        *self.imp().on_alloc.borrow_mut() = Some(Box::new(cb));
    }
}

#[derive(Default)]
struct ViewState {
    review: Option<GuiTaskReview>,
    focused: bool,
    selection_visible: bool,
    has_bulk_decision: bool,
    has_empty_action: bool,
    last_fit_sent: Option<(u64, u16, u16)>,
    header_rows: usize,
    column_width: f64,
    roles: RoleColors,
    scroll_remainder: f64,
}

/// Native GTK4 Task Review surface (`SurfaceKind::TaskReview`).
pub struct TaskReviewSurface {
    frame: TaskReviewFrame,
    pane_box: gtk::Box,
    focus_bar: gtk::Box,
    header_box: gtk::Box,
    body_box: gtk::Box,
    sink: IntentSink,
    state: Rc<RefCell<ViewState>>,
    motion_watch: Cell<Option<glib::SignalHandlerId>>,
}

impl Drop for TaskReviewSurface {
    fn drop(&mut self) {
        if let Some(id) = self.motion_watch.take()
            && let Some(settings) = gtk::Settings::default()
        {
            settings.disconnect(id);
        }
    }
}

impl TaskReviewSurface {
    pub fn new(sink: IntentSink) -> TaskReviewSurface {
        let pane_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .vexpand(true)
            .focusable(true)
            .accessible_role(gtk::AccessibleRole::Group)
            .css_classes(["minga-task-review"])
            .build();
        pane_box.update_property(&[gtk::accessible::Property::Label("Review")]);

        if style::motion::reduce_motion() {
            pane_box.add_css_class("minga-review-instant");
        }
        let pane_weak = pane_box.downgrade();
        let motion_watch = style::motion::watch_reduce_motion(move |reduced| {
            if let Some(pane) = pane_weak.upgrade() {
                if reduced {
                    pane.add_css_class("minga-review-instant");
                } else {
                    pane.remove_css_class("minga-review-instant");
                }
            }
        });

        let focus_bar = gtk::Box::builder()
            .hexpand(true)
            .css_classes(["minga-review-focus-bar"])
            .build();

        let header_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .css_classes(["minga-review-header"])
            .build();

        let body_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .vexpand(true)
            .css_classes(["minga-review-body"])
            .build();
        body_box.set_overflow(gtk::Overflow::Hidden);

        pane_box.append(&header_box);
        pane_box.append(&focus_bar);
        pane_box.append(&body_box);

        let frame = TaskReviewFrame::new(&pane_box.clone().upcast());
        frame.set_visible(false);
        frame.set_can_target(false);

        let state = Rc::new(RefCell::new(ViewState {
            column_width: CellMetrics::measure(&pane_box.pango_context(), &FontSpec::default())
                .cell_w,
            roles: RoleColors::default(),
            ..ViewState::default()
        }));

        // Wheel scroll forwarding (`ReviewWheelCapture` in `TaskReviewPaneView.swift:449-475`).
        let scroll = gtk::EventControllerScroll::new(gtk::EventControllerScrollFlags::VERTICAL);
        let state_scroll = Rc::clone(&state);
        let sink_scroll = sink.clone();
        scroll.connect_scroll(move |_, _dx, dy| {
            let (window_id, rows) = {
                let mut st = state_scroll.borrow_mut();
                let Some(window_id) = st
                    .review
                    .as_ref()
                    .filter(|r| r.generation != 0)
                    .map(|r| r.window_id)
                else {
                    return glib::Propagation::Proceed;
                };
                let delta = dy * 3.0;
                st.scroll_remainder += delta;
                let whole = st.scroll_remainder.trunc() as i16;
                if whole != 0 {
                    st.scroll_remainder -= f64::from(whole);
                }
                (window_id, whole)
            };
            if rows != 0 {
                sink_scroll.scroll(window_id, rows);
            }
            glib::Propagation::Stop
        });
        body_box.add_controller(scroll);

        // Standalone keyboard handler for tests or direct widget focus; in the full Shell, `app.rs` routes keys in Capture phase first.
        let key_ctrl = gtk::EventControllerKey::new();
        let state_key = Rc::clone(&state);
        let sink_key = sink.clone();
        key_ctrl.connect_key_pressed(move |_, keyval, _, modifiers| {
            let Some(ch) = keyval.to_unicode() else {
                return glib::Propagation::Proceed;
            };
            let mods = if modifiers.contains(gdk::ModifierType::SHIFT_MASK) {
                0x01
            } else {
                0
            } | if modifiers.contains(gdk::ModifierType::CONTROL_MASK) {
                0x02
            } else {
                0
            } | if modifiers.contains(gdk::ModifierType::ALT_MASK) {
                0x04
            } else {
                0
            };
            if handle_decision_key(&state_key.borrow(), &sink_key, ch, mods) {
                glib::Propagation::Stop
            } else {
                glib::Propagation::Proceed
            }
        });
        pane_box.add_controller(key_ctrl);

        // Fit emission when allocated dimensions change (`TaskReviewPaneView.swift:89-94`).
        let state_alloc = Rc::clone(&state);
        let sink_alloc = sink.clone();
        frame.connect_alloc(move |w, h| {
            emit_fit_if_needed(&state_alloc, &sink_alloc, w, h);
        });

        TaskReviewSurface {
            frame,
            pane_box,
            focus_bar,
            header_box,
            body_box,
            sink,
            state,
            motion_watch: Cell::new(motion_watch),
        }
    }

    pub fn set_pane_metrics(&self, metrics: CellMetrics, grid: Option<GridSize>) {
        self.state.borrow_mut().column_width = metrics.cell_w;
        self.frame.set_pane_metrics(metrics, grid);
    }

    pub fn set_font(&self, font: FontSpec) {
        let metrics = CellMetrics::measure(&self.pane_box.pango_context(), &font);
        self.state.borrow_mut().column_width = metrics.cell_w;
    }

    pub fn set_theme(&self, roles: RoleColors) {
        self.state.borrow_mut().roles = roles;
    }

    pub fn is_open(&self) -> bool {
        self.frame.is_visible()
    }

    pub fn pane_widget(&self) -> &gtk::Box {
        &self.pane_box
    }

    pub fn header_widget(&self) -> &gtk::Box {
        &self.header_box
    }

    pub fn body_widget(&self) -> &gtk::Box {
        &self.body_box
    }

    pub fn last_fit(&self) -> Option<(u16, u16)> {
        self.state
            .borrow()
            .last_fit_sent
            .map(|(_, cols, rows)| (cols, rows))
    }

    /// Handles a Review keyboard decision (`y`, `n`, `Y`) when the Review pane owns focus.
    /// Returns `true` if the key was consumed as a Review decision (with or without authority; never falls back to raw editor key).
    pub fn decide_key(&self, codepoint: char, modifiers: u8) -> bool {
        handle_decision_key(&self.state.borrow(), &self.sink, codepoint, modifiers)
    }

    /// Reports whether the Review pane currently holds an active non-empty Review document for `window_id`.
    pub fn accepts_keyboard_decision(&self, window_id: u32) -> bool {
        let st = self.state.borrow();
        st.review
            .as_ref()
            .is_some_and(|r| r.generation != 0 && u32::from(r.window_id) == window_id)
            && !st.has_empty_action
    }
}

fn handle_decision_key(st: &ViewState, sink: &IntentSink, codepoint: char, modifiers: u8) -> bool {
    let Some(decision) = review_decision_for_key(codepoint, modifiers) else {
        return false;
    };
    let Some(review) = st.review.as_ref().filter(|r| r.generation != 0) else {
        return false;
    };
    if st.has_empty_action {
        return false;
    }
    let admitted = if review.offer == 0 {
        false
    } else {
        match decision {
            TaskReviewDecision::Keep | TaskReviewDecision::Reject => {
                review.selected_line != NO_SELECTION && st.selection_visible
            }
            TaskReviewDecision::KeepAll => st.has_bulk_decision,
            TaskReviewDecision::Diff => {
                review.selected_line != NO_SELECTION && st.selection_visible
            }
        }
    };
    if admitted {
        sink.action(GuiAction::TaskReviewAction {
            window_id: review.window_id,
            generation: review.generation,
            command: TaskReviewCommand::Decision {
                offer: review.offer,
                decision,
            },
        });
    }
    // Never fall back to a raw key for `y`/`n`/`Y` in an active Review pane (`EditorNSView+Keyboard.swift:162-171`).
    true
}

fn emit_fit_if_needed(state: &Rc<RefCell<ViewState>>, sink: &IntentSink, width: i32, height: i32) {
    let to_send = {
        let mut st = state.borrow_mut();
        let Some((window_id, generation)) = st
            .review
            .as_ref()
            .filter(|r| r.generation != 0)
            .map(|r| (r.window_id, r.generation))
        else {
            return;
        };
        if width <= 0 || height <= 0 {
            return;
        }
        let (cols, rows) = compute_fit(width, height, st.header_rows, st.column_width);
        if cols == 0 || rows == 0 {
            return;
        }
        let key = (generation, cols, rows);
        if st.last_fit_sent == Some(key) {
            return;
        }
        st.last_fit_sent = Some(key);
        (window_id, generation, cols, rows)
    };
    sink.action(GuiAction::TaskReviewAction {
        window_id: to_send.0,
        generation: to_send.1,
        command: TaskReviewCommand::Fit {
            columns: to_send.2,
            rows: to_send.3,
        },
    });
}

impl Surface for TaskReviewSurface {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::TaskReview
    }

    fn widget(&self) -> gtk::Widget {
        self.frame.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        let Some(review) = model.chrome.task_review().filter(|r| r.generation != 0) else {
            if self.frame.is_visible() {
                self.frame.set_visible(false);
                self.frame.set_can_target(false);
                clear_box(&self.header_box);
                clear_box(&self.body_box);
                let mut st = self.state.borrow_mut();
                st.review = None;
                st.selection_visible = false;
                st.has_bulk_decision = false;
                st.has_empty_action = false;
                st.last_fit_sent = None;
            }
            return;
        };

        // Update theme roles if committed theme has colors.
        let theme = model.committed.theme();
        if !theme.colors().is_empty() {
            let fallback = RoleColors::default();
            let roles = RoleColors::from_fn(|role| {
                theme
                    .color(role.slot())
                    .map(crate::editor::theme::rgb24)
                    .unwrap_or_else(|| fallback.get(role))
            });
            self.state.borrow_mut().roles = roles;
        }

        let window = model.committed.window(review.window_id);
        let placement = window
            .and_then(|w| w.geometry())
            .map(|g| g.total_rect.clone());
        self.frame.set_placement(placement);

        let focused = model
            .chrome
            .focus()
            .is_some_and(|f| f.surface == 0 && f.window_id == u32::from(review.window_id));
        if focused {
            self.pane_box.add_css_class("minga-review-focused");
            self.pane_box.remove_css_class("minga-review-unfocused");
        } else {
            self.pane_box.remove_css_class("minga-review-focused");
            self.pane_box.add_css_class("minga-review-unfocused");
        }
        let _ = &self.focus_bar;

        let mut titles: Vec<&TaskReviewNode> = review
            .nodes
            .iter()
            .filter(|n| n.kind == TaskReviewNodeKind::Header)
            .collect();
        titles.sort_by_key(|n| n.line);

        let mut action_rows: Vec<&TaskReviewNode> = review
            .nodes
            .iter()
            .filter(|n| n.kind == TaskReviewNodeKind::Actions)
            .collect();
        action_rows.sort_by_key(|n| n.line);

        let has_empty_action = review
            .nodes
            .iter()
            .any(|n| n.kind == TaskReviewNodeKind::EmptyAction);
        let inline_header = has_empty_action
            || (titles.len() == 1
                && action_rows.len() == 1
                && action_keys(action_rows[0]).len() <= 2);
        let header_rows = titles.len()
            + if action_rows.is_empty() || inline_header {
                0
            } else {
                1
            };

        let (alloc_w, alloc_h) = self.frame.allocated_size();
        let pane_w = if alloc_w > 0 {
            alloc_w
        } else {
            self.frame.width().max(480)
        };
        let col_w = self.state.borrow().column_width;
        let capacity = if alloc_h > 0 {
            let (_, rows) = compute_fit(alloc_w, alloc_h, header_rows, col_w);
            usize::from(rows).max(1)
        } else {
            // Before first size allocation, render all non-pinned nodes (bounded sensibly).
            review.nodes.len().max(1)
        };

        let closed_groups: HashSet<u32> = review.closed_groups.iter().map(|g| g.line).collect();
        let section_ids: HashSet<&[u8]> = review
            .nodes
            .iter()
            .filter(|n| n.kind == TaskReviewNodeKind::Section)
            .map(|n| n.id.as_slice())
            .collect();

        let source = window.map(|w| ModelSource::new(w, model.chrome.window(review.window_id)));
        let (body_rows, cursor_viewport_row) =
            resolve_body_rows(review, source.as_ref(), &closed_groups, capacity);

        let selected_line = (review.selected_line != NO_SELECTION).then_some(review.selected_line);
        let selection_visible =
            selected_line.is_some_and(|line| body_rows.iter().any(|row| row.node.line == line));

        let selected_file_id: Option<&[u8]> = if let Some(line) = selected_line {
            review.nodes.iter().find(|n| n.line == line).and_then(|n| {
                if n.kind == TaskReviewNodeKind::File {
                    Some(n.id.as_slice())
                } else if !n.parent_id.is_empty() {
                    Some(n.parent_id.as_slice())
                } else {
                    None
                }
            })
        } else if let Some(crow) = cursor_viewport_row {
            body_rows
                .iter()
                .find(|r| r.viewport_row == crow && r.node.kind == TaskReviewNodeKind::File)
                .map(|r| r.node.id.as_slice())
        } else {
            None
        };

        let has_bulk_decision = action_rows
            .iter()
            .any(|row| row.fields.iter().any(is_bulk_decision));

        {
            let mut st = self.state.borrow_mut();
            st.review = Some(review.clone());
            st.focused = focused;
            st.selection_visible = selection_visible;
            st.has_bulk_decision = has_bulk_decision;
            st.has_empty_action = has_empty_action;
            st.header_rows = header_rows;
        }

        // Rebuild header & body.
        let roles = self.state.borrow().roles.clone();
        self.rebuild_header(
            review,
            &titles,
            &action_rows,
            inline_header,
            selection_visible,
            pane_w,
        );
        self.rebuild_body(
            review,
            &body_rows,
            &closed_groups,
            &section_ids,
            selected_line,
            selected_file_id,
            cursor_viewport_row,
            selection_visible,
            focused,
            source.as_ref(),
            window,
            &roles,
        );

        self.frame.set_can_target(true);
        self.frame.set_visible(true);

        if alloc_w > 0 && alloc_h > 0 {
            emit_fit_if_needed(&self.state, &self.sink, alloc_w, alloc_h);
        }

        // Grab GTK focus onto the Review pane when BEAM focus is on its window so Orca reads it (`editor.rs:436-443`).
        if focused
            && let Some(root) = self.pane_box.root()
            && root
                .focus()
                .is_none_or(|f| f.is::<crate::editor::EditorView>())
            && !self.pane_box.has_focus()
        {
            self.pane_box.grab_focus();
        }
    }
}

impl Surface for Rc<TaskReviewSurface> {
    fn kind(&self) -> SurfaceKind {
        (**self).kind()
    }

    fn widget(&self) -> gtk::Widget {
        (**self).widget()
    }

    fn present(&self, model: Presented<'_>) {
        (**self).present(model);
    }
}

fn resolve_body_rows<'a>(
    review: &'a GuiTaskReview,
    source: Option<&ModelSource>,
    closed_groups: &HashSet<u32>,
    capacity: usize,
) -> (Vec<BodyRow<'a>>, Option<usize>) {
    let nodes_by_line: HashMap<u32, &'a TaskReviewNode> = review
        .nodes
        .iter()
        .filter(|n| !is_pinned(n))
        .map(|n| (n.line, n))
        .collect();

    if let Some(src) = source
        && src.row_count() > 0
    {
        let start = src.top_row();
        let end = (start + capacity).min(src.row_count());
        let mut out = Vec::new();
        for (offset, presented) in (start..end).enumerate() {
            if let Some((buf_line, text)) = src.review_row(presented)
                && let Some(&node) = nodes_by_line.get(&buf_line)
            {
                out.push(BodyRow {
                    node,
                    logical_text: text.to_string(),
                    viewport_row: offset,
                });
            }
        }
        let cursor_viewport_row = src
            .caret()
            .and_then(|c| c.row.checked_sub(start))
            .filter(|&row| row < capacity);
        return (out, cursor_viewport_row);
    }

    // Fallback when no Window row store is attached (e.g. standalone GuiTaskReview test).
    let mut body: Vec<&'a TaskReviewNode> = review.nodes.iter().filter(|n| !is_pinned(n)).collect();
    body.sort_by_key(|n| n.line);

    let closed_file_ids: HashSet<&[u8]> = body
        .iter()
        .filter(|n| n.kind == TaskReviewNodeKind::File && closed_groups.contains(&n.line))
        .map(|n| n.id.as_slice())
        .collect();

    let mut hidden_change_ids: HashSet<&[u8]> = HashSet::new();
    for node in &body {
        if node.kind == TaskReviewNodeKind::Change
            && closed_file_ids.contains(node.parent_id.as_slice())
        {
            hidden_change_ids.insert(node.id.as_slice());
        }
    }

    let mut out = Vec::new();
    let mut offset = 0usize;
    for node in body {
        if out.len() >= capacity {
            break;
        }
        if (node.kind == TaskReviewNodeKind::Change
            && closed_file_ids.contains(node.parent_id.as_slice()))
            || (node.kind == TaskReviewNodeKind::Diff
                && hidden_change_ids.contains(node.parent_id.as_slice()))
        {
            continue;
        }
        let logical_text: String = node
            .fields
            .iter()
            .map(|f| checked_text(&f.text))
            .collect::<Vec<_>>()
            .concat();
        out.push(BodyRow {
            node,
            logical_text,
            viewport_row: offset,
        });
        offset += 1;
    }
    let cursor_viewport_row = out
        .iter()
        .find(|r| r.node.kind == TaskReviewNodeKind::EmptyAction)
        .map(|r| r.viewport_row);
    (out, cursor_viewport_row)
}

impl TaskReviewSurface {
    fn rebuild_header(
        &self,
        review: &GuiTaskReview,
        titles: &[&TaskReviewNode],
        action_rows: &[&TaskReviewNode],
        inline_header: bool,
        selection_visible: bool,
        pane_width: i32,
    ) {
        clear_box(&self.header_box);

        if inline_header && let Some(&primary) = action_rows.first() {
            let row = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::MD as i32)
                .hexpand(true)
                .css_classes(["minga-review-inline-header"])
                .build();
            let title_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .hexpand(true)
                .valign(gtk::Align::Center)
                .build();
            for &node in titles {
                for field in &node.fields {
                    title_box.append(&self.build_plain_field_label(node, field, None));
                }
            }
            row.append(&title_box);
            let actions_widget = self.build_header_actions(
                review,
                primary,
                &action_rows[1..],
                selection_visible,
                pane_width,
                false,
            );
            actions_widget.set_hexpand(false);
            row.append(&actions_widget);
            self.header_box.append(&row);
            return;
        }

        for &node in titles {
            let title_row = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .hexpand(true)
                .css_classes(["minga-review-header-title-row"])
                .build();
            for field in &node.fields {
                title_row.append(&self.build_plain_field_label(node, field, None));
            }
            self.header_box.append(&title_row);
        }

        if let Some(&primary) = action_rows.first() {
            let actions_widget = self.build_header_actions(
                review,
                primary,
                &action_rows[1..],
                selection_visible,
                pane_width,
                true,
            );
            self.header_box.append(&actions_widget);
        }
    }

    fn build_header_actions(
        &self,
        review: &GuiTaskReview,
        primary: &TaskReviewNode,
        secondary: &[&TaskReviewNode],
        selection_visible: bool,
        pane_width: i32,
        allow_expand: bool,
    ) -> gtk::Box {
        let budget = (pane_width - 2 * metrics::spacing::LG as i32).max(1);
        let candidates = [(false, false), (true, false), (true, true)];
        for &(compact, minimal) in &candidates {
            let row = self.build_header_actions_variant(
                review,
                primary,
                secondary,
                selection_visible,
                compact,
                minimal,
                allow_expand,
            );
            let (_, nat_w, _, _) = row.measure(gtk::Orientation::Horizontal, -1);
            if nat_w <= budget || (compact && minimal) {
                return row;
            }
        }
        unreachable!("final minimal candidate always returns")
    }

    #[allow(clippy::too_many_arguments)]
    fn build_header_actions_variant(
        &self,
        review: &GuiTaskReview,
        primary: &TaskReviewNode,
        secondary: &[&TaskReviewNode],
        selection_visible: bool,
        compact: bool,
        minimal: bool,
        allow_expand: bool,
    ) -> gtk::Box {
        let spacing = if compact {
            metrics::spacing::XS
        } else {
            metrics::spacing::SM
        };
        let row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(spacing as i32)
            .hexpand(allow_expand)
            .css_classes(["minga-review-header-actions-row"])
            .build();

        let all_keys = action_keys(primary);
        let shown_keys: Vec<usize> = if minimal {
            all_keys
                .iter()
                .copied()
                .filter(|&idx| {
                    let field = &primary.fields[idx];
                    is_essential_hint(field) || is_bulk_decision(field)
                })
                .collect()
        } else {
            all_keys.clone()
        };
        let overflow_keys: Vec<usize> = all_keys
            .iter()
            .copied()
            .filter(|idx| !shown_keys.contains(idx))
            .collect();

        for &key_idx in &shown_keys {
            let key_field = &primary.fields[key_idx];
            let label_field = action_label_index(primary, key_idx).map(|i| &primary.fields[i]);
            let btn = self.build_action_button(
                review,
                primary,
                key_idx,
                key_field,
                label_field,
                compact && !is_essential_hint(key_field),
                selection_visible,
            );
            row.append(&btn);
        }

        if !secondary.is_empty() || !overflow_keys.is_empty() {
            let menu_btn = self.build_overflow_menu(
                review,
                primary,
                &overflow_keys,
                secondary,
                selection_visible,
            );
            row.append(&menu_btn);
        }

        if allow_expand {
            let spacer = gtk::Box::builder().hexpand(true).build();
            row.append(&spacer);
        }
        row
    }

    #[allow(clippy::too_many_arguments)]
    fn build_action_button(
        &self,
        review: &GuiTaskReview,
        node: &TaskReviewNode,
        key_idx: usize,
        key_field: &TaskReviewField,
        label_field: Option<&TaskReviewField>,
        hide_label: bool,
        selection_visible: bool,
    ) -> gtk::Button {
        let key_text = checked_text(&key_field.text).into_owned();
        let label_text = label_field
            .map(|f| checked_text(&f.text).trim().to_string())
            .unwrap_or_default();

        let content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .valign(gtk::Align::Center)
            .build();

        let key_lbl = gtk::Label::builder()
            .label(&key_text)
            .single_line_mode(true)
            .valign(gtk::Align::Center)
            .css_classes([
                "minga-text-small",
                "monospace",
                role_class_for(key_field, node),
            ])
            .build();
        content.append(&key_lbl);

        if !hide_label && !label_text.is_empty() {
            let lbl_role = label_field.map_or("minga-muted", |f| role_class_for(f, node));
            let text_lbl = gtk::Label::builder()
                .label(&label_text)
                .single_line_mode(true)
                .valign(gtk::Align::Center)
                .css_classes(["minga-text-small", lbl_role])
                .build();
            content.append(&text_lbl);
        }

        let enabled = field_available(key_field, review.offer, selection_visible);
        let btn = gtk::Button::builder()
            .child(&content)
            .sensitive(enabled)
            .can_focus(false)
            .focus_on_click(false)
            .css_classes(["flat", "minga-review-action-btn"])
            .build();
        btn.set_cursor_from_name(Some("pointer"));
        let a11y_label = if label_text.is_empty() {
            key_text.clone()
        } else {
            label_text.clone()
        };
        btn.update_property(&[
            gtk::accessible::Property::Label(&a11y_label),
            gtk::accessible::Property::Description(&format!("Shortcut: {key_text}")),
        ]);
        if !label_text.is_empty() {
            btn.set_tooltip_text(Some(&format!("{label_text} ({key_text})")));
        }

        let sink = self.sink.clone();
        let window_id = review.window_id;
        let generation = review.generation;
        let offer = review.offer;
        let line = node.line;
        let field_index = u16::try_from(key_idx).unwrap_or(u16::MAX);
        btn.connect_clicked(move |_| {
            sink.action(GuiAction::TaskReviewAction {
                window_id,
                generation,
                command: TaskReviewCommand::Press {
                    offer,
                    line,
                    field_index,
                },
            });
        });
        btn
    }

    fn build_overflow_menu(
        &self,
        review: &GuiTaskReview,
        primary: &TaskReviewNode,
        overflow_keys: &[usize],
        secondary: &[&TaskReviewNode],
        selection_visible: bool,
    ) -> gtk::MenuButton {
        let menu_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::HAIRLINE as i32)
            .css_classes(["minga-review-overflow-menu"])
            .build();

        let popover = gtk::Popover::builder()
            .child(&menu_box)
            .has_arrow(false)
            .autohide(true)
            .build();

        let append_group = |group: &TaskReviewNode, indices: &[usize]| {
            for &idx in indices {
                let key_field = &group.fields[idx];
                let key_text = checked_text(&key_field.text).into_owned();
                let label_text = action_label_index(group, idx)
                    .map(|i| checked_text(&group.fields[i].text).trim().to_string())
                    .unwrap_or_default();

                let item_box = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(metrics::spacing::MD as i32)
                    .build();
                let lbl = gtk::Label::builder()
                    .label(if label_text.is_empty() {
                        &key_text
                    } else {
                        &label_text
                    })
                    .xalign(0.0)
                    .hexpand(true)
                    .single_line_mode(true)
                    .css_classes(["minga-text-body"])
                    .build();
                let key_lbl = gtk::Label::builder()
                    .label(&key_text)
                    .single_line_mode(true)
                    .css_classes(["minga-text-small", "monospace", "minga-muted"])
                    .build();
                item_box.append(&lbl);
                item_box.append(&key_lbl);

                let enabled = field_available(key_field, review.offer, selection_visible);
                let item_btn = gtk::Button::builder()
                    .child(&item_box)
                    .sensitive(enabled)
                    .can_focus(false)
                    .focus_on_click(false)
                    .css_classes(["flat", "minga-review-overflow-item"])
                    .build();
                item_btn.set_cursor_from_name(Some("pointer"));
                let a11y = if label_text.is_empty() {
                    key_text.clone()
                } else {
                    format!("{label_text}, {key_text}")
                };
                item_btn.update_property(&[gtk::accessible::Property::Label(&a11y)]);

                let sink = self.sink.clone();
                let window_id = review.window_id;
                let generation = review.generation;
                let offer = review.offer;
                let line = group.line;
                let field_index = u16::try_from(idx).unwrap_or(u16::MAX);
                let pop_weak = popover.downgrade();
                item_btn.connect_clicked(move |_| {
                    if let Some(pop) = pop_weak.upgrade() {
                        pop.popdown();
                    }
                    sink.action(GuiAction::TaskReviewAction {
                        window_id,
                        generation,
                        command: TaskReviewCommand::Press {
                            offer,
                            line,
                            field_index,
                        },
                    });
                });
                menu_box.append(&item_btn);
            }
        };

        if !overflow_keys.is_empty() {
            append_group(primary, overflow_keys);
        }
        for &sec in secondary {
            let keys = action_keys(sec);
            append_group(sec, &keys);
        }

        let ellipsis = gtk::Label::builder()
            .label("⋯")
            .single_line_mode(true)
            .css_classes(["minga-text-small", "minga-muted"])
            .build();
        let menu_btn = gtk::MenuButton::builder()
            .child(&ellipsis)
            .popover(&popover)
            .can_focus(false)
            .focus_on_click(false)
            .tooltip_text("More Review actions")
            .css_classes(["flat", "minga-review-overflow"])
            .build();
        menu_btn.set_cursor_from_name(Some("pointer"));
        menu_btn.update_property(&[gtk::accessible::Property::Label("More Review actions")]);
        menu_btn
    }

    #[allow(clippy::too_many_arguments)]
    fn rebuild_body(
        &self,
        review: &GuiTaskReview,
        body_rows: &[BodyRow<'_>],
        closed_groups: &HashSet<u32>,
        section_ids: &HashSet<&[u8]>,
        selected_line: Option<u32>,
        selected_file_id: Option<&[u8]>,
        cursor_viewport_row: Option<usize>,
        selection_visible: bool,
        focused: bool,
        source: Option<&ModelSource>,
        window: Option<&Window>,
        roles: &RoleColors,
    ) {
        clear_box(&self.body_box);
        if body_rows
            .iter()
            .any(|r| r.node.kind == TaskReviewNodeKind::EmptyAction)
        {
            self.body_box.add_css_class("minga-review-body-empty");
        } else {
            self.body_box.remove_css_class("minga-review-body-empty");
        }

        let first_empty_row = body_rows
            .iter()
            .find(|r| r.node.kind == TaskReviewNodeKind::EmptyAction)
            .map(|r| r.viewport_row);

        for body_row in body_rows {
            let row_widget = self.build_body_row(
                review,
                body_row,
                closed_groups,
                section_ids,
                selected_line,
                selected_file_id,
                cursor_viewport_row.or(first_empty_row),
                selection_visible,
                focused,
                source,
                window,
                roles,
            );
            self.body_box.append(&row_widget);
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn build_body_row(
        &self,
        review: &GuiTaskReview,
        body_row: &BodyRow<'_>,
        closed_groups: &HashSet<u32>,
        section_ids: &HashSet<&[u8]>,
        selected_line: Option<u32>,
        selected_file_id: Option<&[u8]>,
        cursor_viewport_row: Option<usize>,
        selection_visible: bool,
        focused: bool,
        source: Option<&ModelSource>,
        window: Option<&Window>,
        roles: &RoleColors,
    ) -> gtk::Box {
        let node = body_row.node;
        let is_selected_file =
            node.kind == TaskReviewNodeKind::File && selected_file_id == Some(node.id.as_slice());
        let is_selected_change =
            node.kind == TaskReviewNodeKind::Change && selected_line == Some(node.line);
        let is_selected_empty = node.kind == TaskReviewNodeKind::EmptyAction
            && cursor_viewport_row == Some(body_row.viewport_row);

        let mut row_classes = vec!["minga-review-row"];
        if is_selected_file || is_selected_empty {
            row_classes.push("minga-review-row-selected");
        } else if node.kind == TaskReviewNodeKind::Diff {
            if node
                .fields
                .iter()
                .any(|f| f.role == TaskReviewFieldRole::Added)
            {
                row_classes.push("minga-review-diff-added");
            } else if node
                .fields
                .iter()
                .any(|f| f.role == TaskReviewFieldRole::Removed)
            {
                row_classes.push("minga-review-diff-removed");
            }
        }

        let lead_pad = if matches!(
            node.kind,
            TaskReviewNodeKind::Change | TaskReviewNodeKind::Diff | TaskReviewNodeKind::Summary
        ) {
            (metrics::spacing::SECTION - metrics::spacing::XS) as i32
        } else {
            (metrics::spacing::LG - metrics::spacing::XS) as i32
        };

        if matches!(
            node.kind,
            TaskReviewNodeKind::Change
                | TaskReviewNodeKind::Diff
                | TaskReviewNodeKind::Summary
                | TaskReviewNodeKind::Outcome
        ) {
            row_classes.push("minga-review-row-indented");
        }

        let row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .css_classes(row_classes)
            .build();
        let _ = lead_pad;

        if is_selected_file || is_selected_change || is_selected_empty {
            row.update_state(&[gtk::accessible::State::Selected(Some(true))]);
        }

        // Filter out whitespace-only plain fields, connector in Change rows, and action labels in EmptyAction rows (which fold into the key button).
        let field_indices: Vec<usize> = node
            .fields
            .iter()
            .enumerate()
            .filter_map(|(idx, field)| {
                let text = checked_text(&field.text);
                if field.role == TaskReviewFieldRole::Plain && text.trim().is_empty() {
                    return None;
                }
                if node.kind == TaskReviewNodeKind::Change
                    && field.role == TaskReviewFieldRole::Connector
                {
                    return None;
                }
                if node.kind == TaskReviewNodeKind::EmptyAction
                    && matches!(
                        field.role,
                        TaskReviewFieldRole::Action | TaskReviewFieldRole::PrimaryAction
                    )
                {
                    return None;
                }
                Some(idx)
            })
            .collect();

        if node.kind == TaskReviewNodeKind::Change {
            let marker = gtk::Label::builder()
                .label(if is_selected_change { "›" } else { " " })
                .single_line_mode(true)
                .valign(gtk::Align::Center)
                .css_classes(["minga-text-body", "monospace", "minga-review-marker"])
                .build();
            marker.set_accessible_role(gtk::AccessibleRole::Presentation);
            row.append(&marker);
        }

        let path_pos = field_indices
            .iter()
            .position(|&idx| node.fields[idx].role == TaskReviewFieldRole::File);
        let trailing_start = field_indices
            .iter()
            .enumerate()
            .position(|(pos, &idx)| {
                node.kind == TaskReviewNodeKind::File
                    && path_pos.is_some_and(|pp| pos > pp)
                    && is_trailing_file_field(&node.fields[idx], node)
            })
            .unwrap_or(field_indices.len());

        let leading = &field_indices[..trailing_start];
        let trailing = &field_indices[trailing_start..];

        let hl_ctx = HighlightContext {
            body_row,
            focused,
            selected_line,
            cursor_viewport_row,
            source,
            window,
            roles,
        };

        for &idx in leading {
            let widget = self.build_row_field(
                review,
                node,
                idx,
                closed_groups,
                section_ids,
                selection_visible,
                Some(&hl_ctx),
            );
            row.append(&widget);
        }

        let spacer = gtk::Box::builder().hexpand(true).build();
        row.append(&spacer);

        if !trailing.is_empty() || is_selected_change {
            let trail_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .valign(gtk::Align::Center)
                .build();
            for &idx in trailing {
                let widget = self.build_row_field(
                    review,
                    node,
                    idx,
                    closed_groups,
                    section_ids,
                    selection_visible,
                    Some(&hl_ctx),
                );
                trail_box.append(&widget);
            }
            if is_selected_change {
                let badge = gtk::Label::builder()
                    .label("current")
                    .single_line_mode(true)
                    .valign(gtk::Align::Center)
                    .css_classes(["minga-text-small", "minga-review-current-badge"])
                    .build();
                trail_box.append(&badge);
            }
            row.append(&trail_box);
        }

        row
    }

    #[allow(clippy::too_many_arguments)]
    fn build_row_field(
        &self,
        review: &GuiTaskReview,
        node: &TaskReviewNode,
        index: usize,
        closed_groups: &HashSet<u32>,
        section_ids: &HashSet<&[u8]>,
        selection_visible: bool,
        hl: Option<&HighlightContext<'_>>,
    ) -> gtk::Widget {
        let field = &node.fields[index];
        let disclosure_idx =
            if node.kind == TaskReviewNodeKind::File && field.role == TaskReviewFieldRole::File {
                node.fields.iter().position(|f| f.action == ACTION_DISCLOSE)
            } else {
                None
            };
        let action_idx = if field.action != 0 {
            Some(index)
        } else {
            disclosure_idx
        };

        if let Some(act_idx) = action_idx {
            let content = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .valign(gtk::Align::Center)
                .build();
            content.append(&self.build_field_visual(node, index, closed_groups, section_ids, hl));
            if node.kind == TaskReviewNodeKind::EmptyAction
                && is_key_role(field.role)
                && let Some(label_idx) = action_label_index(node, index)
            {
                content.append(&self.build_field_visual(
                    node,
                    label_idx,
                    closed_groups,
                    section_ids,
                    hl,
                ));
            }
            let act_field = &node.fields[act_idx];
            let enabled = field_available(act_field, review.offer, selection_visible);
            let btn = gtk::Button::builder()
                .child(&content)
                .sensitive(enabled)
                .can_focus(false)
                .focus_on_click(false)
                .css_classes(["flat", "minga-review-row-btn"])
                .build();
            btn.set_cursor_from_name(Some("pointer"));
            if field.role == TaskReviewFieldRole::File {
                btn.set_hexpand(true);
            }

            let a11y_label = if field.action == ACTION_DISCLOSE {
                let verb = if closed_groups.contains(&node.line) {
                    "Expand"
                } else {
                    "Collapse"
                };
                let path = node
                    .fields
                    .iter()
                    .find(|f| f.role == TaskReviewFieldRole::File)
                    .map(|f| checked_text(&f.text).into_owned())
                    .unwrap_or_default();
                format!("{verb} {path}")
            } else if node.kind == TaskReviewNodeKind::EmptyAction {
                let key = checked_text(&field.text);
                let label = action_label_index(node, index)
                    .map(|i| checked_text(&node.fields[i].text).trim().to_string())
                    .unwrap_or_default();
                if label.is_empty() {
                    key.into_owned()
                } else {
                    format!("{label}, {key}")
                }
            } else {
                checked_text(&field.text).trim().to_string()
            };
            btn.update_property(&[gtk::accessible::Property::Label(&a11y_label)]);

            let sink = self.sink.clone();
            let window_id = review.window_id;
            let generation = review.generation;
            let offer = review.offer;
            let line = node.line;
            let field_index = u16::try_from(act_idx).unwrap_or(u16::MAX);
            btn.connect_clicked(move |_| {
                sink.action(GuiAction::TaskReviewAction {
                    window_id,
                    generation,
                    command: TaskReviewCommand::Press {
                        offer,
                        line,
                        field_index,
                    },
                });
            });
            btn.upcast()
        } else {
            self.build_field_visual(node, index, closed_groups, section_ids, hl)
        }
    }

    fn build_field_visual(
        &self,
        node: &TaskReviewNode,
        index: usize,
        closed_groups: &HashSet<u32>,
        section_ids: &HashSet<&[u8]>,
        hl: Option<&HighlightContext<'_>>,
    ) -> gtk::Widget {
        let field = &node.fields[index];
        if field.action == ACTION_DISCLOSE {
            let collapsed = closed_groups.contains(&node.line);
            let chevron = build_chevron(collapsed);
            chevron.set_margin_end(metrics::spacing::XS as i32);
            return chevron.upcast();
        }
        if node.kind == TaskReviewNodeKind::File
            && field.role == TaskReviewFieldRole::Connector
            && section_ids.contains(node.parent_id.as_slice())
            && is_expandable(node)
        {
            let chevron = build_chevron(true);
            chevron.set_margin_end(metrics::spacing::XS as i32);
            return chevron.upcast();
        }
        if (field.role == TaskReviewFieldRole::Done && node.kind == TaskReviewNodeKind::Task)
            || (field.role == TaskReviewFieldRole::State && node.kind == TaskReviewNodeKind::Task)
        {
            let state = if field.role == TaskReviewFieldRole::Done {
                SpineState::Done
            } else {
                SpineState::from_wire(field.state).unwrap_or(SpineState::Working)
            };
            return build_state_mark(state, MARK_SIZE_PX).upcast();
        }
        self.build_plain_field_label(node, field, hl).upcast()
    }

    fn build_plain_field_label(
        &self,
        node: &TaskReviewNode,
        field: &TaskReviewField,
        hl: Option<&HighlightContext<'_>>,
    ) -> gtk::Label {
        let raw_text = checked_text(&field.text);
        let (text, stripped_bytes) = if node.kind == TaskReviewNodeKind::Outcome {
            if let Some(stripped) = raw_text.as_ref().strip_prefix("  ") {
                (std::borrow::Cow::Borrowed(stripped), 2usize)
            } else {
                (raw_text, 0usize)
            }
        } else {
            (raw_text, 0usize)
        };
        let step = font_step_for(field, node);
        let size_class = format!("minga-text-{}", step.name());
        let role_class = role_class_for(field, node);

        let mut classes: Vec<&str> = vec![size_class.as_str(), role_class];
        if node.kind == TaskReviewNodeKind::Outcome && field.role == TaskReviewFieldRole::Done {
            classes.push("minga-review-completion");
        } else {
            if is_mono_field(field, node) {
                classes.push("monospace");
            }
            if matches!(
                field.role,
                TaskReviewFieldRole::Title | TaskReviewFieldRole::Section
            ) || is_key_role(field.role)
            {
                classes.push("minga-semibold");
            }
        }

        let ellipsize = if field.role == TaskReviewFieldRole::File {
            pango::EllipsizeMode::Middle
        } else {
            pango::EllipsizeMode::End
        };
        let wraps_outcome =
            node.kind == TaskReviewNodeKind::Outcome && field.role == TaskReviewFieldRole::Meta;

        let lbl = gtk::Label::builder()
            .label(text.as_ref())
            .xalign(0.0)
            .valign(gtk::Align::Center)
            .single_line_mode(!wraps_outcome)
            .wrap(wraps_outcome)
            .wrap_mode(pango::WrapMode::WordChar)
            .ellipsize(if wraps_outcome {
                pango::EllipsizeMode::None
            } else {
                ellipsize
            })
            .hexpand(field.role == TaskReviewFieldRole::File)
            .css_classes(classes)
            .build();

        if let Some(ctx) = hl
            && let Some(attrs) = build_field_highlights(field, text.as_ref(), stripped_bytes, ctx)
        {
            lbl.set_attributes(Some(&attrs));
        }

        lbl
    }
}

struct HighlightContext<'a> {
    body_row: &'a BodyRow<'a>,
    focused: bool,
    selected_line: Option<u32>,
    cursor_viewport_row: Option<usize>,
    source: Option<&'a ModelSource>,
    window: Option<&'a Window>,
    roles: &'a RoleColors,
}

fn build_field_highlights(
    field: &TaskReviewField,
    field_text: &str,
    stripped_bytes: usize,
    ctx: &HighlightContext<'_>,
) -> Option<pango::AttrList> {
    let f_start = (field.first_byte as usize).saturating_add(stripped_bytes);
    let f_end = field.last_byte as usize;
    if f_end <= f_start {
        return None;
    }

    let cols = RowColumns::new(&ctx.body_row.logical_text);
    let len = ctx.body_row.logical_text.len();
    let vrow = ctx.body_row.viewport_row;
    let attrs = pango::AttrList::new();
    let mut any = false;

    let mut add_col_range = |start_col: u32, end_col: u32, color: Rgb| {
        if end_col <= start_col {
            return;
        }
        let b_start = cols.byte_at_col(start_col, len).max(f_start);
        let b_end = cols.byte_at_col(end_col, len).min(f_end);
        if b_end <= b_start {
            return;
        }
        let local_start = b_start - f_start;
        let local_end = b_end - f_start;
        if local_end > field_text.len()
            || !field_text.is_char_boundary(local_start)
            || !field_text.is_char_boundary(local_end)
        {
            return;
        }
        let mut attr = pango::AttrColor::new_background(
            u16::from(color.0) * 257,
            u16::from(color.1) * 257,
            u16::from(color.2) * 257,
        );
        attr.set_start_index(local_start as u32);
        attr.set_end_index(local_end as u32);
        attrs.insert(attr);
        any = true;
    };

    if let Some(win) = ctx.window {
        for m in win.search_matches() {
            if usize::from(m.row) == vrow {
                add_col_range(
                    u32::from(m.start_col),
                    u32::from(m.end_col),
                    ctx.roles.get(ColorRole::NeedsYou),
                );
            }
        }
    }

    if let Some(src) = ctx.source
        && let Some(sel) = src.selection()
    {
        let presented_row = src.top_row() + vrow;
        let min_r = sel.start_row.min(sel.end_row);
        let max_r = sel.start_row.max(sel.end_row);
        if (min_r..=max_r).contains(&presented_row) {
            let all_cols = cols.width();
            let (s_col, e_col) = match sel.kind {
                SelectionKind::Line => (0, all_cols),
                SelectionKind::Block => (
                    u32::from(sel.start_col.min(sel.end_col)),
                    u32::from(sel.start_col.max(sel.end_col)) + 1,
                ),
                SelectionKind::Char => {
                    let s = if presented_row > sel.start_row {
                        0
                    } else {
                        u32::from(sel.start_col)
                    };
                    let e = if presented_row < sel.end_row {
                        all_cols
                    } else {
                        u32::from(sel.end_col) + 1
                    };
                    (s, e)
                }
            };
            add_col_range(s_col, e_col, ctx.roles.get(ColorRole::MingaShade));
        }
    }

    if ctx.focused
        && ctx.cursor_viewport_row == Some(vrow)
        && let Some(src) = ctx.source
        && let Some(caret) = src.caret()
        && (ctx.selected_line != Some(ctx.body_row.node.line) || caret.col > 0)
    {
        let col = u32::from(caret.col);
        add_col_range(col, col + 1, ctx.roles.get(ColorRole::Focus));
    }

    any.then_some(attrs)
}

fn clear_box(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use minga_wire::generated::messages::TaskReviewFold;

    #[test]
    fn compute_fit_reserves_header_and_horizontal_insets() {
        assert_eq!(compute_fit(264, 121, 2, 8.0), (30, 3));
        assert_eq!(compute_fit(264, 119, 2, 8.0), (30, 2));
        assert_eq!(compute_fit(20, 20, 2, 8.0), (0, 0));
    }

    #[test]
    fn compute_pane_rect_projects_split_and_reaches_surface_edge() {
        let metrics = CellMetrics {
            cell_w: 8.0,
            cell_h: 18.0,
            pitch: 19.2,
            baseline: 14.0,
            underline_y: 16.0,
            underline_thickness: 1.0,
            strike_y: 10.0,
            strike_thickness: 1.0,
        };
        let grid = GridSize {
            rows: 33,
            cols: 150,
        };
        let sidebar = Rect {
            row: 0,
            col: 0,
            width: 60,
            height: 33,
        };
        let (x, y, w, h, edge) = compute_pane_rect(Some(&sidebar), metrics, grid, 1200, 640);
        assert_eq!((x, y, w, h, edge), (0, 0, 480, 640, SplitEdge::Right));

        let bottom = Rect {
            row: 23,
            col: 0,
            width: 150,
            height: 10,
        };
        let (bx, by, bw, bh, bedge) = compute_pane_rect(Some(&bottom), metrics, grid, 1200, 640);
        assert_eq!(
            (bx, by, bw, bh, bedge),
            (0, 442, 1200, 198, SplitEdge::None)
        );
    }

    #[test]
    fn field_availability_honors_offer_and_selection_visibility() {
        let requires_sel = TaskReviewField {
            role: TaskReviewFieldRole::KeepKey,
            state: 0,
            action: ACTION_REQUIRES_SELECTION,
            first_byte: 0,
            last_byte: 1,
            text: b"y".to_vec(),
        };
        assert!(!field_available(&requires_sel, 0, true));
        assert!(!field_available(&requires_sel, 10, false));
        assert!(field_available(&requires_sel, 10, true));

        let keep_all = TaskReviewField {
            role: TaskReviewFieldRole::Key,
            state: 0,
            action: ACTION_COMMAND,
            first_byte: 0,
            last_byte: 1,
            text: b"Y".to_vec(),
        };
        assert!(!field_available(&keep_all, 0, false));
        assert!(field_available(&keep_all, 10, false));

        let close = TaskReviewField {
            role: TaskReviewFieldRole::Key,
            state: 0,
            action: ACTION_COMMAND,
            first_byte: 0,
            last_byte: 1,
            text: b"q".to_vec(),
        };
        assert!(field_available(&close, 0, false));
    }

    #[test]
    fn review_decision_for_key_maps_y_n_and_shift_y_only() {
        assert_eq!(
            review_decision_for_key('y', 0),
            Some(TaskReviewDecision::Keep)
        );
        assert_eq!(
            review_decision_for_key('n', 0),
            Some(TaskReviewDecision::Reject)
        );
        assert_eq!(
            review_decision_for_key('Y', 0x01),
            Some(TaskReviewDecision::KeepAll)
        );
        assert_eq!(review_decision_for_key('y', 0x02), None);
        assert_eq!(review_decision_for_key('q', 0), None);
    }

    #[test]
    fn fallback_body_rows_hides_closed_file_children() {
        let review = GuiTaskReview {
            window_id: 7,
            generation: 1,
            offer: 101,
            selected_line: 3,
            closed_groups: vec![TaskReviewFold { line: 0 }],
            replace_nodes: 1,
            nodes: vec![
                TaskReviewNode {
                    id: b"file:a".to_vec(),
                    parent_id: b"sec".to_vec(),
                    kind: TaskReviewNodeKind::File,
                    line: 0,
                    flags: FLAG_EXPANDABLE,
                    fields: vec![],
                },
                TaskReviewNode {
                    id: b"change:1".to_vec(),
                    parent_id: b"file:a".to_vec(),
                    kind: TaskReviewNodeKind::Change,
                    line: 1,
                    flags: 0,
                    fields: vec![],
                },
                TaskReviewNode {
                    id: b"diff:1".to_vec(),
                    parent_id: b"change:1".to_vec(),
                    kind: TaskReviewNodeKind::Diff,
                    line: 2,
                    flags: 0,
                    fields: vec![],
                },
                TaskReviewNode {
                    id: b"file:b".to_vec(),
                    parent_id: b"sec".to_vec(),
                    kind: TaskReviewNodeKind::File,
                    line: 3,
                    flags: FLAG_EXPANDABLE,
                    fields: vec![],
                },
            ],
        };
        let (rows, _) = resolve_body_rows(&review, None, &HashSet::from([0]), 10);
        let lines: Vec<u32> = rows.iter().map(|r| r.node.line).collect();
        assert_eq!(lines, vec![0, 3]);
    }

    #[test]
    fn outcome_stripped_prefix_keeps_search_highlight_aligned() {
        let mut neutral = minga_reference::bugs::text_window(
            1,
            1,
            minga_reference::state::StoreMode::Windowed,
            &["  Kept 3 · Rejected 1"],
        );
        neutral.search_matches = vec![minga_wire::generated::messages::SearchMatch {
            row: 0,
            start_col: 2,
            end_col: 6,
            is_current: 0,
        }];
        let frame = minga_reference::frame::Frame::committed(
            1,
            1,
            0,
            vec![
                minga_reference::build::theme(1),
                minga_reference::generate::full_window(&neutral),
            ],
        );
        let minga_reference::FrameEnd::Commit(commit) = frame.end() else {
            panic!("not committed: {:?}", frame.end());
        };
        let mut model = minga_model::Model::new();
        let _ = model.apply(&minga_model::Frame {
            begin: frame.begin(),
            commands: frame.commands(),
            end: minga_model::FrameEnd::Commit(commit),
        });
        let win = model.committed().window(1).expect("committed window");

        let field = TaskReviewField {
            role: TaskReviewFieldRole::Addition,
            action: 0,
            state: 0,
            first_byte: 0,
            last_byte: 8,
            text: b"  Kept 3".to_vec(),
        };
        let outcome_node = TaskReviewNode {
            id: b"outcome:tally".to_vec(),
            parent_id: vec![],
            kind: TaskReviewNodeKind::Outcome,
            line: 0,
            flags: 0,
            fields: vec![field.clone()],
        };
        let body_row = BodyRow {
            node: &outcome_node,
            viewport_row: 0,
            logical_text: "  Kept 3 · Rejected 1".to_string(),
        };
        let roles = RoleColors::default();
        let ctx = HighlightContext {
            body_row: &body_row,
            focused: true,
            selected_line: None,
            cursor_viewport_row: None,
            source: None,
            window: Some(win),
            roles: &roles,
        };

        let attrs = build_field_highlights(&field, "Kept 3", 2, &ctx)
            .expect("search highlight attributes should exist");
        let mut ranges = Vec::new();
        for slice in attrs.iterator() {
            for attr in slice {
                if attr.type_() == pango::AttrType::Background {
                    ranges.push((attr.start_index(), attr.end_index()));
                }
            }
        }
        assert_eq!(ranges, vec![(0, 4)]);
    }
}
