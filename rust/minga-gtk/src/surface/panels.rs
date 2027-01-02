//! Panels: the home screen, sidebars other than the file tree, the edit timeline, extension overlays and panels.
//!
//! Observatory and Extension Sidebars render through `SidebarStructuredListView` (`gui_structured_list`, `0xBB`). Edit Timeline renders as a compact horizontal strip through `EditTimelineStripView` (`gui_structured_list`, `0xBB`). Extension panels render through `ExtensionPanelCardsView` (`gui_popover_card`, `0xBC`).
//!
//! Linux opens its configuration with `:settings` rather than mounting a Settings panel. `gui_menu_bar` has no surface on Linux, which has no menu bar (`docs/design/linux.md`).

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::sync::Arc;

use gtk::prelude::*;
use gtk::{gdk, glib, pango};
use gtk4 as gtk;
use minga_frontend_core::StructuredListChrome;
use minga_wire::generated::enums::{
    StructuredListControlKind, StructuredListPlacement, StructuredListStatus, StructuredListSurface,
};
use minga_wire::hand::gui_drop_result::GuiDropResult;
use minga_wire::outbound::GuiAction;

use super::drawers::StructuredListDrawer;
use super::home::HomeSurface;
use super::popover_card::ExtensionPanelCardsView;
use super::{IntentSink, Presented, Surface, SurfaceKind};
use crate::editor::columns::checked_text;
use crate::shell::chrome::Chrome;

mod sidebar_body;
pub use sidebar_body::SidebarBody;

/// The surfaces this module owns.
pub const KINDS: [SurfaceKind; 4] = [
    SurfaceKind::EmptyState,
    SurfaceKind::Sidebar,
    SurfaceKind::EditTimeline,
    SurfaceKind::Extension,
];

const OBSERVATORY_WIDTH_PX: i32 = 416;
const EXTENSION_SIDEBAR_WIDTH_PX: i32 = 288;
const MIN_SIDEBAR_WIDTH_PX: i32 = 180;
const MAX_SIDEBAR_WIDTH_PX: i32 = 560;
const SIDEBAR_DIVIDER_WIDTH_PX: i32 = 6;
const TIMELINE_STRIP_HEIGHT_PX: i32 = 28;
const TIMELINE_PILL_MAX_CHARS: i32 = 40;
const CONTROL_DISABLED: u8 = 0x02;

fn clamped_sidebar_width(start_width: i32, delta_x: f64) -> i32 {
    (f64::from(start_width) + delta_x).round().clamp(
        f64::from(MIN_SIDEBAR_WIDTH_PX),
        f64::from(MAX_SIDEBAR_WIDTH_PX),
    ) as i32
}

fn safe_text(bytes: &[u8]) -> String {
    let text = checked_text(bytes);
    if text.contains('\0') {
        text.replace('\0', "\u{FFFD}")
    } else {
        text.into_owned()
    }
}

fn widget_has_focus(root: &gtk::Widget) -> bool {
    root.root()
        .and_then(|r| r.focus())
        .is_some_and(|w| w == *root || w.is_ancestor(root))
}

fn find_first_focusable_control(root: &gtk::Widget) -> Option<gtk::Widget> {
    if !root.is_visible() || !root.is_sensitive() || !root.can_focus() {
        return None;
    }
    if root.is::<gtk::Button>() && root.is_focusable() {
        return Some(root.clone());
    }
    let mut child = root.first_child();
    while let Some(widget) = child {
        if let Some(found) = find_first_focusable_control(&widget) {
            return Some(found);
        }
        child = widget.next_sibling();
    }
    None
}

/// Routes `F6`/`Shift+F6` panel cycling, `Escape` return to editor, and native navigation/activation keys for focused panel controls.
pub fn route_panel_key_press(
    sidebar: Option<&Panel>,
    edit_timeline: Option<&Panel>,
    restore_editor_focus: impl FnOnce(),
    keyval: gdk::Key,
    state: gdk::ModifierType,
    panel_focus_allowed: bool,
) -> Option<glib::Propagation> {
    route_panel_key_press_with_extras(
        [sidebar, edit_timeline, None],
        &[],
        restore_editor_focus,
        keyval,
        state,
        panel_focus_allowed,
    )
}

fn has_panel_chord_modifier(state: gdk::ModifierType) -> bool {
    state.intersects(
        gdk::ModifierType::CONTROL_MASK
            | gdk::ModifierType::ALT_MASK
            | gdk::ModifierType::SUPER_MASK,
    )
}

/// Navigation and Enter stay native even when the rail has a pending Space.
pub fn panel_keeps_key(keyval: gdk::Key, state: gdk::ModifierType) -> bool {
    !has_panel_chord_modifier(state)
        && (matches!(
            keyval,
            gdk::Key::F6
                | gdk::Key::Tab
                | gdk::Key::ISO_Left_Tab
                | gdk::Key::Up
                | gdk::Key::Down
                | gdk::Key::Left
                | gdk::Key::Right
                | gdk::Key::Home
                | gdk::Key::End
                | gdk::Key::Page_Up
                | gdk::Key::Page_Down
        ) || (matches!(keyval, gdk::Key::Return | gdk::Key::KP_Enter)
            && !state.contains(gdk::ModifierType::SHIFT_MASK)))
}

