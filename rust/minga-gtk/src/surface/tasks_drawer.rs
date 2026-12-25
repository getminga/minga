//! The tasks drawer (`gui_tasks_drawer`, 0xAC; the `V41Tasks` board; `docs/design/surfaces.md`, "Agents"; `docs/design/anatomy.md`, "Drawer", "List row", "Empty state").
//!
//! `*minga-tasks*` sits as a real bottom split between the editor panes and the modeline. The BEAM decides every word, order, selection, counts, hints, views (`list`, `diff`, `output`), prompt, and empty state; this surface lays them out with shared columns, clickable controls emitting typed `GuiAction`, `StateMark` (orbit paused under Reduce Motion), divider resize (40% default share, 96 px minimum, clamped to 15%..=70%, double-click resets), `:backdrop` dim styling, and Orca accessibility roles/labels.

use std::cell::{Cell, RefCell};
use std::f64::consts::{FRAC_PI_2, TAU};
use std::rc::Rc;

use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk::{cairo, glib, pango};
use gtk4 as gtk;
use minga_model::design_tokens::{ColorRole, SpineState, StateShape};
use minga_wire::generated::messages::{
    EmptyList, EmptyListAction, GuiTasksDrawer, TasksDrawerCount, TasksDrawerHint, TasksDrawerLine,
    TasksDrawerRow,
};
use minga_wire::outbound::{ActMenuTarget, GuiAction, TasksDrawerInput};

use super::{IntentSink, Presented, Surface, SurfaceKind};
use crate::editor::columns::checked_text;
use crate::style::{self, Rgb, RoleColors, metrics};

/// Unified list-drawer metrics (`ListDrawerMetrics`, `macos/Sources/Views/EditorChrome/ListDrawerChrome.swift` and `TasksDrawerMetrics`).
pub const HEADER_HEIGHT_PX: i32 = metrics::list_drawer::HEADER_HEIGHT_PX as i32;
pub const ROW_PITCH_PX: i32 = metrics::list_drawer::ROW_HEIGHT_PX as i32;
pub const MARK_BOX_PX: i32 = metrics::TypeStep::Body.px() as i32;
pub const MARK_SIZE_PX: f64 = metrics::TypeStep::Body.px() as f64;
pub const COUNT_MARK_BOX_PX: i32 = metrics::TypeStep::Caption.px() as i32;
pub const COUNT_MARK_SIZE_PX: f64 = metrics::TypeStep::Caption.px() as f64;
pub const SELECTION_EDGE_WIDTH_PX: i32 = metrics::list_drawer::SELECTION_EDGE_WIDTH_PX as i32;
pub const DIVIDER_HIT_HEIGHT_PX: i32 = metrics::list_drawer::DIVIDER_HIT_HEIGHT_PX as i32;
pub const MINIMUM_HEIGHT_PX: i32 = metrics::list_drawer::MINIMUM_HEIGHT_PX as i32;
pub const DEFAULT_SHARE: f64 = metrics::list_drawer::DEFAULT_SHARE;
pub const MINIMUM_SHARE: f64 = metrics::list_drawer::MINIMUM_SHARE;
pub const MAXIMUM_SHARE: f64 = metrics::list_drawer::MAXIMUM_SHARE;

const VIEW_LIST: u8 = 0;
const VIEW_DIFF: u8 = 1;
const VIEW_OUTPUT: u8 = 2;

const FLAG_LAST_CHILD: u8 = 0x01;
const FLAG_SELECTED: u8 = 0x02;

const COMPACT_HEADER_WIDTH_PX: i32 = 760;
const DEFAULT_MEASURE_WIDTH_PX: i32 = 1200;
const READABLE_CONTRAST_MIN: f64 = 4.5;

/// Shared column widths computed once across all list rows (`TasksDrawerColumns` in `TasksDrawerView.swift:741-787`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DrawerColumns {
    pub leading_width: i32,
    pub branch_width: i32,
    pub age_width: i32,
    pub action_width: i32,
    pub inline_actions: bool,
    pub stacked: bool,
}

/// Computes shared list column widths for `rows` at `width`, matching `TasksDrawerColumns`.
pub fn compute_columns(
    rows: &[TasksDrawerRow],
    width: i32,
    measure_small: &dyn Fn(&str) -> i32,
    measure_mono: &dyn Fn(&str) -> i32,
    measure_action_key: &dyn Fn(&str) -> i32,
) -> DrawerColumns {
    let branch_width = measure_mono("└─");
    let age_width = rows
        .iter()
        .map(|row| measure_small(checked_text(&row.age).as_ref()))
        .max()
        .unwrap_or(0);
    let measured_state_width = rows
        .iter()
        .map(|row| measure_small(checked_text(&row.words).as_ref()))
        .max()
        .unwrap_or(0);
    let minimum_state_width = rows
        .iter()
        .filter_map(|row| SpineState::from_wire(row.state).map(|s| measure_small(s.token().word)))
        .max()
        .unwrap_or(0);

    let mut action_width = 0i32;
    let xl = metrics::spacing::XL as i32;
    let md = metrics::spacing::MD as i32;
    let sm = metrics::spacing::SM as i32;
    let side_inset = metrics::list_drawer::SIDE_INSET_PX as i32;

    for row in rows {
        let selected = row.flags & FLAG_SELECTED != 0;
        if selected && !row.detail.is_empty() {
            continue;
        }
        let mut w = 0i32;
        for hint in &row.actions {
            if w > 0 {
                w = w.saturating_add(xl);
            }
            w = w.saturating_add(measure_small(checked_text(&hint.label).as_ref()));
            w = w.saturating_add(md);
            w = w.saturating_add(measure_action_key(checked_text(&hint.key).as_ref()));
        }
        action_width = action_width.max(w);
    }

    let body_width = (width - 2 * side_inset).max(0);
    let has_children = rows.iter().any(|r| r.depth > 0);
    let mark_inset = MARK_BOX_PX + sm + if has_children { branch_width + sm } else { 0 };
    let minimum_leading = mark_inset + (metrics::TypeStep::Emphasis.px() as i32) * 3;
    let stack_leading = mark_inset + (metrics::TypeStep::Emphasis.px() as i32) * 25;
    let trailing_width = age_width + 2 * xl;
    let ideal_leading = (f64::from(body_width) * 0.32)
        .round()
        .max(f64::from(minimum_leading)) as i32;
    let state_width = measured_state_width
        .min((body_width - ideal_leading - trailing_width).max(minimum_state_width));
    let action_space = if action_width > 0 {
        action_width + xl
    } else {
        0
    };
    let stacked = body_width < stack_leading + minimum_state_width + trailing_width;
    let inline_actions =
        !stacked && body_width >= ideal_leading + state_width + trailing_width + action_space;
    let reserved = state_width + trailing_width + if inline_actions { action_space } else { 0 };
    let leading_width = ideal_leading
        .min(body_width - reserved)
        .max(minimum_leading);

    DrawerColumns {
        leading_width,
        branch_width,
        age_width,
        action_width: if inline_actions { action_width } else { 0 },
        inline_actions,
        stacked,
    }
}

/// WCAG 2.1 relative luminance for `Rgb`.
fn relative_luminance(rgb: Rgb) -> f64 {
    fn linear(c: u8) -> f64 {
        let v = f64::from(c) / 255.0;
        if v <= 0.04045 {
            v / 12.92
        } else {
            ((v + 0.055) / 1.055).powf(2.4)
        }
    }
    0.2126 * linear(rgb.0) + 0.7152 * linear(rgb.1) + 0.0722 * linear(rgb.2)
}

/// WCAG contrast ratio between `fg` and `bg`.
pub fn contrast_ratio(fg: Rgb, bg: Rgb) -> f64 {
    let f = relative_luminance(fg);
    let b = relative_luminance(bg);
    (f.max(b) + 0.05) / (f.min(b) + 0.05)
}

/// Picks the `@minga_*` CSS role class for small text on `@minga_surface_raised`, falling back to `.minga-tasks-readable` (`@minga_text`) when contrast is below 4.5:1 (`TasksDrawerColors.readable` in `TasksDrawerView.swift:840-860`).
pub fn readable_role_class(roles: &RoleColors, preferred: ColorRole) -> String {
    let bg = roles.get(ColorRole::SurfaceRaised);
    let fg = roles.get(preferred);
    if contrast_ratio(fg, bg) >= READABLE_CONTRAST_MIN {
        format!("minga-role-{}", preferred.id())
    } else {
        "minga-tasks-readable".to_string()
    }
}

fn state_edge_class(state: Option<SpineState>) -> &'static str {
    match state {
        Some(SpineState::Working) => "minga-tasks-edge-minga",
        Some(SpineState::NeedsYou) => "minga-tasks-edge-needs_you",
        Some(SpineState::Waiting | SpineState::Stopped) => "minga-tasks-edge-waiting",
        Some(SpineState::Failed) => "minga-tasks-edge-failure",
        Some(SpineState::Done) => "minga-tasks-edge-done",
        None => "minga-tasks-edge-muted",
    }
}

/// Builds a `box_px` x `box_px` `DrawingArea` for a `SpineState` mark (`docs/design/marks.md`).
/// The `Orbit` mark rotates 360 deg/s when `gtk-enable-animations` is on, and pauses at 0 deg under Reduce Motion.
pub fn build_state_mark(state: SpineState, box_px: i32, mark_px: f64) -> gtk::DrawingArea {
    let token = state.token();
    let role_class = format!("minga-role-{}", token.role.id());
    let area = gtk::DrawingArea::builder()
        .content_width(box_px)
        .content_height(box_px)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Img)
        .css_classes([role_class.as_str()])
        .build();
    area.update_property(&[gtk::accessible::Property::Label(token.accessibility_label)]);

    let angle = Rc::new(Cell::new(0.0_f64));
    let shape = token.shape;

    if shape == StateShape::Orbit {
        let tick_id: Rc<RefCell<Option<gtk::TickCallbackId>>> = Rc::new(RefCell::new(None));
        let sync_motion = {
            let area_weak = area.downgrade();
            let angle = Rc::clone(&angle);
            let tick_id = Rc::clone(&tick_id);
            Rc::new(move |reduced: bool| {
                let Some(widget) = area_weak.upgrade() else {
                    return;
                };
                if reduced {
                    if let Some(id) = tick_id.borrow_mut().take() {
                        id.remove();
                    }
                    angle.set(0.0);
                    widget.queue_draw();
                } else if tick_id.borrow().is_none() {
                    let angle_tick = Rc::clone(&angle);
                    let id = widget.add_tick_callback(move |w, clock| {
                        if style::motion::reduce_motion() {
                            angle_tick.set(0.0);
                            w.queue_draw();
                            return glib::ControlFlow::Continue;
                        }
                        let us = clock.frame_time();
                        let phase = (us.rem_euclid(1_000_000) as f64) / 1_000_000.0;
                        angle_tick.set(phase * TAU);
                        w.queue_draw();
                        glib::ControlFlow::Continue
                    });
                    *tick_id.borrow_mut() = Some(id);
                }
            })
        };

        sync_motion(style::motion::reduce_motion());

        let watch_cb = Rc::clone(&sync_motion);
        if let Some(handler_id) = style::motion::watch_reduce_motion(move |reduced| {
            watch_cb(reduced);
        }) {
            let handler_cell = Rc::new(RefCell::new(Some(handler_id)));
            let tick_cleanup = Rc::clone(&tick_id);
            area.connect_destroy(move |_| {
                if let Some(id) = tick_cleanup.borrow_mut().take() {
                    id.remove();
                }
                if let Some(handler) = handler_cell.borrow_mut().take()
                    && let Some(settings) = gtk::Settings::default()
                {
                    settings.disconnect(handler);
                }
            });
        }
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
        let half = (mark_px / 2.0).min(f64::from(width.min(height)) / 2.0 - 0.5);
        match shape {
            StateShape::Orbit => {
                cr.set_source_rgba(r, g, b, a);
                cr.set_line_width(1.5);
                cr.set_line_cap(cairo::LineCap::Round);
                let start = -FRAC_PI_2 + angle_draw.get();
                let end = start + 0.7 * TAU;
                cr.arc(cx, cy, (half - 0.75).max(1.0), start, end);
                let _ = cr.stroke();
            }
            StateShape::HaloDot => {
                cr.set_source_rgba(r, g, b, a * 0.45);
                cr.set_line_width(1.0);
                cr.arc(cx, cy, (half - 0.5).max(1.0), 0.0, TAU);
                let _ = cr.stroke();
                cr.set_source_rgba(r, g, b, a);
                let inner = (half - f64::from(metrics::spacing::HAIRLINE)).max(1.0);
                cr.arc(cx, cy, inner, 0.0, TAU);
                let _ = cr.fill();
            }
            StateShape::HollowDot => {
                cr.set_source_rgba(r, g, b, a);
                cr.set_line_width(1.5);
                cr.arc(cx, cy, (half - 0.75).max(1.0), 0.0, TAU);
                let _ = cr.stroke();
            }
            StateShape::CircledCross => {
                cr.set_source_rgba(r, g, b, a);
                style::stroke_failure_mark(cr, cx, cy, half.max(1.0));
            }
            StateShape::SolidDot => {
                cr.set_source_rgba(r, g, b, a);
                cr.arc(cx, cy, half.max(1.0), 0.0, TAU);
                let _ = cr.fill();
            }
        }
    });
    area
}

/// Flow-wrapping container for action controls (`TasksActionFlow` in `TasksDrawerView.swift:790-831`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct FlowRect {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
}

fn arrange_actions(
    sizes: &[(i32, i32)],
    max_width: i32,
    h_spacing: i32,
    v_spacing: i32,
) -> ((i32, i32), Vec<FlowRect>) {
    let width = max_width.max(1);
    let mut rects = Vec::with_capacity(sizes.len());
    let mut x = 0i32;
    let mut y = 0i32;
    let mut line_h = 0i32;
    let mut used_w = 0i32;
    for &(w, h) in sizes {
        let w = w.min(width).max(0);
        let h = h.max(0);
        if x > 0 && x.saturating_add(h_spacing).saturating_add(w) > width {
            y = y.saturating_add(line_h).saturating_add(v_spacing);
            x = 0;
            line_h = 0;
        }
        if x > 0 {
            x = x.saturating_add(h_spacing);
        }
        rects.push(FlowRect {
            x,
            y,
            width: w,
            height: h,
        });
        x = x.saturating_add(w);
        used_w = used_w.max(x);
        line_h = line_h.max(h);
    }
    ((used_w, y.saturating_add(line_h)), rects)
}

mod action_flow_imp {
    use super::*;

    #[derive(Default)]
    pub struct ActionFlow {
        pub(super) h_spacing: Cell<i32>,
        pub(super) v_spacing: Cell<i32>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for ActionFlow {
        const NAME: &'static str = "MingaTasksActionFlow";
        type Type = super::ActionFlow;
        type ParentType = gtk::Widget;

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-tasks-action-flow");
            klass.set_accessible_role(gtk::AccessibleRole::Group);
        }
    }

    impl ObjectImpl for ActionFlow {
        fn dispose(&self) {
            while let Some(child) = self.obj().first_child() {
                child.unparent();
            }
        }
    }

    impl WidgetImpl for ActionFlow {
        fn request_mode(&self) -> gtk::SizeRequestMode {
            gtk::SizeRequestMode::HeightForWidth
        }

        fn measure(&self, orientation: gtk::Orientation, for_size: i32) -> (i32, i32, i32, i32) {
            let children = self.obj().children();
            if children.is_empty() {
                return (0, 0, -1, -1);
            }
            let h_gap = self.h_spacing.get();
            let v_gap = self.v_spacing.get();
            match orientation {
                gtk::Orientation::Horizontal => {
                    let mut min_w = 0i32;
                    let mut nat_w = 0i32;
                    for (idx, child) in children.iter().enumerate() {
                        let (c_min, c_nat, _, _) = child.measure(gtk::Orientation::Horizontal, -1);
                        min_w = min_w.max(c_min);
                        if idx > 0 {
                            nat_w = nat_w.saturating_add(h_gap);
                        }
                        nat_w = nat_w.saturating_add(c_nat);
                    }
                    (min_w, nat_w.max(min_w), -1, -1)
                }
                gtk::Orientation::Vertical => {
                    let width = if for_size < 0 { i32::MAX } else { for_size };
                    let sizes: Vec<(i32, i32)> = children
                        .iter()
                        .map(|child| {
                            let (c_min, c_nat, _, _) =
                                child.measure(gtk::Orientation::Horizontal, -1);
                            let cw = c_nat.min(width).max(c_min.min(width));
                            let (_, ch, _, _) = child.measure(gtk::Orientation::Vertical, cw);
                            (cw, ch)
                        })
                        .collect();
                    let ((_, total_h), _) = arrange_actions(&sizes, width, h_gap, v_gap);
                    (total_h, total_h, -1, -1)
                }
                _ => (0, 0, -1, -1),
            }
        }

        fn size_allocate(&self, width: i32, _height: i32, _baseline: i32) {
            let children = self.obj().children();
            if children.is_empty() {
                return;
            }
            let h_gap = self.h_spacing.get();
            let v_gap = self.v_spacing.get();
            let sizes: Vec<(i32, i32)> = children
                .iter()
                .map(|child| {
                    let (c_min, c_nat, _, _) = child.measure(gtk::Orientation::Horizontal, -1);
                    let cw = c_nat.min(width).max(c_min.min(width));
                    let (_, ch, _, _) = child.measure(gtk::Orientation::Vertical, cw);
                    (cw, ch)
                })
                .collect();
            let (_, rects) = arrange_actions(&sizes, width, h_gap, v_gap);
            for (child, rect) in children.iter().zip(rects) {
                child.size_allocate(
                    &gtk::Allocation::new(rect.x, rect.y, rect.width, rect.height),
                    -1,
                );
            }
        }
    }
}