/// Routes panel keys for the sidebar, edit timeline, extension panels and any extra focusable chat controls.
pub fn route_panel_key_press_with_extras(
    [sidebar, edit_timeline, extension_panels]: [Option<&Panel>; 3],
    extra_controls: &[gtk::Widget],
    restore_editor_focus: impl FnOnce(),
    keyval: gdk::Key,
    state: gdk::ModifierType,
    panel_focus_allowed: bool,
) -> Option<glib::Propagation> {
    if !panel_focus_allowed {
        if let Some(p) = sidebar {
            p.clear_pending_focus();
        }
        return None;
    }
    let entry_focused = sidebar.is_some_and(Panel::text_entry_focused);
    if has_panel_chord_modifier(state) {
        return if entry_focused {
            Some(glib::Propagation::Proceed)
        } else {
            None
        };
    }
    let sidebar_focused = sidebar.is_some_and(Panel::focus_inside);
    let timeline_focused = edit_timeline.is_some_and(Panel::focus_inside);
    let extension_focused = extension_panels.is_some_and(Panel::focus_inside);
    let extra_ready = |widget: &&gtk::Widget| widget.is_visible() && widget.is_sensitive();
    let extra_focused = extra_controls
        .iter()
        .filter(extra_ready)
        .any(widget_has_focus);
    let any_panel_focused =
        sidebar_focused || timeline_focused || extension_focused || extra_focused;

    if keyval == gdk::Key::F6 {
        enum Stop<'a> {
            Editor,
            Panel(&'a Panel),
            Card {
                root: gtk::Widget,
                control: gtk::Widget,
            },
            Extra(&'a gtk::Widget),
        }
        let mut stops = vec![Stop::Editor];
        for panel in [sidebar, edit_timeline].into_iter().flatten() {
            if panel.has_focusable_control() {
                stops.push(Stop::Panel(panel));
            }
        }
        if let Some(root) = sidebar.and_then(Surface::trailing_widget)
            && let Some(control) = find_first_focusable_control(&root)
        {
            stops.push(Stop::Card { root, control });
        }
        if let Some(Panel {
            inner: PanelInner::ExtensionCards(view),
        }) = extension_panels
        {
            stops.extend(
                view.focus_stops()
                    .into_iter()
                    .map(|(root, control)| Stop::Card { root, control }),
            );
        }
        stops.extend(extra_controls.iter().filter(extra_ready).map(Stop::Extra));
        if stops.len() == 1 {
            return None;
        }
        let pos = stops
            .iter()
            .position(|stop| match stop {
                Stop::Editor => false,
                Stop::Panel(panel) => widget_has_focus(&panel.widget()),
                Stop::Card { root, .. } => widget_has_focus(root),
                Stop::Extra(widget) => widget_has_focus(widget),
            })
            .unwrap_or(0);
        let next_pos = if state.contains(gdk::ModifierType::SHIFT_MASK) {
            (pos + stops.len() - 1) % stops.len()
        } else {
            (pos + 1) % stops.len()
        };
        let next = &stops[next_pos];
        if let Some(sidebar) = sidebar
            && !matches!(next, Stop::Panel(panel) if std::ptr::eq(sidebar, *panel))
        {
            sidebar.clear_pending_focus();
        }
        match next {
            Stop::Editor => restore_editor_focus(),
            Stop::Panel(panel) => {
                let _ = panel.focus_first_control();
            }
            Stop::Card { control, .. } => {
                control.grab_focus();
            }
            Stop::Extra(widget) => {
                if !widget.grab_focus()
                    && let Some(inner) = find_first_focusable_control(widget)
                {
                    let _ = inner.grab_focus();
                }
            }
        }
        return Some(glib::Propagation::Stop);
    }

    if !any_panel_focused {
        return None;
    }
    if keyval == gdk::Key::Escape && !state.contains(gdk::ModifierType::SHIFT_MASK) {
        if let Some(p) = sidebar {
            if entry_focused {
                p.clear_filter();
            }
            p.clear_pending_focus();
        }
        restore_editor_focus();
        return Some(glib::Propagation::Stop);
    }
    if entry_focused {
        if matches!(keyval, gdk::Key::Return | gdk::Key::KP_Enter)
            && !state.contains(gdk::ModifierType::SHIFT_MASK)
        {
            if let Some(p) = sidebar {
                p.finish_filter();
                p.clear_pending_focus();
            }
            restore_editor_focus();
            return Some(glib::Propagation::Stop);
        }
        return Some(glib::Propagation::Proceed);
    }
    if sidebar_focused
        && !state.contains(gdk::ModifierType::SHIFT_MASK)
        && let Some(ch) = keyval.to_unicode()
        && sidebar.is_some_and(|p| p.dispatch_hint_key(ch))
    {
        return Some(glib::Propagation::Stop);
    }
    let native_space = keyval == gdk::Key::space
        && !extension_focused
        && !state.contains(gdk::ModifierType::SHIFT_MASK);
    if panel_keeps_key(keyval, state) || native_space {
        return Some(glib::Propagation::Proceed);
    }
    if extension_focused
        || (sidebar.is_some_and(Panel::extension_rail_has_native_focus)
            && keyval.to_unicode().is_some_and(|ch| !ch.is_control()))
    {
        return None;
    }
    let is_text_or_edit = keyval.to_unicode().is_some()
        || matches!(
            keyval,
            gdk::Key::BackSpace | gdk::Key::Delete | gdk::Key::KP_Delete
        );
    if is_text_or_edit {
        Some(glib::Propagation::Stop)
    } else {
        None
    }
}

/// Sessions shares surface 7 but has a reserved, deterministic instance ID.
pub(super) const SESSIONS_INSTANCE: u64 = 726_079_627_764_575_566;

/// The exact presented drawer requested by a change in the committed rail mark.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct CommittedRailFocus {
    placement: StructuredListPlacement,
    instance: u64,
    offer: u64,
}

impl CommittedRailFocus {
    pub fn request(previous: &Chrome, committed: &Chrome) -> Option<Self> {
        Self::marked(committed).filter(|&target| Some(target) != Self::marked(previous))
    }

    fn marked(chrome: &Chrome) -> Option<Self> {
        chrome
            .structured_lists_for(StructuredListSurface::ExtensionSidebar)
            .find(|list| list.visible() && list.drawer.focused != 0)
            .map(|list| Self {
                placement: list.drawer.placement,
                instance: list.drawer.instance_id,
                offer: list.drawer.offer,
            })
    }
}

struct SidebarStructuredListView {
    placement: StructuredListPlacement,
    trailing: Option<Box<SidebarStructuredListView>>,
    sink: IntentSink,
    root: gtk::Box,
    content: gtk::Box,
    divider: gtk::Box,
    user_width: Rc<Cell<Option<i32>>>,
    default_width: Cell<i32>,
    focused: Cell<bool>,
    pending_marked_rail: Cell<Option<CommittedRailFocus>>,
    vertical_dividers: Cell<usize>,
    observatory: Rc<StructuredListDrawer>,
    extensions: RefCell<HashMap<u64, Rc<StructuredListDrawer>>>,
}

impl SidebarStructuredListView {
    fn new(sink: IntentSink, placement: StructuredListPlacement) -> Self {
        let right = placement == StructuredListPlacement::SidebarRight;
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .overflow(gtk::Overflow::Hidden)
            .hexpand(false)
            .vexpand(true)
            .visible(false)
            .can_target(false)
            .css_classes(["minga-structured-list-sidebar"])
            .build();
        let content = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .vexpand(true)
            .build();
        let divider = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .width_request(SIDEBAR_DIVIDER_WIDTH_PX)
            .vexpand(true)
            .focusable(false)
            .accessible_role(gtk::AccessibleRole::Separator)
            .tooltip_text("Resize sidebar · double-click to reset")
            .css_classes(["minga-sidebar-divider"])
            .build();
        divider.set_cursor_from_name(Some("ew-resize"));
        divider.update_property(&[
            gtk::accessible::Property::Label("Sidebar width"),
            gtk::accessible::Property::Orientation(gtk::Orientation::Vertical),
        ]);

        let user_width = Rc::new(Cell::new(None::<i32>));
        let default_width = Cell::new(EXTENSION_SIDEBAR_WIDTH_PX);

        let drag = gtk::GestureDrag::builder().button(1).build();
        let drag_start = Rc::new(Cell::new(None::<(i32, Option<f64>)>));
        let capture = Rc::clone(&drag_start);
        let root_weak = root.downgrade();
        drag.connect_drag_begin(move |gesture, _, _| {
            capture.set(root_weak.upgrade().map(|r| {
                let start_width = r.width();
                let surface_x = gesture
                    .current_event()
                    .and_then(|event| event.position())
                    .map(|(x, _)| x);
                (start_width, surface_x)
            }));
        });
        let capture = Rc::clone(&drag_start);
        let root_weak = root.downgrade();
        let width_store = Rc::clone(&user_width);
        drag.connect_drag_update(move |gesture, dx, _| {
            if let Some((r, (start_width, start_x))) = root_weak.upgrade().zip(capture.get()) {
                let delta_x = start_x
                    .zip(
                        gesture
                            .current_event()
                            .and_then(|event| event.position())
                            .map(|(x, _)| x),
                    )
                    .map_or(dx, |(start, current)| current - start);
                let delta_x = if right { -delta_x } else { delta_x };
                let next = clamped_sidebar_width(start_width, delta_x);
                width_store.set(Some(next));
                r.queue_resize();
            }
        });
        let capture = Rc::clone(&drag_start);
        drag.connect_drag_end(move |_, _, _| {
            capture.set(None);
        });
        divider.add_controller(drag);

        let double_click = gtk::GestureClick::builder().button(1).build();
        let width_reset = Rc::clone(&user_width);
        let root_weak = root.downgrade();
        double_click.connect_pressed(move |_, n_press, _, _| {
            if n_press == 2
                && let Some(r) = root_weak.upgrade()
            {
                width_reset.set(None);
                r.queue_resize();
            }
        });
        divider.add_controller(double_click);

        let observatory = Rc::new(StructuredListDrawer::new_sidebar(
            StructuredListSurface::Observatory,
            sink.clone(),
        ));
        content.append(&observatory.root_widget());
        root.append(&content);
        if right {
            root.prepend(&divider);
        } else {
            root.append(&divider);
        }

        Self {
            placement,
            trailing: (!right).then(|| {
                Box::new(Self::new(
                    sink.clone(),
                    StructuredListPlacement::SidebarRight,
                ))
            }),
            sink,
            root,
            content,
            divider,
            user_width,
            default_width,
            focused: Cell::new(false),
            pending_marked_rail: Cell::new(None),
            vertical_dividers: Cell::new(0),
            observatory,
            extensions: RefCell::new(HashMap::new()),
        }
    }

    fn keyboard_column(&self) -> &Self {
        self.trailing
            .as_deref()
            .filter(|column| column.focus_inside())
            .unwrap_or(self)
    }

    fn sidebar_divider(&self) -> gtk::Widget {
        self.divider.clone().upcast()
    }

    fn drag_sidebar_width(&self, delta_x: i32) -> i32 {
        let start_width = self.root.width();
        let next = clamped_sidebar_width(start_width, f64::from(delta_x));
        self.user_width.set(Some(next));
        self.root.queue_resize();
        next
    }

    fn reset_sidebar_width(&self) {
        self.user_width.set(None);
        self.root.queue_resize();
    }

    fn kind(&self) -> SurfaceKind {
        SurfaceKind::Sidebar
    }

    fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    fn focus_inside(&self) -> bool {
        self.root.is_visible() && widget_has_focus(self.root.upcast_ref())
    }

    fn text_entry_focused(&self) -> bool {
        if !self.root.is_visible() {
            return false;
        }
        self.observatory.query_entry_focused()
            || self
                .extensions
                .borrow()
                .values()
                .any(|drawer| drawer.query_entry_focused())
    }