glib::wrapper! {
    pub struct ActionFlow(ObjectSubclass<action_flow_imp::ActionFlow>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl ActionFlow {
    pub fn new(h_spacing: i32, v_spacing: i32) -> ActionFlow {
        let obj: ActionFlow = glib::Object::new();
        obj.imp().h_spacing.set(h_spacing);
        obj.imp().v_spacing.set(v_spacing);
        obj
    }

    pub fn append(&self, child: &impl IsA<gtk::Widget>) {
        child.set_parent(self);
    }

    fn children(&self) -> Vec<gtk::Widget> {
        let mut items = Vec::new();
        let mut cur = self.first_child();
        while let Some(child) = cur {
            cur = child.next_sibling();
            items.push(child);
        }
        items
    }
}

type WidthCallback = Box<dyn Fn(i32)>;

mod frame_imp {
    use super::*;

    pub struct TasksDrawerFrame {
        pub(super) content: RefCell<Option<gtk::Widget>>,
        pub(super) available_height: Cell<i32>,
        pub(super) height_share: Cell<f64>,
        pub(super) last_width: Cell<i32>,
        pub(super) on_width_change: RefCell<Option<WidthCallback>>,
    }

    impl Default for TasksDrawerFrame {
        fn default() -> Self {
            TasksDrawerFrame {
                content: RefCell::new(None),
                available_height: Cell::new(0),
                height_share: Cell::new(DEFAULT_SHARE),
                last_width: Cell::new(0),
                on_width_change: RefCell::new(None),
            }
        }
    }

    #[glib::object_subclass]
    impl ObjectSubclass for TasksDrawerFrame {
        const NAME: &'static str = "MingaTasksDrawerFrame";
        type Type = super::TasksDrawerFrame;
        type ParentType = gtk::Widget;

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-tasks-drawer");
            klass.set_accessible_role(gtk::AccessibleRole::Region);
        }
    }

    impl ObjectImpl for TasksDrawerFrame {
        fn dispose(&self) {
            while let Some(child) = self.obj().first_child() {
                child.unparent();
            }
        }
    }

    impl WidgetImpl for TasksDrawerFrame {
        fn request_mode(&self) -> gtk::SizeRequestMode {
            gtk::SizeRequestMode::ConstantSize
        }

        fn measure(&self, orientation: gtk::Orientation, for_size: i32) -> (i32, i32, i32, i32) {
            let Some(content) = self.content.borrow().clone() else {
                return (0, 0, -1, -1);
            };
            match orientation {
                gtk::Orientation::Horizontal => {
                    let (_c_min, c_nat, _, _) = content.measure(orientation, for_size);
                    (0, c_nat, -1, -1)
                }
                gtk::Orientation::Vertical => {
                    let (c_min, c_nat, _, _) = content.measure(orientation, for_size);
                    let target = self.obj().target_height();
                    if target > 0 {
                        let min_h = MINIMUM_HEIGHT_PX
                            .min(target)
                            .min(c_min.max(MINIMUM_HEIGHT_PX));
                        (min_h, target, -1, -1)
                    } else {
                        let nat = c_nat.max(MINIMUM_HEIGHT_PX);
                        let min_h = c_min.min(nat);
                        (min_h, nat, -1, -1)
                    }
                }
                _ => (0, 0, -1, -1),
            }
        }

        fn size_allocate(&self, width: i32, height: i32, _baseline: i32) {
            if let Some(content) = self.content.borrow().as_ref() {
                let (c_min, _, _, _) = content.measure(gtk::Orientation::Horizontal, -1);
                let _ = content.measure(gtk::Orientation::Vertical, width.max(c_min));
                content.size_allocate(&gtk::Allocation::new(0, 0, width, height), -1);
            }
            if width > 0
                && self.last_width.replace(width) != width
                && let Some(cb) = self.on_width_change.borrow().as_ref()
            {
                cb(width);
            }
        }
    }
}

glib::wrapper! {
    pub struct TasksDrawerFrame(ObjectSubclass<frame_imp::TasksDrawerFrame>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl TasksDrawerFrame {
    pub fn new(content: &impl IsA<gtk::Widget>) -> TasksDrawerFrame {
        let obj: TasksDrawerFrame = glib::Object::new();
        content.set_parent(&obj);
        *obj.imp().content.borrow_mut() = Some(content.clone().upcast());
        obj
    }

    pub fn set_available_height(&self, height: i32) {
        let height = height.max(0);
        if self.imp().available_height.replace(height) != height {
            self.queue_resize();
        }
    }

    pub fn available_height(&self) -> i32 {
        self.imp().available_height.get()
    }

    pub fn set_height_share(&self, share: f64) {
        let clamped = share.clamp(MINIMUM_SHARE, MAXIMUM_SHARE);
        if (self.imp().height_share.get() - clamped).abs() > f64::EPSILON {
            self.imp().height_share.set(clamped);
            self.queue_resize();
        }
    }

    pub fn height_share(&self) -> f64 {
        self.imp().height_share.get()
    }

    pub fn target_height(&self) -> i32 {
        let avail = self.available_height();
        if avail > 0 {
            let share = self.height_share().clamp(MINIMUM_SHARE, MAXIMUM_SHARE);
            ((f64::from(avail) * share).round() as i32)
                .max(MINIMUM_HEIGHT_PX)
                .min(avail)
        } else {
            0
        }
    }

    pub fn last_width(&self) -> i32 {
        self.imp().last_width.get()
    }

    fn set_on_width_change(&self, cb: impl Fn(i32) + 'static) {
        *self.imp().on_width_change.borrow_mut() = Some(Box::new(cb));
    }
}

struct InnerState {
    drawer: Option<GuiTasksDrawer>,
    roles: RoleColors,
    last_columns: Option<DrawerColumns>,
    last_compact_header: Option<bool>,
    relayout_queued: bool,
    selected_detail_box: Option<gtk::Box>,
    diff_title_box: Option<gtk::Box>,
}

struct RenderedDrawer {
    columns: Option<DrawerColumns>,
    compact: bool,
    selected_detail_box: Option<gtk::Box>,
    diff_title_box: Option<gtk::Box>,
}

struct ViewportContext<'a> {
    frame: &'a TasksDrawerFrame,
    body_scroll: &'a gtk::ScrolledWindow,
    body_box: &'a gtk::Box,
}

#[derive(Clone)]
struct ViewportFitProbe {
    frame: glib::WeakRef<TasksDrawerFrame>,
    header_box: glib::WeakRef<gtk::Box>,
    body_scroll: glib::WeakRef<gtk::ScrolledWindow>,
    body_box: glib::WeakRef<gtk::Box>,
    target: Option<glib::WeakRef<gtk::Box>>,
    prompt: Option<glib::WeakRef<gtk::Label>>,
    is_diff: bool,
}

impl ViewportFitProbe {
    fn for_widget(ctx: &ViewportContext<'_>, target: Option<&gtk::Box>, is_diff: bool) -> Self {
        Self {
            frame: ctx.frame.downgrade(),
            header_box: glib::WeakRef::new(),
            body_scroll: ctx.body_scroll.downgrade(),
            body_box: ctx.body_box.downgrade(),
            target: target.map(ObjectExt::downgrade),
            prompt: None,
            is_diff,
        }
    }

    fn for_prompt(frame: &TasksDrawerFrame, header_box: &gtk::Box, prompt: &gtk::Label) -> Self {
        Self {
            frame: frame.downgrade(),
            header_box: header_box.downgrade(),
            body_scroll: glib::WeakRef::new(),
            body_box: glib::WeakRef::new(),
            target: None,
            prompt: Some(prompt.downgrade()),
            is_diff: false,
        }
    }

    fn fits(&self) -> bool {
        let Some(frame) = self.frame.upgrade() else {
            return false;
        };
        if !frame.is_visible() || !frame.is_mapped() {
            return false;
        }
        if let Some(prompt_weak) = self.prompt.as_ref() {
            let (Some(header_box), Some(prompt)) =
                (self.header_box.upgrade(), prompt_weak.upgrade())
            else {
                return false;
            };
            return prompt_fits_frame(&frame, &header_box, &prompt);
        }
        let (Some(body_scroll), Some(body_box), Some(target_weak)) = (
            self.body_scroll.upgrade(),
            self.body_box.upgrade(),
            self.target.as_ref(),
        ) else {
            return false;
        };
        let Some(target) = target_weak.upgrade() else {
            return false;
        };
        widget_fits_viewport(&frame, &body_scroll, &body_box, &target, self.is_diff)
    }
}

/// Native GTK4 Tasks Drawer surface (`SurfaceKind::TasksDrawer`).
pub struct TasksDrawer {
    frame: TasksDrawerFrame,
    header_box: gtk::Box,
    body_scroll: gtk::ScrolledWindow,
    body_box: gtk::Box,
    prompt_label: gtk::Label,
    sink: IntentSink,
    inner: Rc<RefCell<InnerState>>,
}

impl TasksDrawer {
    pub fn new(sink: IntentSink) -> TasksDrawer {
        let content_overlay = gtk::Overlay::builder().hexpand(true).vexpand(true).build();

        let column = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .vexpand(true)
            .css_classes(["minga-tasks-column"])
            .build();

        let header_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::list_drawer::HEADER_GAP_PX as i32)
            .hexpand(true)
            .valign(gtk::Align::Center)
            .css_classes(["minga-tasks-header"])
            .build();

        let header_scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::External)
            .vscrollbar_policy(gtk::PolicyType::Never)
            .propagate_natural_height(true)
            .propagate_natural_width(false)
            .hexpand(true)
            .child(&header_box)
            .build();

        let body_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .css_classes(["minga-tasks-body"])
            .build();

        let body_scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_height(false)
            .hexpand(true)
            .vexpand(true)
            .child(&body_box)
            .build();

        let prompt_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .hexpand(true)
            .visible(false)
            .css_classes(["minga-tasks-prompt"])
            .build();

        column.append(&header_scroll);
        column.append(&body_scroll);
        column.append(&prompt_label);
        content_overlay.set_child(Some(&column));

        let divider_hit = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .hexpand(true)
            .valign(gtk::Align::Start)
            .css_classes(["minga-tasks-divider-hit"])
            .build();
        divider_hit.set_cursor_from_name(Some("ns-resize"));
        divider_hit.set_accessible_role(gtk::AccessibleRole::Separator);
        divider_hit.update_property(&[gtk::accessible::Property::Label("Resize tasks drawer")]);
        content_overlay.add_overlay(&divider_hit);

        let frame = TasksDrawerFrame::new(&content_overlay);
        frame.add_css_class("minga-tasks-drawer");
        frame.set_visible(false);
        frame.set_hexpand(true);
        frame.set_vexpand(false);
        frame.update_property(&[gtk::accessible::Property::Label("Tasks")]);

        // Background click focuses the drawer (`TasksDrawerView.swift:95`).
        let bg_click = gtk::GestureClick::builder().button(1).build();
        let bg_sink = sink.clone();
        bg_click.connect_released(move |gesture, _n, _x, _y| {
            gesture.set_state(gtk::EventSequenceState::Claimed);
            send_click(&bg_sink, b"", b"focus", 0, false);
        });
        body_box.add_controller(bg_click);

        // Divider drag & double-click resize (`TasksDrawerView.swift:210-221`).
        let drag_start_share: Rc<Cell<Option<f64>>> = Rc::new(Cell::new(None));
        let drag = gtk::GestureDrag::builder().button(1).build();
        {
            let frame_weak = frame.downgrade();
            let drag_start = Rc::clone(&drag_start_share);
            drag.connect_drag_begin(move |_, _, _| {
                if let Some(frame) = frame_weak.upgrade() {
                    drag_start.set(Some(frame.height_share()));
                }
            });
        }
        {
            let frame_weak = frame.downgrade();
            let drag_start = Rc::clone(&drag_start_share);
            drag.connect_drag_update(move |_, _dx, dy| {
                let Some(frame) = frame_weak.upgrade() else {
                    return;
                };
                let avail = frame.available_height();
                if avail <= 0 {
                    return;
                }
                let start = drag_start.get().unwrap_or_else(|| frame.height_share());
                frame.set_height_share(start - dy / f64::from(avail));
            });
        }
        {
            let drag_start = Rc::clone(&drag_start_share);
            drag.connect_drag_end(move |_, _, _| {
                drag_start.set(None);
            });
        }
        divider_hit.add_controller(drag);

        let double_click = gtk::GestureClick::builder().button(1).build();
        {
            let frame_weak = frame.downgrade();
            double_click.connect_released(move |_, n_press, _, _| {
                if n_press == 2
                    && let Some(frame) = frame_weak.upgrade()
                {
                    frame.set_height_share(DEFAULT_SHARE);
                }
            });
        }
        divider_hit.add_controller(double_click);

        let inner = Rc::new(RefCell::new(InnerState {
            drawer: None,
            roles: RoleColors::default(),
            last_columns: None,
            last_compact_header: None,
            relayout_queued: false,
            selected_detail_box: None,
            diff_title_box: None,
        }));

        let drawer = TasksDrawer {
            frame: frame.clone(),
            header_box,
            body_scroll,
            body_box,
            prompt_label,
            sink,
            inner,
        };

        let inner_weak = Rc::downgrade(&drawer.inner);
        let frame_weak = frame.downgrade();
        let header_weak = drawer.header_box.downgrade();
        let body_weak = drawer.body_box.downgrade();
        let scroll_weak = drawer.body_scroll.downgrade();
        let prompt_weak = drawer.prompt_label.downgrade();
        let sink_clone = drawer.sink.clone();
        frame.set_on_width_change(move |width| {
            let Some(inner_rc) = inner_weak.upgrade() else {
                return;
            };
            if inner_rc.borrow().relayout_queued {
                return;
            }
            let needs_relayout = {
                let state = inner_rc.borrow();
                let Some(d) = state.drawer.as_ref() else {
                    return;
                };
                let compact = width < COMPACT_HEADER_WIDTH_PX;
                let header_changed = state.last_compact_header != Some(compact);
                let cols_changed = if d.view == VIEW_LIST && d.has_empty == 0 {
                    frame_weak.upgrade().is_some_and(|f| {
                        let next_cols = measure_drawer_columns(&f, &d.rows, width);
                        state.last_columns != Some(next_cols)
                    })
                } else {
                    false
                };
                header_changed || cols_changed
            };
            if !needs_relayout {
                return;
            }
            inner_rc.borrow_mut().relayout_queued = true;
            let inner_rc = Rc::clone(&inner_rc);
            let frame_weak = frame_weak.clone();
            let header_weak = header_weak.clone();
            let body_weak = body_weak.clone();
            let scroll_weak = scroll_weak.clone();
            let prompt_weak = prompt_weak.clone();
            let sink = sink_clone.clone();
            glib::idle_add_local_once(move || {
                let Some(frame) = frame_weak.upgrade() else {
                    return;
                };
                let (Some(header_box), Some(body_box), Some(body_scroll), Some(prompt_label)) = (
                    header_weak.upgrade(),
                    body_weak.upgrade(),
                    scroll_weak.upgrade(),
                    prompt_weak.upgrade(),
                ) else {
                    return;
                };
                inner_rc.borrow_mut().relayout_queued = false;
                let (drawer_opt, roles) = {
                    let state = inner_rc.borrow();
                    (state.drawer.clone(), state.roles.clone())
                };
                if let Some(d) = drawer_opt {
                    let rendered = render_drawer_widgets(
                        &frame,
                        &header_box,
                        &body_scroll,
                        &body_box,
                        &prompt_label,
                        &d,
                        &roles,
                        &sink,
                    );
                    let mut state = inner_rc.borrow_mut();
                    state.last_columns = rendered.columns;
                    state.last_compact_header = Some(rendered.compact);
                    state.selected_detail_box = rendered.selected_detail_box;
                    state.diff_title_box = rendered.diff_title_box;
                }
            });
        });

        drawer
    }

    /// Reports the column height available above the modeline so the drawer keeps its 40% share (minimum 96 px).
    pub fn set_available_height(&self, height: i32) {
        self.frame.set_available_height(height);
    }

    /// Returns the current height share of the drawer (`0.15..=0.70`, default `0.40`).
    pub fn height_share(&self) -> f64 {
        self.frame.height_share()
    }

    /// Sets the height share (`0.15..=0.70`).
    pub fn set_height_share(&self, share: f64) {
        self.frame.set_height_share(share);
    }

    /// Whether the drawer is currently open.
    pub fn is_open(&self) -> bool {
        self.frame.is_visible()
    }

    /// Whether the request for `offer` is currently drawn whole on screen (for keyboard approval offers).
    pub fn request_visible(&self, offer: u64) -> bool {
        if offer == 0 || !self.frame.is_visible() || !self.frame.is_mapped() {
            return false;
        }
        let state = self.inner.borrow();
        let Some(drawer) = state.drawer.as_ref() else {
            return false;
        };
        if matches!(drawer.view, VIEW_LIST | VIEW_DIFF)
            && !drawer.prompt.is_empty()
            && drawer.focused != 0
            && self.prompt_label.is_visible()
        {
            return drawer.key_offer == offer
                && prompt_fits_frame(&self.frame, &self.header_box, &self.prompt_label);
        }
        if drawer.view == VIEW_DIFF {
            if drawer.key_offer != offer || drawer.view_title.is_empty() {
                return false;
            }
            return state.diff_title_box.as_ref().is_some_and(|title_box| {
                widget_fits_viewport(
                    &self.frame,
                    &self.body_scroll,
                    &self.body_box,
                    title_box,
                    true,
                )
            });
        }
        if drawer.view == VIEW_LIST {
            let matches_row = drawer.rows.iter().any(|row| {
                (row.flags & FLAG_SELECTED != 0)
                    && row.approval_offer == offer
                    && !row.detail.is_empty()
                    && drawer.prompt.is_empty()
            });
            if !matches_row {
                return false;
            }
            return state
                .selected_detail_box
                .as_ref()
                .is_some_and(|detail_box| {
                    widget_fits_viewport(
                        &self.frame,
                        &self.body_scroll,
                        &self.body_box,
                        detail_box,
                        false,
                    )
                });
        }
        false
    }

    /// Updates the drawer directly with a `GuiTasksDrawer` payload and `RoleColors` (primarily for tests).
    pub fn set_drawer(&self, drawer: Option<&GuiTasksDrawer>, roles: Option<&RoleColors>) {
        let next_roles = roles.cloned().unwrap_or_default();
        let next_drawer = drawer.filter(|d| d.visible != 0).cloned();
        let unchanged = {
            let state = self.inner.borrow();
            state.drawer == next_drawer && state.roles == next_roles
        };
        if unchanged {
            return;
        }

        let Some(d) = next_drawer else {
            let mut state = self.inner.borrow_mut();
            state.drawer = None;
            state.roles = next_roles;
            state.last_columns = None;
            state.last_compact_header = None;
            state.selected_detail_box = None;
            state.diff_title_box = None;
            drop(state);
            self.frame.set_visible(false);
            self.frame.remove_css_class("minga-tasks-focused");
            clear_box(&self.header_box);
            clear_box(&self.body_box);
            self.prompt_label.set_visible(false);
            self.prompt_label.set_label("");
            return;
        };

        let rendered = render_drawer_widgets(
            &self.frame,
            &self.header_box,
            &self.body_scroll,
            &self.body_box,
            &self.prompt_label,
            &d,
            &next_roles,
            &self.sink,
        );
        let mut state = self.inner.borrow_mut();
        state.drawer = Some(d);
        state.roles = next_roles;
        state.last_columns = rendered.columns;
        state.last_compact_header = Some(rendered.compact);
        state.selected_detail_box = rendered.selected_detail_box;
        state.diff_title_box = rendered.diff_title_box;
    }
}

impl Surface for TasksDrawer {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::TasksDrawer
    }

    fn widget(&self) -> gtk::Widget {
        self.frame.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        let theme = model.committed.theme();
        let roles = if theme.colors().is_empty() {
            RoleColors::default()
        } else {
            let fallback = RoleColors::default();
            RoleColors::from_fn(|role| {
                theme
                    .color(role.slot())
                    .map(crate::editor::theme::rgb24)
                    .unwrap_or_else(|| fallback.get(role))
            })
        };
        let drawer = model
            .chrome
            .is_open(SurfaceKind::TasksDrawer)
            .then(|| model.chrome.tasks_drawer())
            .flatten();
        self.set_drawer(drawer, Some(&roles));
    }
}

impl Surface for Rc<TasksDrawer> {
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

fn measure_drawer_columns(
    frame: &TasksDrawerFrame,
    rows: &[TasksDrawerRow],
    width: i32,
) -> DrawerColumns {
    let ctx = frame.pango_context();
    let mut body_desc = ctx.font_description().unwrap_or_default();
    body_desc.set_absolute_size(f64::from(metrics::TypeStep::Body.px()) * f64::from(pango::SCALE));
    let mut mono_desc = pango::FontDescription::from_string("monospace");
    mono_desc.set_absolute_size(f64::from(metrics::TypeStep::Body.px()) * f64::from(pango::SCALE));
    mono_desc.set_weight(pango::Weight::Semibold);
    let mut action_key_desc = pango::FontDescription::from_string("monospace");
    action_key_desc
        .set_absolute_size(f64::from(metrics::TypeStep::Small.px()) * f64::from(pango::SCALE));
    action_key_desc.set_weight(pango::Weight::Semibold);

    let measure_with = |desc: &pango::FontDescription, text: &str| -> i32 {
        if text.is_empty() {
            return 0;
        }
        let layout = pango::Layout::new(&ctx);
        layout.set_font_description(Some(desc));
        layout.set_text(text);
        let (px_w, _) = layout.pixel_size();
        px_w
    };

    compute_columns(
        rows,
        width,
        &|t| measure_with(&body_desc, t),
        &|t| measure_with(&mono_desc, t),
        &|t| measure_with(&action_key_desc, t),
    )
}

#[allow(clippy::too_many_arguments)]
fn render_drawer_widgets(
    frame: &TasksDrawerFrame,
    header_box: &gtk::Box,
    body_scroll: &gtk::ScrolledWindow,
    body_box: &gtk::Box,
    prompt_label: &gtk::Label,
    drawer: &GuiTasksDrawer,
    roles: &RoleColors,
    sink: &IntentSink,
) -> RenderedDrawer {
    let focused = drawer.focused != 0;
    if focused {
        frame.add_css_class("minga-tasks-focused");
    } else {
        frame.remove_css_class("minga-tasks-focused");
    }

    let title_text = checked_text(&drawer.title);
    let label_text = if title_text.is_empty() {
        "Tasks"
    } else {
        title_text.as_ref()
    };
    let summary_desc = drawer_accessible_description(drawer);
    frame.update_property(&[
        gtk::accessible::Property::Label(label_text),
        gtk::accessible::Property::Description(&summary_desc),
    ]);

    let width = {
        let w = frame.last_width();
        if w > 0 { w } else { DEFAULT_MEASURE_WIDTH_PX }
    };
    let compact = width < COMPACT_HEADER_WIDTH_PX;

    let prompt = checked_text(&drawer.prompt);
    if prompt.is_empty() {
        prompt_label.set_visible(false);
        prompt_label.set_label("");
    } else {
        prompt_label.set_label(prompt.as_ref());
        prompt_label.set_visible(true);
    }

    let (cols, selected_detail_box, diff_title_box) =
        render_body(frame, body_scroll, body_box, drawer, roles, width, sink);
    let diff_probe = if drawer.view == VIEW_DIFF && !prompt.is_empty() {
        Some(ViewportFitProbe::for_prompt(
            frame,
            header_box,
            prompt_label,
        ))
    } else {
        diff_title_box.as_ref().map(|title_box| {
            let ctx = ViewportContext {
                frame,
                body_scroll,
                body_box,
            };
            ViewportFitProbe::for_widget(&ctx, Some(title_box), true)
        })
    };
    render_header(header_box, drawer, compact, sink, diff_probe.as_ref());

    frame.set_visible(true);
    RenderedDrawer {
        columns: cols,
        compact,
        selected_detail_box,
        diff_title_box,
    }
}

fn drawer_accessible_description(drawer: &GuiTasksDrawer) -> String {
    if drawer.view == VIEW_DIFF {
        return format!("Approval diff: {}", checked_text(&drawer.view_title));
    }
    if drawer.view == VIEW_OUTPUT {
        return format!("Task output: {}", checked_text(&drawer.view_title));
    }
    if drawer.has_empty != 0 {
        return checked_text(&drawer.empty.title).into_owned();
    }
    let count_parts: Vec<String> = drawer
        .counts
        .iter()
        .filter_map(|c| {
            SpineState::from_wire(c.state).map(|s| format!("{} {}", c.count, s.token().word))
        })
        .collect();
    if count_parts.is_empty() {
        format!("{} tasks", drawer.rows.len())
    } else {
        count_parts.join(", ")
    }
}

fn render_header(
    header_box: &gtk::Box,
    drawer: &GuiTasksDrawer,
    compact: bool,
    sink: &IntentSink,
    diff_probe: Option<&ViewportFitProbe>,
) {
    clear_box(header_box);
    if let Some(scroll) = header_box
        .ancestor(gtk::ScrolledWindow::static_type())
        .and_downcast::<gtk::ScrolledWindow>()
    {
        scroll.set_hscrollbar_policy(if compact {
            gtk::PolicyType::Never
        } else {
            gtk::PolicyType::External
        });
    }
    if compact {
        header_box.set_orientation(gtk::Orientation::Vertical);
        header_box.set_spacing(metrics::spacing::XS as i32);
        header_box.add_css_class("minga-tasks-header-compact");
    } else {
        header_box.set_orientation(gtk::Orientation::Horizontal);
        header_box.set_spacing(metrics::list_drawer::HEADER_GAP_PX as i32);
        header_box.remove_css_class("minga-tasks-header-compact");
    }

    let top_row = if compact {
        gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::list_drawer::HEADER_GAP_PX as i32)
            .hexpand(true)
            .valign(gtk::Align::Center)
            .build()
    } else {
        header_box.clone()
    };