    fn finish_filter(&self) {
        if !self.root.is_visible() {
            return;
        }
        if self.observatory.query_entry_focused() {
            self.observatory.finish_filter();
            return;
        }
        let target = self
            .extensions
            .borrow()
            .values()
            .find(|drawer| drawer.query_entry_focused())
            .cloned();
        if let Some(drawer) = target {
            drawer.finish_filter();
        }
    }

    fn clear_filter(&self) {
        if !self.root.is_visible() {
            return;
        }
        if self.observatory.query_entry_focused() {
            self.observatory.clear_filter();
            return;
        }
        let target = self
            .extensions
            .borrow()
            .values()
            .find(|drawer| drawer.query_entry_focused())
            .cloned();
        if let Some(drawer) = target {
            drawer.clear_filter();
        }
    }

    fn has_pending_focus(&self) -> bool {
        self.pending_marked_rail.get().is_some()
            || self.observatory.has_pending_focus()
            || self
                .extensions
                .borrow()
                .values()
                .any(|drawer| drawer.has_pending_focus())
    }

    fn clear_pending_focus(&self) {
        self.pending_marked_rail.set(None);
        self.observatory.clear_pending_focus();
        for drawer in self.extensions.borrow().values() {
            drawer.clear_pending_focus();
        }
    }

    fn marked_drawer(&self, target: CommittedRailFocus) -> Option<Rc<StructuredListDrawer>> {
        self.extensions
            .borrow()
            .get(&target.instance)
            .filter(|drawer| drawer.matches_marked_rail(target.offer))
            .cloned()
    }

    fn request_committed_focus(&self, target: CommittedRailFocus) -> bool {
        let Some(drawer) = self.marked_drawer(target) else {
            return false;
        };
        let widget = drawer.root_widget();
        if widget.is_mapped() {
            return Self::focus_drawer(&drawer, &widget);
        }
        let Some(root) = self.root.root() else {
            return false;
        };
        self.pending_marked_rail.set(Some(target));
        // While allocation catches up, the displaced rail must not handle Return.
        root.set_focus(None::<&gtk::Widget>);
        true
    }

    fn finish_committed_focus(&self) {
        let Some(target) = self.pending_marked_rail.get() else {
            return;
        };
        let Some(drawer) = self.marked_drawer(target) else {
            self.pending_marked_rail.set(None);
            return;
        };
        let widget = drawer.root_widget();
        if !widget.is_mapped() {
            return;
        }
        self.pending_marked_rail.set(None);
        if widget.root().and_then(|root| root.focus()).is_none() || widget_has_focus(&widget) {
            Self::focus_drawer(&drawer, &widget);
        }
    }

    fn focus_drawer(drawer: &StructuredListDrawer, widget: &gtk::Widget) -> bool {
        drawer.focus_rail_rows()
            || find_first_focusable_control(widget).is_some_and(|w| w.grab_focus())
    }

    fn dispatch_hint_key(&self, key_char: char) -> bool {
        if self.observatory.root_widget().is_visible() {
            return self.observatory.dispatch_hint_key(key_char);
        }
        let visible_ext = self
            .extensions
            .borrow()
            .values()
            .find(|drawer| drawer.root_widget().is_visible())
            .cloned();
        visible_ext.is_some_and(|drawer| drawer.dispatch_hint_key(key_char))
    }

    fn present(&self, model: Presented<'_>) {
        if let Some(right) = &self.trailing {
            right.present(model);
        }
        if let Some(target) = self.pending_marked_rail.get()
            && CommittedRailFocus::marked(model.chrome) != Some(target)
        {
            self.pending_marked_rail.set(None);
        }
        let obs = model
            .chrome
            .structured_list(StructuredListSurface::Observatory)
            .filter(|list| list.visible());
        let visible_exts: Vec<&StructuredListChrome> = model
            .chrome
            .structured_lists_for(StructuredListSurface::ExtensionSidebar)
            .filter(|list| list.visible() && list.drawer.placement == self.placement)
            .collect();

        let live_ids: HashSet<u64> = visible_exts
            .iter()
            .map(|list| list.drawer.instance_id)
            .collect();
        {
            let mut exts = self.extensions.borrow_mut();
            exts.retain(|id, drawer| {
                if live_ids.contains(id) {
                    true
                } else {
                    self.content.remove(&drawer.root_widget());
                    false
                }
            });
            for list in &visible_exts {
                let id = list.drawer.instance_id;
                exts.entry(id).or_insert_with(|| {
                    let drawer = Rc::new(StructuredListDrawer::new_sidebar(
                        StructuredListSurface::ExtensionSidebar,
                        self.sink.clone(),
                    ));
                    self.content.append(&drawer.root_widget());
                    drawer
                });
            }
        }

        let active = if self.placement == StructuredListPlacement::SidebarRight {
            visible_exts
                .first()
                .map(|list| super::LeadingSidebarSlot::ExtensionSidebar(list.drawer.instance_id))
        } else {
            super::active_leading_sidebar(model.chrome)
        };
        let active_ext_id = match active {
            Some(super::LeadingSidebarSlot::ExtensionSidebar(id)) => Some(id),
            _ => None,
        };
        let show_obs = active == Some(super::LeadingSidebarSlot::Observatory);
        {
            let exts = self.extensions.borrow();
            for list in &visible_exts {
                let id = list.drawer.instance_id;
                if let Some(drawer) = exts.get(&id) {
                    if Some(id) == active_ext_id {
                        drawer.present_extension(list, model);
                    } else {
                        drawer.present_chrome(None);
                    }
                }
            }
        }

        let default_width = if show_obs {
            OBSERVATORY_WIDTH_PX
        } else {
            EXTENSION_SIDEBAR_WIDTH_PX
        };
        let focused = visible_exts.iter().any(|list| list.drawer.focused != 0);
        // Only the leading view owns the reserve shared by both rails.
        let topology_changed = self.trailing.is_some() && {
            let dividers = model.chrome.split_separators().map_or(0, |s| {
                sidebar_body::simultaneous_vertical_dividers(&s.verticals)
            });
            self.vertical_dividers.replace(dividers) != dividers
        };
        let changed = self.default_width.replace(default_width) != default_width;
        let focus_changed = self.focused.replace(focused) != focused;
        if changed || focus_changed || topology_changed {
            self.root.queue_resize();
            if let Some(parent) = self.root.parent() {
                parent.queue_allocate();
            }
        }

        if show_obs {
            self.observatory.present_chrome(obs);
        } else {
            self.observatory.present_chrome(None);
        }

        let any_visible = active_ext_id.is_some() || show_obs;
        self.root.set_can_target(any_visible);
        self.root.set_visible(any_visible);
    }
}