    let title = checked_text(&drawer.title);
    let name = checked_text(&drawer.name);
    if title.is_empty() && !name.is_empty() {
        let name_lbl = gtk::Label::builder()
            .label(name.as_ref())
            .single_line_mode(true)
            .css_classes(["minga-tasks-name", "monospace"])
            .build();
        top_row.append(&name_lbl);
    }

    if !title.is_empty() {
        let title_lbl = gtk::Label::builder()
            .label(title.as_ref())
            .single_line_mode(true)
            .css_classes(["minga-tasks-title"])
            .build();
        top_row.append(&title_lbl);
    }

    let note = checked_text(&drawer.note);
    if !note.is_empty() {
        let note_lbl = gtk::Label::builder()
            .label(note.as_ref())
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-tasks-note"])
            .build();
        top_row.append(&note_lbl);
    }

    if !drawer.counts.is_empty() {
        let counts_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(if compact {
                metrics::spacing::SM as i32
            } else {
                metrics::spacing::LG as i32
            })
            .valign(gtk::Align::Center)
            .build();
        for count in &drawer.counts {
            if let Some(chip) = build_count_chip(count) {
                counts_box.append(&chip);
            }
        }
        top_row.append(&counts_box);
    }

    if compact {
        header_box.append(&top_row);
    } else {
        let spacer = gtk::Box::builder().hexpand(true).build();
        header_box.append(&spacer);
    }

    if (drawer.focused != 0 || drawer.view == VIEW_OUTPUT) && !drawer.hints.is_empty() {
        if compact {
            let hints_flow = gtk::FlowBox::builder()
                .selection_mode(gtk::SelectionMode::None)
                .homogeneous(false)
                .column_spacing(metrics::spacing::SM)
                .row_spacing(metrics::spacing::XS)
                .max_children_per_line(8)
                .min_children_per_line(1)
                .can_focus(false)
                .hexpand(true)
                .css_classes(["minga-tasks-header-hints-flow"])
                .build();
            for hint in &drawer.hints {
                hints_flow.insert(
                    &build_header_hint(hint, drawer, compact, sink, diff_probe),
                    -1,
                );
            }
            header_box.append(&hints_flow);
        } else {
            let hints_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::list_drawer::HEADER_GAP_PX as i32)
                .valign(gtk::Align::Center)
                .build();
            for hint in &drawer.hints {
                hints_box.append(&build_header_hint(hint, drawer, compact, sink, diff_probe));
            }
            header_box.append(&hints_box);
        }
    }
}

fn build_count_chip(count: &TasksDrawerCount) -> Option<gtk::Box> {
    let state = SpineState::from_wire(count.state)?;
    let word = state.token().word;
    let shown = if matches!(state, SpineState::Waiting | SpineState::Stopped) {
        format!("{} {word}", count.count)
    } else {
        format!("{}", count.count)
    };
    let chip = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::XS as i32)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Status)
        .build();
    let accessible = format!("{} {word}", count.count);
    chip.update_property(&[gtk::accessible::Property::Label(&accessible)]);
    chip.set_tooltip_text(Some(&accessible));
    chip.append(&build_state_mark(
        state,
        COUNT_MARK_BOX_PX,
        COUNT_MARK_SIZE_PX,
    ));
    let num = gtk::Label::builder()
        .label(&shown)
        .single_line_mode(true)
        .css_classes(["minga-tasks-count-num"])
        .build();
    chip.append(&num);
    Some(chip)
}

fn build_header_hint(
    hint: &TasksDrawerHint,
    drawer: &GuiTasksDrawer,
    compact: bool,
    sink: &IntentSink,
    diff_probe: Option<&ViewportFitProbe>,
) -> gtk::Widget {
    let key = checked_text(&hint.key);
    let label = checked_text(&hint.label);
    let filter_action = key == "/" || (key == "esc" && label == "Clear filter");
    let show_label = !compact || filter_action || key == "q" || drawer.view == VIEW_OUTPUT;

    let inner = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::MD as i32)
        .valign(gtk::Align::Center)
        .build();

    if show_label && !label.is_empty() {
        let text_lbl = gtk::Label::builder()
            .label(label.as_ref())
            .single_line_mode(true)
            .css_classes([if filter_action {
                "minga-tasks-hint-label-filter"
            } else {
                "minga-tasks-hint-label"
            }])
            .build();
        inner.append(&text_lbl);
    }

    let key_lbl = gtk::Label::builder()
        .label(key.as_ref())
        .single_line_mode(true)
        .css_classes([
            if filter_action {
                "minga-tasks-hint-key-filter"
            } else {
                "minga-tasks-hint-key"
            },
            "monospace",
        ])
        .build();
    inner.append(&key_lbl);

    let click_spec: Option<(&str, u64, bool, &str)> = if drawer.view == VIEW_DIFF
        && !drawer.prompt.is_empty()
        && matches!(key.as_ref(), "y" | "a" | "t" | "l" | "n")
    {
        Some((
            key.as_ref(),
            drawer.key_offer,
            drawer.key_offer != 0,
            label.as_ref(),
        ))
    } else if drawer.view == VIEW_DIFF && key == "esc" {
        Some(("q", 0, false, "Back to the tasks list"))
    } else if drawer.view == VIEW_OUTPUT && matches!(key.as_ref(), "r" | "f" | "↩" | "q") {
        Some((key.as_ref(), drawer.key_offer, false, label.as_ref()))
    } else if key == "q" {
        Some(("q", 0, false, "Close the tasks drawer"))
    } else if filter_action {
        Some((key.as_ref(), 0, false, label.as_ref()))
    } else if key == "c" {
        Some(("c", 0, false, label.as_ref()))
    } else {
        None
    };

    if let Some((action_key, offer, use_diff_probe, acc_label)) = click_spec {
        let btn = gtk::Button::builder()
            .child(&inner)
            .focus_on_click(false)
            .can_focus(false)
            .css_classes(["minga-tasks-hint-btn", "minga-tasks-hint-pill"])
            .build();
        btn.set_cursor_from_name(Some("pointer"));
        btn.update_property(&[gtk::accessible::Property::Label(acc_label)]);
        if !show_label && !label.is_empty() {
            btn.set_tooltip_text(Some(label.as_ref()));
        }
        let sink = sink.clone();
        let action_bytes = action_key.as_bytes().to_vec();
        let probe = use_diff_probe.then(|| diff_probe.cloned()).flatten();
        btn.connect_clicked(move |_| {
            let visible = probe.as_ref().is_some_and(ViewportFitProbe::fits);
            send_click(&sink, b"", &action_bytes, offer, visible);
        });
        btn.upcast()
    } else {
        inner.add_css_class("minga-tasks-hint-pill");
        let acc = format!("{label} {key}");
        inner.update_property(&[gtk::accessible::Property::Label(&acc)]);
        inner.upcast()
    }
}

fn render_body(
    frame: &TasksDrawerFrame,
    body_scroll: &gtk::ScrolledWindow,
    body_box: &gtk::Box,
    drawer: &GuiTasksDrawer,
    roles: &RoleColors,
    width: i32,
    sink: &IntentSink,
) -> (Option<DrawerColumns>, Option<gtk::Box>, Option<gtk::Box>) {
    clear_box(body_box);
    if drawer.view == VIEW_LIST && drawer.has_empty != 0 {
        body_scroll.set_hscrollbar_policy(gtk::PolicyType::Never);
        body_box.append(&build_empty_body(
            &drawer.empty,
            drawer.focused != 0,
            roles,
            sink,
        ));
        return (None, None, None);
    }
    if drawer.view == VIEW_LIST {
        body_scroll.set_hscrollbar_policy(gtk::PolicyType::Never);
        let columns = measure_drawer_columns(frame, &drawer.rows, width);
        let viewport = ViewportContext {
            frame,
            body_scroll,
            body_box,
        };
        let (list, selected_detail_box) = build_rows_list(drawer, &columns, roles, sink, &viewport);
        body_box.append(&list);
        return (Some(columns), selected_detail_box, None);
    }

    body_scroll.set_hscrollbar_policy(gtk::PolicyType::Automatic);
    let (view_widget, diff_title_box) = build_view_body(drawer);
    body_box.append(&view_widget);
    (None, None, diff_title_box)
}

fn build_empty_body(
    empty: &EmptyList,
    focused: bool,
    roles: &RoleColors,
    sink: &IntentSink,
) -> gtk::Box {
    let root = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(0)
        .hexpand(true)
        .css_classes(["minga-tasks-empty"])
        .build();

    let title_row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::SM as i32)
        .build();

    let glyph = checked_text(&empty.glyph);
    if !glyph.is_empty() {
        let glyph_lbl = gtk::Label::builder()
            .label(glyph.as_ref())
            .single_line_mode(true)
            .css_classes(["minga-tasks-empty-title"])
            .build();
        if let Some(state) = SpineState::ALL
            .into_iter()
            .find(|s| s.token().glyph == glyph.as_ref())
        {
            glyph_lbl.add_css_class(&format!("minga-role-{}", state.token().role.id()));
        }
        title_row.append(&glyph_lbl);
    }

    let title = checked_text(&empty.title);
    let title_lbl = gtk::Label::builder()
        .label(title.as_ref())
        .xalign(0.0)
        .wrap(true)
        .wrap_mode(pango::WrapMode::WordChar)
        .css_classes(["minga-tasks-empty-title"])
        .build();
    title_row.append(&title_lbl);
    root.append(&title_row);

    let why = checked_text(&empty.why);
    if !why.is_empty() {
        let why_lbl = gtk::Label::builder()
            .label(why.as_ref())
            .xalign(0.0)
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .css_classes(["minga-tasks-empty-why"])
            .build();
        root.append(&why_lbl);
    }

    if !empty.actions.is_empty() {
        let actions_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::HAIRLINE as i32)
            .css_classes(["minga-tasks-empty-actions"])
            .accessible_role(gtk::AccessibleRole::List)
            .build();
        let key_chars = empty
            .actions
            .iter()
            .map(|a| checked_text(&a.key).chars().count() as i32)
            .max()
            .unwrap_or(0)
            .max(1);

        for (index, action) in empty.actions.iter().enumerate() {
            let selected = index == usize::from(empty.selected);
            actions_box.append(&build_empty_action_row(
                action, key_chars, selected, focused, roles, sink,
            ));
        }
        root.append(&actions_box);
    }

    root
}