enum TimelineFocus {
    Toolbar(Vec<u8>),
    FilePill(String),
}

struct EditTimelineStripView {
    sink: IntentSink,
    root: gtk::Box,
    toolbar_box: gtk::Box,
    scroller: gtk::ScrolledWindow,
    pills_box: gtk::Box,
    empty_label: gtk::Label,
    toolbar_buttons: RefCell<Vec<(Vec<u8>, gtk::Button)>>,
    pill_buttons: RefCell<Vec<(String, gtk::Button)>>,
    offer: Rc<Cell<u64>>,
    current: RefCell<Option<Arc<StructuredListChrome>>>,
}

impl EditTimelineStripView {
    fn new(sink: IntentSink) -> Self {
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(6)
            .hexpand(true)
            .height_request(TIMELINE_STRIP_HEIGHT_PX)
            .visible(false)
            .can_target(false)
            .css_classes(["minga-structured-list-strip"])
            .build();
        root.set_accessible_role(gtk::AccessibleRole::Region);
        root.update_property(&[gtk::accessible::Property::Label("Edit Timeline")]);

        let toolbar_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(4)
            .valign(gtk::Align::Center)
            .build();

        let pills_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(6)
            .valign(gtk::Align::Center)
            .build();

        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Automatic)
            .vscrollbar_policy(gtk::PolicyType::Never)
            .focusable(false)
            .hexpand(true)
            .visible(false)
            .child(&pills_box)
            .build();

        let empty_label = gtk::Label::builder()
            .label("No changed files")
            .xalign(0.0)
            .hexpand(true)
            .visible(false)
            .css_classes(["minga-structured-list-row-subtitle"])
            .build();

        root.append(&toolbar_box);
        root.append(&scroller);
        root.append(&empty_label);