fn build_empty_action_row(
    action: &EmptyListAction,
    key_chars: i32,
    selected: bool,
    focused: bool,
    roles: &RoleColors,
    sink: &IntentSink,
) -> gtk::Button {
    let key = checked_text(&action.key);
    let label = checked_text(&action.label);

    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::LG as i32)
        .valign(gtk::Align::Center)
        .build();

    let key_class = if selected {
        "minga-tasks-readable".to_string()
    } else {
        readable_role_class(roles, ColorRole::Focus)
    };
    let key_lbl = gtk::Label::builder()
        .label(key.as_ref())
        .xalign(0.0)
        .width_chars(key_chars)
        .single_line_mode(true)
        .css_classes(["minga-tasks-empty-key", "monospace", key_class.as_str()])
        .build();
    let label_lbl = gtk::Label::builder()
        .label(label.as_ref())
        .xalign(0.0)
        .hexpand(true)
        .single_line_mode(true)
        .ellipsize(pango::EllipsizeMode::End)
        .css_classes(["minga-tasks-empty-label"])
        .build();

    row.append(&key_lbl);
    row.append(&label_lbl);

    let mut classes = vec!["minga-tasks-empty-btn"];
    if selected {
        classes.push(if focused {
            "minga-tasks-empty-selected"
        } else {
            "minga-tasks-empty-unfocused"
        });
    }

    let btn = gtk::Button::builder()
        .child(&row)
        .focus_on_click(false)
        .can_focus(false)
        .css_classes(classes)
        .build();
    btn.set_cursor_from_name(Some("pointer"));
    let acc_label = if key.is_empty() {
        label.to_string()
    } else {
        format!("{label}, {key}")
    };
    btn.update_property(&[gtk::accessible::Property::Label(&acc_label)]);
    btn.update_state(&[gtk::accessible::State::Selected(Some(selected))]);

    let id = checked_text(&action.id).into_owned();
    let sink = sink.clone();
    btn.connect_clicked(move |_| {
        let payload = format!("empty:{id}");
        send_click(&sink, b"", payload.as_bytes(), 0, false);
    });
    btn
}

fn build_rows_list(
    drawer: &GuiTasksDrawer,
    columns: &DrawerColumns,
    roles: &RoleColors,
    sink: &IntentSink,
    viewport: &ViewportContext<'_>,
) -> (gtk::Box, Option<gtk::Box>) {
    let list = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::list_drawer::ROW_GAP_PX as i32)
        .hexpand(true)
        .accessible_role(gtk::AccessibleRole::List)
        .css_classes(["minga-tasks-list"])
        .build();
    list.update_property(&[gtk::accessible::Property::Label("Tasks list")]);

    let prompt_empty = drawer.prompt.is_empty();
    let focused = drawer.focused != 0;
    let mut selected_detail_box = None;

    for row in &drawer.rows {
        let (row_widget, row_detail_box) =
            build_task_row(row, columns, focused, prompt_empty, roles, sink, viewport);
        if selected_detail_box.is_none() {
            selected_detail_box = row_detail_box;
        }
        list.append(&row_widget);
    }
    (list, selected_detail_box)
}

fn build_task_row(
    row: &TasksDrawerRow,
    columns: &DrawerColumns,
    focused: bool,
    prompt_empty: bool,
    roles: &RoleColors,
    sink: &IntentSink,
    viewport: &ViewportContext<'_>,
) -> (gtk::Box, Option<gtk::Box>) {
    let is_last_child = row.flags & FLAG_LAST_CHILD != 0;
    let is_selected = row.flags & FLAG_SELECTED != 0;
    let state = SpineState::from_wire(row.state);
    let expanded = is_selected && !row.detail.is_empty();
    let track_visibility =
        is_selected && prompt_empty && row.approval_offer != 0 && !row.detail.is_empty();

    let mut wrap_classes = vec!["minga-tasks-row-wrap"];
    match state {
        Some(SpineState::NeedsYou) => wrap_classes.push("minga-tasks-row-needs-you"),
        Some(SpineState::Failed) => wrap_classes.push("minga-tasks-row-failed"),
        _ => {}
    }
    if is_selected {
        wrap_classes.push(if focused {
            "minga-tasks-row-selected"
        } else {
            "minga-tasks-row-unfocused"
        });
    }

    let wrap = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(0)
        .hexpand(true)
        .accessible_role(gtk::AccessibleRole::ListItem)
        .css_classes(wrap_classes)
        .build();

    let title = checked_text(&row.title);
    let words = checked_text(&row.words);
    let age = checked_text(&row.age);
    let detail_strings: Vec<String> = row
        .detail
        .iter()
        .map(|l| checked_text(&l.text).into_owned())
        .collect();
    let mut acc_parts = vec![
        title.to_string(),
        state.map_or("", |s| s.token().word).to_string(),
        words.to_string(),
        age.to_string(),
    ];
    acc_parts.extend(detail_strings.iter().cloned());
    let acc_label = acc_parts.join(", ");
    wrap.update_property(&[gtk::accessible::Property::Label(&acc_label)]);
    wrap.update_state(&[gtk::accessible::State::Selected(Some(is_selected))]);

    let marks_edge =
        is_selected || matches!(state, Some(SpineState::NeedsYou | SpineState::Failed));
    let edge = gtk::Box::builder()
        .width_request(SELECTION_EDGE_WIDTH_PX)
        .vexpand(true)
        .css_classes(if marks_edge {
            vec!["minga-tasks-edge", state_edge_class(state)]
        } else {
            vec!["minga-tasks-edge"]
        })
        .build();
    wrap.append(&edge);

    let inner = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(0)
        .hexpand(true)
        .css_classes(["minga-tasks-row-inner"])
        .build();

    let sm = metrics::spacing::SM as i32;
    let xl = metrics::spacing::XL as i32;
    let xs = metrics::spacing::XS as i32;

    let title_inset = MARK_BOX_PX
        + sm
        + if row.depth > 0 {
            columns.branch_width + sm
        } else {
            0
        };

    let title_group = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(sm)
        .valign(gtk::Align::Center)
        .build();
    if !columns.stacked {
        title_group.set_size_request(columns.leading_width, -1);
        title_group.set_hexpand(false);
    } else {
        title_group.set_hexpand(true);
    }

    if row.depth > 0 {
        let branch = if is_last_child { "└─" } else { "├─" };
        let branch_lbl = gtk::Label::builder()
            .label(branch)
            .single_line_mode(true)
            .width_request(columns.branch_width)
            .xalign(0.0)
            .valign(gtk::Align::Start)
            .css_classes(["minga-tasks-branch", "monospace"])
            .build();
        title_group.append(&branch_lbl);
    }

    if let Some(s) = state {
        let mark = build_state_mark(s, MARK_BOX_PX, MARK_SIZE_PX);
        mark.set_valign(if is_selected {
            gtk::Align::Start
        } else {
            gtk::Align::Center
        });
        if is_selected {
            mark.set_margin_top(metrics::spacing::HAIRLINE as i32);
        }
        title_group.append(&mark);
    } else {
        let spacer = gtk::Box::builder()
            .width_request(MARK_BOX_PX)
            .height_request(MARK_BOX_PX)
            .build();
        title_group.append(&spacer);
    }

    let title_lbl = gtk::Label::builder()
        .label(title.as_ref())
        .xalign(0.0)
        .hexpand(true)
        .css_classes(["minga-tasks-row-title"])
        .build();
    if is_selected {
        title_lbl.set_wrap(true);
        title_lbl.set_wrap_mode(pango::WrapMode::WordChar);
    } else {
        title_lbl.set_single_line_mode(true);
        title_lbl.set_ellipsize(pango::EllipsizeMode::End);
        title_lbl.set_tooltip_text(Some(title.as_ref()));
    }
    title_group.append(&title_lbl);

    let words_class = if is_selected {
        "minga-tasks-readable".to_string()
    } else if let Some(s) = state {
        readable_role_class(roles, s.token().role)
    } else {
        "minga-muted".to_string()
    };
    let words_lbl = gtk::Label::builder()
        .label(words.as_ref())
        .xalign(0.0)
        .hexpand(true)
        .css_classes(["minga-tasks-row-words", words_class.as_str()])
        .build();
    if is_selected || state == Some(SpineState::Waiting) {
        words_lbl.set_wrap(true);
        words_lbl.set_wrap_mode(pango::WrapMode::WordChar);
    } else {
        words_lbl.set_single_line_mode(true);
        words_lbl.set_ellipsize(pango::EllipsizeMode::End);
        words_lbl.set_tooltip_text(Some(words.as_ref()));
    }

    let age_lbl = gtk::Label::builder()
        .label(age.as_ref())
        .xalign(1.0)
        .single_line_mode(true)
        .width_request(columns.age_width)
        .css_classes(["minga-tasks-row-age"])
        .build();

    if columns.stacked {
        let top = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .css_classes(["minga-tasks-row-main"])
            .build();
        top.append(&title_group);
        inner.append(&top);

        let meta_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(xl)
            .margin_start(title_inset)
            .css_classes(["minga-tasks-row-main"])
            .build();
        meta_row.append(&words_lbl);
        meta_row.append(&age_lbl);
        inner.append(&meta_row);
    } else {
        let main_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(xl)
            .css_classes(["minga-tasks-row-main"])
            .build();
        main_row.append(&title_group);
        main_row.append(&words_lbl);

        if columns.inline_actions && columns.action_width > 0 {
            let inline_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(xl)
                .width_request(columns.action_width)
                .valign(gtk::Align::Center)
                .build();
            if !expanded {
                for action in &row.actions {
                    inline_box.append(&build_row_action_button(
                        row,
                        action,
                        is_selected,
                        None,
                        false,
                        roles,
                        sink,
                    ));
                }
            }
            main_row.append(&inline_box);
        }

        main_row.append(&age_lbl);
        inner.append(&main_row);
    }

    let detail_box = if expanded {
        let box_w = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(xs)
            .margin_start(title_inset)
            .margin_top(sm)
            .build();
        for line in &detail_strings {
            let line_lbl = gtk::Label::builder()
                .label(line)
                .xalign(0.0)
                .wrap(true)
                .wrap_mode(pango::WrapMode::WordChar)
                .css_classes(["minga-tasks-detail", "monospace"])
                .build();
            box_w.append(&line_lbl);
        }
        inner.append(&box_w);
        Some(box_w)
    } else {
        None
    };

    let visibility_probe = track_visibility
        .then(|| ViewportFitProbe::for_widget(viewport, detail_box.as_ref(), false));

    if (expanded || !columns.inline_actions) && !row.actions.is_empty() {
        let h_gap = if expanded {
            metrics::list_drawer::HEADER_GAP_PX as i32
        } else {
            xl
        };
        let v_gap = if expanded { sm } else { xs };
        let flow = ActionFlow::new(h_gap, v_gap);
        flow.set_margin_start(title_inset);
        flow.set_margin_top(if expanded {
            metrics::spacing::MD as i32
        } else {
            sm
        });
        flow.set_margin_bottom(xs);
        for action in &row.actions {
            flow.append(&build_row_action_button(
                row,
                action,
                is_selected,
                visibility_probe.as_ref(),
                expanded,
                roles,
                sink,
            ));
        }
        inner.append(&flow);
    } else if expanded {
        let pad = gtk::Box::builder().height_request(xs).build();
        inner.append(&pad);
    }

    wrap.append(&inner);

    // Primary click selects the row (`TasksDrawerView.swift:449`).
    let select_click = gtk::GestureClick::builder().button(1).build();
    {
        let sink = sink.clone();
        let row_id = row.id.clone();
        select_click.connect_released(move |gesture, _n, _x, _y| {
            gesture.set_state(gtk::EventSequenceState::Claimed);
            send_click(&sink, &row_id, b"select", 0, false);
        });
    }
    wrap.add_controller(select_click);

    // Secondary click opens the Act Menu on the row (`TasksDrawerView.swift:451`).
    let right_click = gtk::GestureClick::builder().button(3).build();
    {
        let sink = sink.clone();
        let row_id = row.id.clone();
        let offer = row.approval_offer;
        right_click.connect_released(move |gesture, _n, _x, _y| {
            gesture.set_state(gtk::EventSequenceState::Claimed);
            sink.action(GuiAction::ActMenuTarget(ActMenuTarget::TasksRow {
                row_id: row_id.clone(),
                approval_offer: offer,
            }));
        });
    }
    wrap.add_controller(right_click);

    (wrap, detail_box)
}

fn row_action_key_classes(
    key: &str,
    is_selected: bool,
    roles: &RoleColors,
) -> (&'static str, String) {
    let key_role = if matches!(key, "n" | "x") {
        ColorRole::Failure
    } else {
        ColorRole::Focus
    };
    let semantic_class = if is_selected {
        match key_role {
            ColorRole::Failure => "minga-tasks-action-key-failure".to_string(),
            _ => "minga-tasks-action-key-focus".to_string(),
        }
    } else {
        readable_role_class(roles, key_role)
    };
    ("minga-tasks-action-key", semantic_class)
}

fn build_row_action_button(
    row: &TasksDrawerRow,
    action: &TasksDrawerHint,
    is_selected: bool,
    visibility: Option<&ViewportFitProbe>,
    pill: bool,
    roles: &RoleColors,
    sink: &IntentSink,
) -> gtk::Button {
    let key = checked_text(&action.key);
    let label = checked_text(&action.label);

    let box_inner = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::MD as i32)
        .valign(gtk::Align::Center)
        .build();

    let (base_key_class, key_class) = if pill {
        ("minga-tasks-action-key", "minga-tasks-readable".to_string())
    } else {
        row_action_key_classes(key.as_ref(), is_selected, roles)
    };
    let key_lbl = gtk::Label::builder()
        .label(key.as_ref())
        .single_line_mode(true)
        .css_classes([base_key_class, "monospace", key_class.as_str()])
        .build();

    let label_class = if pill || is_selected {
        "minga-tasks-readable".to_string()
    } else {
        readable_role_class(roles, ColorRole::TextMuted)
    };
    let label_lbl = gtk::Label::builder()
        .label(label.as_ref())
        .single_line_mode(true)
        .css_classes(["minga-tasks-action-label", label_class.as_str()])
        .build();

    box_inner.append(&label_lbl);
    box_inner.append(&key_lbl);

    let btn_classes = if pill {
        vec!["minga-tasks-action-btn", "minga-tasks-action-pill"]
    } else {
        vec!["minga-tasks-action-btn"]
    };
    let btn = gtk::Button::builder()
        .child(&box_inner)
        .focus_on_click(false)
        .can_focus(false)
        .css_classes(btn_classes)
        .build();
    btn.set_cursor_from_name(Some("pointer"));
    btn.update_property(&[gtk::accessible::Property::Label(label.as_ref())]);

    let sink = sink.clone();
    let row_id = row.id.clone();
    let action_key = action.key.clone();
    let offer = row.approval_offer;
    let probe = visibility.cloned();
    btn.connect_clicked(move |_| {
        let visible = probe.as_ref().is_some_and(ViewportFitProbe::fits);
        send_click(&sink, &row_id, &action_key, offer, visible);
    });
    btn
}

fn build_view_body(drawer: &GuiTasksDrawer) -> (gtk::Box, Option<gtk::Box>) {
    let container = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(0)
        .hexpand(true)
        .css_classes(["minga-tasks-view"])
        .build();

    let lead_role_class = drawer
        .counts
        .first()
        .and_then(|c| SpineState::from_wire(c.state))
        .map(|s| format!("minga-role-{}", s.token().role.id()));

    let title_str = checked_text(&drawer.view_title);
    let title_box = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::HAIRLINE as i32)
        .margin_bottom(metrics::spacing::SM as i32)
        .build();

    let parts: Vec<&str> = if drawer.view == VIEW_OUTPUT {
        title_str.splitn(2, '\n').collect()
    } else {
        title_str.split('\n').collect()
    };

    for (idx, part) in parts.iter().enumerate() {
        let lbl = gtk::Label::builder()
            .label(*part)
            .xalign(0.0)
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .selectable(drawer.view == VIEW_DIFF)
            .css_classes([if idx == 0 {
                "minga-tasks-view-title-lead"
            } else {
                "minga-tasks-view-title"
            }])
            .build();
        if idx == 0
            && let Some(role_cls) = &lead_role_class
        {
            lbl.add_css_class(role_cls);
        }
        title_box.append(&lbl);
    }
    container.append(&title_box);

    let num_width = drawer
        .view_lines
        .iter()
        .filter(|l| l.number != 0)
        .map(|l| l.number.to_string().len())
        .max()
        .unwrap_or(0);

    let offset = usize::from(drawer.view_offset);
    for line in drawer.view_lines.iter().skip(offset) {
        container.append(&build_view_line(drawer.view, line, num_width));
    }

    let diff_title_box = (drawer.view == VIEW_DIFF && !title_str.is_empty()).then_some(title_box);
    (container, diff_title_box)
}

fn prompt_fits_frame(
    frame: &TasksDrawerFrame,
    header_box: &gtk::Box,
    prompt_label: &gtk::Label,
) -> bool {
    if !frame.is_visible() || !prompt_label.is_visible() {
        return false;
    }
    let frame_h = {
        let h = frame.height();
        if h > 0 { h } else { frame.target_height() }
    };
    if frame_h <= 0 {
        return false;
    }
    if prompt_label.is_mapped()
        && prompt_label.height() > 0
        && let Some(bounds) = prompt_label.compute_bounds(frame)
        && bounds.height() > 0.0
    {
        let top = f64::from(bounds.y());
        let bottom = top + f64::from(bounds.height());
        return top >= -0.5 && bottom <= f64::from(frame_h) + 0.5;
    }
    let frame_w = {
        let w = frame.width();
        if w > 0 {
            w
        } else if frame.last_width() > 0 {
            frame.last_width()
        } else {
            DEFAULT_MEASURE_WIDTH_PX
        }
    }
    .max(1);
    let (p_min_w, _, _, _) = prompt_label.measure(gtk::Orientation::Horizontal, -1);
    let (_, prompt_h, _, _) =
        prompt_label.measure(gtk::Orientation::Vertical, frame_w.max(p_min_w));
    if prompt_h <= 0 {
        return false;
    }
    let (h_min_w, _, _, _) = header_box.measure(gtk::Orientation::Horizontal, -1);
    let (_, header_h, _, _) = header_box.measure(gtk::Orientation::Vertical, frame_w.max(h_min_w));
    header_h + prompt_h <= frame_h
}

fn widget_fits_viewport(
    frame: &TasksDrawerFrame,
    body_scroll: &gtk::ScrolledWindow,
    body_box: &gtk::Box,
    target: &gtk::Box,
    is_diff: bool,
) -> bool {
    let adj = body_scroll.vadjustment();
    let page = adj.page_size();
    let viewport_h = if page > 0.0 {
        page
    } else {
        f64::from(body_scroll.height())
    };
    if viewport_h <= 0.0 {
        return false;
    }
    let scroll_top = adj.value();
    let scroll_bottom = scroll_top + viewport_h;

    if let Some(bounds) = target.compute_bounds(body_box)
        && bounds.height() > 0.0
    {
        let top = f64::from(bounds.y());
        let bottom = top + f64::from(bounds.height());
        return top >= scroll_top - 0.5 && bottom <= scroll_bottom + 0.5;
    }

    let body_w = {
        let w = body_box.width();
        if w > 0 {
            w
        } else if body_scroll.width() > 0 {
            body_scroll.width()
        } else if frame.last_width() > 0 {
            frame.last_width()
        } else {
            DEFAULT_MEASURE_WIDTH_PX
        }
    };
    let measured = if is_diff {
        measure_diff_title_vertical_bounds(body_box, target, body_w)
    } else {
        measure_detail_vertical_bounds(body_box, target, body_w)
    };
    let Some((top, bottom)) = measured else {
        return false;
    };
    top >= scroll_top - 0.5 && bottom <= scroll_bottom + 0.5
}

fn measure_detail_vertical_bounds(
    body_box: &gtk::Box,
    detail_box: &gtk::Box,
    body_width: i32,
) -> Option<(f64, f64)> {
    let inner = detail_box.parent()?;
    let row_wrap = inner.parent()?;
    let list = row_wrap.parent()?;
    if list.parent().as_ref() != Some(body_box.upcast_ref::<gtk::Widget>()) {
        return None;
    }
    let body_pad_top = metrics::spacing::SM as i32;
    let row_gap = metrics::list_drawer::ROW_GAP_PX as i32;
    let side = metrics::list_drawer::SIDE_INSET_PX as i32;
    let edge = SELECTION_EDGE_WIDTH_PX;
    let inner_lead = side.saturating_sub(edge);
    let inner_pad_top = metrics::spacing::XS as i32;
    let list_w = body_width.max(1);
    let inner_w = (list_w - edge - inner_lead - side).max(1);
    let detail_w = (inner_w - detail_box.margin_start()).max(1);

    let mut y = body_pad_top;
    let mut row_cur = list.first_child();
    while let Some(row_child) = row_cur {
        if row_child == row_wrap {
            break;
        }
        let (_, row_h, _, _) = row_child.measure(gtk::Orientation::Vertical, list_w);
        y += row_h + row_gap;
        row_cur = row_child.next_sibling();
    }

    y += inner_pad_top;
    let detail_widget: gtk::Widget = detail_box.clone().upcast();
    let mut inner_cur = inner.first_child();
    while let Some(child) = inner_cur {
        if child == detail_widget {
            break;
        }
        let (_, child_h, _, _) = child.measure(gtk::Orientation::Vertical, inner_w);
        y += child.margin_top() + child_h + child.margin_bottom();
        inner_cur = child.next_sibling();
    }

    let top = y + detail_box.margin_top();
    let (_, detail_h, _, _) = detail_box.measure(gtk::Orientation::Vertical, detail_w);
    if detail_h <= 0 {
        return None;
    }
    Some((f64::from(top), f64::from(top + detail_h)))
}

fn measure_diff_title_vertical_bounds(
    body_box: &gtk::Box,
    title_box: &gtk::Box,
    body_width: i32,
) -> Option<(f64, f64)> {
    let container = title_box.parent()?;
    if container.parent().as_ref() != Some(body_box.upcast_ref::<gtk::Widget>()) {
        return None;
    }
    let body_pad_top = metrics::spacing::SM as i32;
    let view_pad_top = metrics::spacing::SM as i32;
    let side = metrics::list_drawer::SIDE_INSET_PX as i32;
    let view_w = (body_width - 2 * side).max(1);
    let top = body_pad_top + view_pad_top + title_box.margin_top();
    let (_, title_h, _, _) = title_box.measure(gtk::Orientation::Vertical, view_w);
    if title_h <= 0 {
        return None;
    }
    Some((f64::from(top), f64::from(top + title_h)))
}