        Self {
            sink,
            root,
            toolbar_box,
            scroller,
            pills_box,
            empty_label,
            toolbar_buttons: RefCell::new(Vec::new()),
            pill_buttons: RefCell::new(Vec::new()),
            offer: Rc::new(Cell::new(0)),
            current: RefCell::new(None),
        }
    }

    fn kind(&self) -> SurfaceKind {
        SurfaceKind::EditTimeline
    }

    fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    fn focus_inside(&self) -> bool {
        self.root.is_visible() && widget_has_focus(self.root.upcast_ref())
    }

    fn clear_box(container: &gtk::Box) {
        while let Some(child) = container.first_child() {
            container.remove(&child);
        }
    }

    fn captured_focus(&self) -> Option<TimelineFocus> {
        if !self.focus_inside() {
            return None;
        }
        for (action_id, btn) in self.toolbar_buttons.borrow().iter() {
            if btn.has_focus() {
                return Some(TimelineFocus::Toolbar(action_id.clone()));
            }
        }
        for (path, btn) in self.pill_buttons.borrow().iter() {
            if btn.has_focus() {
                return Some(TimelineFocus::FilePill(path.clone()));
            }
        }
        None
    }

    fn restore_focus(&self, target: TimelineFocus) {
        let restored = match target {
            TimelineFocus::Toolbar(action_id) => self
                .toolbar_buttons
                .borrow()
                .iter()
                .find(|(id, btn)| *id == action_id && btn.is_sensitive())
                .is_some_and(|(_, btn)| btn.grab_focus()),
            TimelineFocus::FilePill(path) => self
                .pill_buttons
                .borrow()
                .iter()
                .find(|(p, btn)| *p == path && btn.is_sensitive())
                .is_some_and(|(_, btn)| btn.grab_focus()),
        };
        if !restored && let Some(fallback) = find_first_focusable_control(self.root.upcast_ref()) {
            let _ = fallback.grab_focus();
        }
    }

    fn present(&self, model: Presented<'_>) {
        let next = model
            .chrome
            .structured_list(StructuredListSurface::EditTimeline)
            .filter(|list| list.visible());

        let Some(next) = next else {
            self.offer.set(0);
            *self.current.borrow_mut() = None;
            self.toolbar_buttons.borrow_mut().clear();
            self.pill_buttons.borrow_mut().clear();
            Self::clear_box(&self.toolbar_box);
            Self::clear_box(&self.pills_box);
            self.root.set_can_target(false);
            self.root.set_visible(false);
            return;
        };

        let unchanged = self
            .current
            .borrow()
            .as_deref()
            .is_some_and(|prev| prev.drawer == next.drawer && prev.same_rows(next));
        if unchanged {
            return;
        }

        let focused_target = self.captured_focus();
        let offer = next.drawer.offer;
        self.offer.set(offer);
        *self.current.borrow_mut() = Some(Arc::new(next.clone()));

        self.toolbar_buttons.borrow_mut().clear();
        Self::clear_box(&self.toolbar_box);
        for control in &next.drawer.controls {
            if control.kind != StructuredListControlKind::Toolbar {
                continue;
            }
            let label = safe_text(&control.label);
            let a11y = if control.accessibility_label.is_empty() {
                label.clone()
            } else {
                safe_text(&control.accessibility_label)
            };
            let disabled = control.flags & CONTROL_DISABLED != 0;
            let btn = gtk::Button::builder()
                .label(&label)
                .valign(gtk::Align::Center)
                .focus_on_click(false)
                .sensitive(!disabled)
                .tooltip_text(&a11y)
                .css_classes(["minga-structured-list-pill"])
                .build();
            btn.update_property(&[gtk::accessible::Property::Label(&a11y)]);
            let sink = self.sink.clone();
            let current_offer = Rc::clone(&self.offer);
            let action_id = control.action_id.clone();
            btn.connect_clicked(move |_| {
                if !disabled && current_offer.get() == offer && offer != 0 {
                    sink.action(GuiAction::SurfaceAction {
                        surface_id: StructuredListSurface::EditTimeline.to_wire(),
                        offer,
                        action_id: action_id.clone(),
                        row_id: 0,
                    });
                }
            });
            self.toolbar_buttons
                .borrow_mut()
                .push((control.action_id.clone(), btn.clone()));
            self.toolbar_box.append(&btn);
        }

        self.pill_buttons.borrow_mut().clear();
        Self::clear_box(&self.pills_box);
        if next.rows.is_empty() || next.drawer.status == StructuredListStatus::Empty {
            let empty_text = if next.drawer.subtitle.is_empty() {
                "No changed files".to_string()
            } else {
                safe_text(&next.drawer.subtitle)
            };
            self.empty_label.set_label(&empty_text);
            self.scroller.set_visible(false);
            self.empty_label.set_visible(true);
        } else {
            self.empty_label.set_visible(false);
            self.scroller.set_visible(true);
            let current_id = next.drawer.current_id;
            for row in &next.rows {
                let row_id = row.id;
                let path = safe_text(&row.title);
                let subtitle = safe_text(&row.subtitle);
                let meta = safe_text(&row.meta);
                let content = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(6)
                    .build();
                let dot = gtk::Label::builder().label("●").build();
                dot.set_accessible_role(gtk::AccessibleRole::Presentation);
                let is_current = current_id != 0 && row_id == current_id;
                let dot_class = if is_current {
                    "minga-structured-list-tone-accent"
                } else {
                    "minga-structured-list-tone-muted"
                };
                dot.add_css_class(dot_class);
                content.append(&dot);
                if !subtitle.is_empty() {
                    let sub_lbl = gtk::Label::builder()
                        .label(&subtitle)
                        .css_classes(["minga-structured-list-accent"])
                        .build();
                    content.append(&sub_lbl);
                }
                let path_lbl = gtk::Label::builder()
                    .label(&path)
                    .ellipsize(pango::EllipsizeMode::Middle)
                    .max_width_chars(TIMELINE_PILL_MAX_CHARS)
                    .css_classes(["minga-structured-list-row-title"])
                    .build();
                content.append(&path_lbl);
                if !meta.is_empty() {
                    let meta_lbl = gtk::Label::builder()
                        .label(&meta)
                        .css_classes(["minga-structured-list-meta"])
                        .build();
                    content.append(&meta_lbl);
                }
                let btn = gtk::Button::builder()
                    .child(&content)
                    .valign(gtk::Align::Center)
                    .focus_on_click(false)
                    .tooltip_text(format!("Review cumulative changes in {path}"))
                    .css_classes(["minga-structured-list-strip-pill"])
                    .build();
                let a11y = if meta.is_empty() {
                    format!("Review {path}")
                } else {
                    format!("Review {path}, {meta}")
                };
                btn.update_property(&[gtk::accessible::Property::Label(&a11y)]);
                btn.update_state(&[gtk::accessible::State::Selected(Some(is_current))]);
                let sink = self.sink.clone();
                let current_offer = Rc::clone(&self.offer);
                btn.connect_clicked(move |_| {
                    if current_offer.get() == offer && offer != 0 {
                        sink.action(GuiAction::SurfaceAction {
                            surface_id: StructuredListSurface::EditTimeline.to_wire(),
                            offer,
                            action_id: b"review_file".to_vec(),
                            row_id,
                        });
                    }
                });
                self.pill_buttons
                    .borrow_mut()
                    .push((path.clone(), btn.clone()));
                self.pills_box.append(&btn);
            }
        }

        self.root.set_can_target(true);
        self.root.set_visible(true);
        if let Some(target) = focused_target {
            self.restore_focus(target);
        }
    }
}

enum PanelInner {
    Home(HomeSurface),
    Sidebar(SidebarStructuredListView),
    EditTimeline(EditTimelineStripView),
    ExtensionCards(ExtensionPanelCardsView),
}

pub struct Panel {
    inner: PanelInner,
}

impl Panel {
    /// One of [`KINDS`].
    pub fn new(kind: SurfaceKind, sink: IntentSink) -> Panel {
        debug_assert!(KINDS.contains(&kind));
        let inner = match kind {
            SurfaceKind::EmptyState => PanelInner::Home(HomeSurface::new(sink)),
            SurfaceKind::Sidebar => PanelInner::Sidebar(SidebarStructuredListView::new(
                sink,
                StructuredListPlacement::Sidebar,
            )),
            SurfaceKind::EditTimeline => PanelInner::EditTimeline(EditTimelineStripView::new(sink)),
            SurfaceKind::Extension => {
                PanelInner::ExtensionCards(ExtensionPanelCardsView::new(sink))
            }
            _ => unreachable!("panels::KINDS only lists owned surface kinds"),
        };
        Panel { inner }
    }

    /// Returns true while `*home*` is open and its composer input owns keyboard focus.
    pub fn home_composer_owns_input(&self) -> bool {
        match &self.inner {
            PanelInner::Home(home) => home.composer_owns_input(),
            _ => false,
        }
    }

    /// Returns true while `*home*` is open and the BEAM expects its composer to hold focus.
    pub fn home_composer_wants_focus(&self) -> bool {
        match &self.inner {
            PanelInner::Home(home) => home.composer_wants_focus(),
            _ => false,
        }
    }

    /// Returns true while the `*home*` composer `gtk::TextView` has active input-method preedit.
    pub fn home_composer_composing(&self) -> bool {
        match &self.inner {
            PanelInner::Home(home) => home.composer_composing(),
            _ => false,
        }
    }

    /// Restores GTK focus to the `*home*` composer when applicable.
    pub fn grab_home_composer_focus(&self) -> bool {
        match &self.inner {
            PanelInner::Home(home) => home.grab_composer_focus(),
            _ => false,
        }
    }

    /// Returns the `*home*` composer `gtk::TextView` when this panel is `SurfaceKind::EmptyState`.
    pub fn home_composer_view(&self) -> Option<&gtk::TextView> {
        match &self.inner {
            PanelInner::Home(home) => Some(home.composer_view()),
            _ => None,
        }
    }

    /// Routes `Effect::DropResult` to `HomeSurface` when this panel is `SurfaceKind::EmptyState`.
    pub fn handle_home_drop_result(&self, result: &GuiDropResult) {
        if let PanelInner::Home(home) = &self.inner {
            home.handle_drop_result(result);
        }
    }

    /// Clears transient Home drop/refusal state on BEAM reconnect.
    pub fn reset_home_connection_state(&self) {
        if let PanelInner::Home(home) = &self.inner {
            home.reset_connection_state();
        }
    }

    /// Updates available height for docked extension panel extents.
    pub fn set_available_height(&self, height: i32) {
        if let PanelInner::ExtensionCards(view) = &self.inner {
            view.set_available_height(height);
        }
    }

    /// Updates available width and height for docked extension panel extents.
    pub fn set_available_size(&self, width: i32, height: i32) {
        if let PanelInner::ExtensionCards(view) = &self.inner {
            view.set_available_size(width, height);
        }
    }

    /// Returns true while this panel is visible.
    pub fn is_visible(&self) -> bool {
        match &self.inner {
            PanelInner::Sidebar(view) => {
                view.root.is_visible()
                    || view
                        .trailing
                        .as_ref()
                        .is_some_and(|right| right.root.is_visible())
            }
            PanelInner::EditTimeline(view) => view.root.is_visible(),
            PanelInner::Home(_) | PanelInner::ExtensionCards(_) => self.widget().is_visible(),
        }
    }

    /// Returns true while this panel is visible and holds a focusable interactive control.
    pub fn has_focusable_control(&self) -> bool {
        self.first_focusable_control().is_some()
    }

    /// Moves GTK focus to the first enabled interactive control inside this panel.
    pub fn focus_first_control(&self) -> bool {
        self.first_focusable_control()
            .is_some_and(|w| w.grab_focus())
    }

    fn first_focusable_control(&self) -> Option<gtk::Widget> {
        match &self.inner {
            PanelInner::ExtensionCards(view) => view
                .overlay_widgets()
                .iter()
                .find_map(find_first_focusable_control),
            _ => find_first_focusable_control(&self.widget()),
        }
    }

    /// Returns true while this panel is visible and waiting for an async row bind to restore keyboard focus.
    pub fn has_pending_focus(&self) -> bool {
        match &self.inner {
            PanelInner::Sidebar(view) => {
                view.has_pending_focus()
                    || view
                        .trailing
                        .as_ref()
                        .is_some_and(|right| right.has_pending_focus())
            }
            PanelInner::Home(_) | PanelInner::EditTimeline(_) | PanelInner::ExtensionCards(_) => {
                false
            }
        }
    }

    /// Cancels any deferred row focus restoration on this panel.
    pub fn clear_pending_focus(&self) {
        if let PanelInner::Sidebar(view) = &self.inner {
            view.clear_pending_focus();
            if let Some(right) = &view.trailing {
                right.clear_pending_focus();
            }
        }
    }

    /// Capacity before either rail is allocated, using the same reserve as `SidebarBody`.
    pub fn sidebar_slots(&self, width: i32) -> Option<u8> {
        let PanelInner::Sidebar(view) = &self.inner else {
            return None;
        };
        Some(sidebar_body::sidebar_slots(
            width,
            view.vertical_dividers.get(),
        ))
    }

    /// Returns the leading-slot sidebar resize divider widget when this panel is the sidebar.
    pub fn sidebar_divider(&self) -> Option<gtk::Widget> {
        match &self.inner {
            PanelInner::Sidebar(view) => Some(view.sidebar_divider()),
            PanelInner::Home(_) | PanelInner::EditTimeline(_) | PanelInner::ExtensionCards(_) => {
                None
            }
        }
    }

    /// Adjusts the leading-slot sidebar width by `delta_x`, clamping to configured bounds and persisting across refreshes.
    pub fn drag_sidebar_width(&self, delta_x: i32) -> Option<i32> {
        match &self.inner {
            PanelInner::Sidebar(view) => Some(view.drag_sidebar_width(delta_x)),
            PanelInner::Home(_) | PanelInner::EditTimeline(_) | PanelInner::ExtensionCards(_) => {
                None
            }
        }
    }

    /// Clears any user-dragged leading-slot sidebar width and restores the active sidebar default.
    pub fn reset_sidebar_width(&self) {
        if let PanelInner::Sidebar(view) = &self.inner {
            view.reset_sidebar_width();
        }
    }

    /// Dispatches an actionable header hint matching `key_char` when this panel supports header hints.
    pub fn dispatch_hint_key(&self, key_char: char) -> bool {
        match &self.inner {
            PanelInner::Sidebar(view) => view.keyboard_column().dispatch_hint_key(key_char),
            PanelInner::Home(_) | PanelInner::EditTimeline(_) | PanelInner::ExtensionCards(_) => {
                false
            }
        }
    }