fn build_view_line(view: u8, line: &TasksDrawerLine, num_width: usize) -> gtk::Widget {
    let raw = checked_text(&line.text);
    let shown = if raw.is_empty() { " " } else { raw.as_ref() };

    if view == VIEW_OUTPUT {
        let lbl = gtk::Label::builder()
            .label(shown)
            .xalign(0.0)
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .selectable(true)
            .css_classes(["minga-tasks-view-line", "monospace"])
            .build();
        return lbl.upcast();
    }

    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::SM as i32)
        .accessible_role(gtk::AccessibleRole::ListItem)
        .build();
    let acc = if line.number == 0 {
        raw.to_string()
    } else {
        format!("line {} {}", line.number, raw)
    };
    row.update_property(&[gtk::accessible::Property::Label(&acc)]);

    if num_width > 0 {
        let digits = if line.number == 0 {
            String::new()
        } else {
            line.number.to_string()
        };
        let padded = format!(
            "{}{}",
            " ".repeat(num_width.saturating_sub(digits.len())),
            digits
        );
        let num_lbl = gtk::Label::builder()
            .label(&padded)
            .single_line_mode(true)
            .css_classes(["minga-tasks-line-num", "monospace"])
            .build();
        num_lbl.set_accessible_role(gtk::AccessibleRole::Presentation);
        row.append(&num_lbl);
    }

    let (line_class, row_class) = if raw.starts_with('+') {
        ("minga-tasks-diff-add", Some("minga-tasks-diff-add-row"))
    } else if raw.starts_with('-') {
        ("minga-tasks-diff-del", Some("minga-tasks-diff-del-row"))
    } else if raw.starts_with("@@") {
        ("minga-tasks-diff-hunk", None)
    } else {
        ("minga-tasks-view-line", None)
    };
    if let Some(rc) = row_class {
        row.add_css_class(rc);
    }
    let text_lbl = gtk::Label::builder()
        .label(shown)
        .xalign(0.0)
        .hexpand(true)
        .wrap(true)
        .wrap_mode(pango::WrapMode::WordChar)
        .selectable(true)
        .css_classes([line_class, "monospace"])
        .build();
    row.append(&text_lbl);
    row.upcast()
}

fn send_click(sink: &IntentSink, row_id: &[u8], action: &[u8], offer: u64, target_visible: bool) {
    sink.action(GuiAction::TasksDrawerAction {
        offer,
        target_visible,
        input: TasksDrawerInput::Click {
            row_id: row_id.to_vec(),
            action: action.to_vec(),
        },
    });
}

fn clear_box(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::style::bundled_themes;

    fn sample_row(
        id: &str,
        state: SpineState,
        title: &str,
        words: &str,
        age: &str,
        selected: bool,
        actions: &[(&str, &str)],
    ) -> TasksDrawerRow {
        TasksDrawerRow {
            id: id.as_bytes().to_vec(),
            depth: 0,
            flags: if selected { FLAG_SELECTED } else { 0 },
            state: state as u8 + 1,
            title: title.as_bytes().to_vec(),
            words: words.as_bytes().to_vec(),
            age: age.as_bytes().to_vec(),
            detail: if selected {
                vec![TasksDrawerLine {
                    text: b"Create test/minga_agent/usage_limit_test.exs +86".to_vec(),
                    number: 0,
                }]
            } else {
                Vec::new()
            },
            actions: actions
                .iter()
                .map(|(k, l)| TasksDrawerHint {
                    key: k.as_bytes().to_vec(),
                    label: l.as_bytes().to_vec(),
                })
                .collect(),
            approval_offer: if selected { 81 } else { 0 },
        }
    }

    #[test]
    fn columns_inline_at_wide_width_and_stack_at_narrow_width() {
        let rows = vec![
            sample_row(
                "req",
                SpineState::NeedsYou,
                "Add tests for the usage-limit classifier",
                "Needs you · wants to create a file",
                "2m",
                true,
                &[("y", "Allow once"), ("n", "Deny")],
            ),
            sample_row(
                "work",
                SpineState::Working,
                "Show the plan limit",
                "Editing chrome_state.ex · step 2 of 3",
                "4m",
                false,
                &[("i", "Inspect"), ("↩", "Open")],
            ),
        ];

        let measure = |s: &str| (s.chars().count() as i32) * 7;
        let wide = compute_columns(&rows, 1440, &measure, &measure, &measure);
        assert!(!wide.stacked);
        assert!(wide.inline_actions);
        assert!(wide.action_width > 0);
        assert!(wide.leading_width >= 300);

        let medium = compute_columns(&rows, 640, &measure, &measure, &measure);
        assert!(!medium.stacked);
        assert!(!medium.inline_actions);
        assert_eq!(medium.action_width, 0);

        let compact_420 = compute_columns(&rows, 420, &measure, &measure, &measure);
        assert!(compact_420.stacked);
        assert!(!compact_420.inline_actions);
        assert_eq!(compact_420.action_width, 0);

        let narrow = compute_columns(&rows, 180, &measure, &measure, &measure);
        assert!(narrow.stacked);
        assert!(!narrow.inline_actions);
        assert_eq!(narrow.action_width, 0);
    }

    #[test]
    fn working_row_inline_threshold_budgets_md_gap_and_small_key_font() {
        let rows = vec![sample_row(
            "work",
            SpineState::Working,
            "Show the plan limit",
            "Editing",
            "now",
            false,
            &[("i", "Inspect"), ("↩", "Open")],
        )];
        let measure_body = |s: &str| (s.chars().count() as i32) * 7;
        let measure_mono_12 = |s: &str| (s.chars().count() as i32) * 8;
        let measure_key_11 = |s: &str| (s.chars().count() as i32) * 6;

        // Rendered action width: "Inspect" (49) + 8 (md) + "i" (6) + 16 (xl) + "Open" (28) + 8 (md) + "↩" (6) = 121.
        let expected_action_width = 121;
        let cols_wide = compute_columns(
            &rows,
            1000,
            &measure_body,
            &measure_mono_12,
            &measure_key_11,
        );
        assert!(cols_wide.inline_actions);
        assert_eq!(cols_wide.action_width, expected_action_width);

        // With `Editing` (49 px), `trailing` (53 px), and `stack_leading` (343 px),
        // body_width = 445 (window = 477) is the exact minimum non-stacked width.
        let cols_at_non_stacked = compute_columns(
            &rows,
            445 + 32,
            &measure_body,
            &measure_mono_12,
            &measure_key_11,
        );
        assert!(!cols_at_non_stacked.stacked);
        assert!(cols_at_non_stacked.inline_actions);

        // Use a wider state string so the inline-vs-stacked action switch sits cleanly above `stack_leading`.
        let wide_state_rows = vec![sample_row(
            "work",
            SpineState::Working,
            "Show the plan limit",
            "Editing chrome_state.ex",
            "now",
            false,
            &[("i", "Inspect"), ("↩", "Open")],
        )];
        // state = 23*7 = 161, trailing = 21 + 32 = 53, action_space = 121 + 16 = 137 -> fixed = 351.
        // body_width = 516 -> ideal_leading = round(165.12) = 165 -> 165 + 351 = 516 (inline).
        // body_width = 515 -> ideal_leading = round(164.8) = 165 -> 165 + 351 = 516 > 515 (wrapped below row).
        let fits = compute_columns(
            &wide_state_rows,
            516 + 32,
            &measure_body,
            &measure_mono_12,
            &measure_key_11,
        );
        assert!(!fits.stacked);
        assert!(fits.inline_actions);
        assert_eq!(fits.action_width, expected_action_width);

        let wraps = compute_columns(
            &wide_state_rows,
            515 + 32,
            &measure_body,
            &measure_mono_12,
            &measure_key_11,
        );
        assert!(!wraps.stacked);
        assert!(!wraps.inline_actions);
        assert_eq!(wraps.action_width, 0);

        // Verify the old 4 px gap / 12 px key budget (49+4+8+16+28+4+8 = 117) would have been 4 px too narrow.
        let old_action_width = (49 + 4 + 8) + 16 + (28 + 4 + 8);
        assert_eq!(expected_action_width - old_action_width, 4);
    }

    #[test]
    fn readable_role_falls_back_when_contrast_is_below_wcag_threshold() {
        let themes = bundled_themes().expect("bundled themes load");
        let latte = themes
            .iter()
            .find(|t| t.id == "catppuccin_latte")
            .expect("catppuccin_latte exists");
        // Waiting on Latte SurfaceRaised has contrast < 4.5:1 so it falls back to @minga_text.
        assert_eq!(
            readable_role_class(&latte.roles, ColorRole::Waiting),
            "minga-tasks-readable"
        );
        // NeedsYou on Latte SurfaceRaised has >= 4.5:1 or falls back cleanly.
        let needs_you = readable_role_class(&latte.roles, ColorRole::NeedsYou);
        assert!(needs_you == "minga-role-needs_you" || needs_you == "minga-tasks-readable");
    }

    #[test]
    fn row_action_key_classes_preserve_failure_and_contrast_fallback() {
        let themes = bundled_themes().expect("bundled themes load");
        let frappe = themes
            .iter()
            .find(|t| t.id == "catppuccin_frappe")
            .expect("catppuccin_frappe exists");
        let latte = themes
            .iter()
            .find(|t| t.id == "catppuccin_latte")
            .expect("catppuccin_latte exists");

        // Selected rows use explicit semantic key classes.
        assert_eq!(
            row_action_key_classes("n", true, &frappe.roles),
            (
                "minga-tasks-action-key",
                "minga-tasks-action-key-failure".to_string()
            )
        );
        assert_eq!(
            row_action_key_classes("i", true, &frappe.roles),
            (
                "minga-tasks-action-key",
                "minga-tasks-action-key-focus".to_string()
            )
        );

        // Unselected `n`/`x` resolve Failure or WCAG fallback without `.minga-tasks-action-key` forcing Focus.
        let unselected_n = row_action_key_classes("n", false, &latte.roles);
        assert_eq!(unselected_n.0, "minga-tasks-action-key");
        assert!(
            unselected_n.1 == "minga-role-failure" || unselected_n.1 == "minga-tasks-readable",
            "unexpected unselected `n` class: {}",
            unselected_n.1
        );

        let rules = style::css::rules();
        assert!(
            rules.contains(".minga-tasks-action-key { font-size: 11px; font-weight: 600; }"),
            "`.minga-tasks-action-key` must not declare a color that overrides `.minga-role-*` or `.minga-tasks-readable`"
        );
        assert!(
            rules.contains(".minga-tasks-action-key.minga-tasks-readable { color: @minga_text; }")
        );
    }
}