    /// Returns true while a sidebar inline filter entry owns GTK keyboard focus.
    pub fn text_entry_focused(&self) -> bool {
        match &self.inner {
            PanelInner::Sidebar(view) => view.keyboard_column().text_entry_focused(),
            PanelInner::Home(_) | PanelInner::EditTimeline(_) | PanelInner::ExtensionCards(_) => {
                false
            }
        }
    }

    /// Commits the focused sidebar filter query and exits filter editing mode.
    pub fn finish_filter(&self) {
        if let PanelInner::Sidebar(view) = &self.inner {
            view.keyboard_column().finish_filter();
        }
    }

    /// Clears the focused sidebar filter query and exits filter editing mode.
    pub fn clear_filter(&self) {
        if let PanelInner::Sidebar(view) = &self.inner {
            view.keyboard_column().clear_filter();
        }
    }

    /// Returns true while this panel is visible and holds GTK keyboard focus.
    pub fn focus_inside(&self) -> bool {
        match &self.inner {
            PanelInner::Sidebar(view) => view.keyboard_column().focus_inside(),
            PanelInner::EditTimeline(view) => view.focus_inside(),
            PanelInner::ExtensionCards(view) => view.overlay_widgets().iter().any(widget_has_focus),
            PanelInner::Home(_) => false,
        }
    }

    pub fn extension_card_keyboard_focus(&self) -> Option<(u64, gtk::Widget)> {
        match &self.inner {
            PanelInner::ExtensionCards(view) => view.keyboard_focus(),
            _ => None,
        }
    }

    fn extension_rail_has_native_focus(&self) -> bool {
        let PanelInner::Sidebar(view) = &self.inner else {
            return false;
        };
        let view = view.keyboard_column();
        view.root.is_visible()
            && view.extensions.borrow().iter().any(|(&id, drawer)| {
                let root = drawer.root_widget();
                id != SESSIONS_INSTANCE
                    && root.is_visible()
                    && widget_has_focus(&root)
                    && !drawer.query_entry_focused()
            })
    }

    /// Gives an explicitly marked rail its native row responder, not the first
    /// control on whichever sidebar happens to be focused.
    pub fn focus_committed_rail(&self, target: CommittedRailFocus) -> bool {
        let PanelInner::Sidebar(left) = &self.inner else {
            return false;
        };
        let column = match target.placement {
            StructuredListPlacement::Sidebar => Some(left),
            StructuredListPlacement::SidebarRight => left.trailing.as_deref(),
            _ => None,
        };
        column.is_some_and(|column| column.request_committed_focus(target))
    }

    pub fn extension_rail_keyboard_focus(&self, chrome: &Chrome) -> Option<(u64, gtk::Widget)> {
        let PanelInner::Sidebar(view) = &self.inner else {
            return None;
        };
        let view = view.keyboard_column();
        let list = chrome
            .structured_lists_for(StructuredListSurface::ExtensionSidebar)
            .find(|list| {
                list.visible()
                    && list.drawer.placement == view.placement
                    && list.drawer.instance_id != SESSIONS_INSTANCE
            })?;
        let drawers = view.extensions.borrow();
        let drawer = drawers.get(&list.drawer.instance_id)?;
        let root = drawer.root_widget();
        (view.root.is_visible()
            && root.is_visible()
            && widget_has_focus(&root)
            && !drawer.query_entry_focused())
        .then_some((list.drawer.offer, root))
    }

    /// Mounts each panel overlay child separately so empty editor space remains click-through.
    pub fn mount_on_overlay(&self, overlay: &gtk::Overlay) {
        match &self.inner {
            PanelInner::Home(home) => overlay.add_overlay(&home.widget()),
            PanelInner::Sidebar(view) => overlay.add_overlay(&view.widget()),
            PanelInner::EditTimeline(view) => overlay.add_overlay(&view.widget()),
            PanelInner::ExtensionCards(view) => view.mount_on_overlay(overlay),
        }
    }

    /// Returns the overlay widgets owned by this panel surface.
    pub fn overlay_widgets(&self) -> Vec<gtk::Widget> {
        match &self.inner {
            PanelInner::Home(home) => vec![home.widget()],
            PanelInner::Sidebar(view) => vec![view.widget()],
            PanelInner::EditTimeline(view) => vec![view.widget()],
            PanelInner::ExtensionCards(view) => view.overlay_widgets().into(),
        }
    }
}

impl Surface for Panel {
    fn trailing_widget(&self) -> Option<gtk::Widget> {
        match &self.inner {
            PanelInner::Sidebar(view) => view.trailing.as_ref().map(|right| right.widget()),
            _ => None,
        }
    }

    fn kind(&self) -> SurfaceKind {
        match &self.inner {
            PanelInner::Home(home) => home.kind(),
            PanelInner::Sidebar(view) => view.kind(),
            PanelInner::EditTimeline(view) => view.kind(),
            PanelInner::ExtensionCards(view) => view.kind(),
        }
    }

    fn widget(&self) -> gtk::Widget {
        match &self.inner {
            PanelInner::Home(home) => home.widget(),
            PanelInner::Sidebar(view) => view.widget(),
            PanelInner::EditTimeline(view) => view.widget(),
            PanelInner::ExtensionCards(view) => view.widget(),
        }
    }

    fn present(&self, model: Presented<'_>) {
        match &self.inner {
            PanelInner::Home(home) => home.present(model),
            PanelInner::Sidebar(view) => view.present(model),
            PanelInner::EditTimeline(view) => view.present(model),
            PanelInner::ExtensionCards(view) => view.present(model),
        }
    }
}

impl Surface for Rc<Panel> {
    fn trailing_widget(&self) -> Option<gtk::Widget> {
        Panel::trailing_widget(self)
    }

    fn kind(&self) -> SurfaceKind {
        Panel::kind(self)
    }

    fn widget(&self) -> gtk::Widget {
        Panel::widget(self)
    }

    fn present(&self, model: Presented<'_>) {
        Panel::present(self, model);
    }
}
