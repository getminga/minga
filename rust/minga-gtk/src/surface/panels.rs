//! Panels: the home screen, sidebars other than the file tree, the edit timeline, extension overlays and panels, and settings.
//!
//! Observatory and Extension Sidebars render through `SidebarStructuredListView` (`gui_structured_list`, `0xBB`). Edit Timeline renders as a compact horizontal strip through `EditTimelineStripView` (`gui_structured_list`, `0xBB`). Extension panels render through `ExtensionPanelCardsView` (`gui_popover_card`, `0xBC`).
//!
//! `gui_config_state` carries the settings panel's data but never opens it, so the settings fallback shows only once a settings surface exists to open. `gui_menu_bar` has no surface on Linux, which has no menu bar (`docs/design/linux.md`).

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::sync::Arc;

use gtk::prelude::*;
use gtk::{gdk, glib, pango};
use gtk4 as gtk;
use minga_frontend_core::StructuredListChrome;
use minga_wire::generated::enums::{
    StructuredListControlKind, StructuredListStatus, StructuredListSurface,
};
use minga_wire::outbound::GuiAction;

use super::drawers::StructuredListDrawer;
use super::fallback::Placeholder;
use super::home::HomeSurface;
use super::popover_card::ExtensionPanelCardsView;
use super::{IntentSink, Presented, Surface, SurfaceKind};
use crate::editor::columns::checked_text;

/// The surfaces this module owns.
pub const KINDS: [SurfaceKind; 5] = [
    SurfaceKind::EmptyState,
    SurfaceKind::Sidebar,
    SurfaceKind::EditTimeline,
    SurfaceKind::Extension,
    SurfaceKind::Settings,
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
    if !root.is_visible() || !root.is_sensitive() {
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

/// Routes `F6`/`Shift+F6` panel cycling, `Escape` return to editor, and native navigation/activation keys for focused Sidebar or Edit Timeline controls.
pub fn route_panel_key_press(
    sidebar: Option<&Panel>,
    edit_timeline: Option<&Panel>,
    restore_editor_focus: impl FnOnce(),
    keyval: gdk::Key,
    state: gdk::ModifierType,
    panel_focus_allowed: bool,
) -> Option<glib::Propagation> {
    route_panel_key_press_with_extra(
        sidebar,
        edit_timeline,
        None,
        restore_editor_focus,
        keyval,
        state,
        panel_focus_allowed,
    )
}

/// Same as [`route_panel_key_press`], with an optional extra focusable button stop (such as the scratch chat's `Move to Project…` button).
pub fn route_panel_key_press_with_extra(
    sidebar: Option<&Panel>,
    edit_timeline: Option<&Panel>,
    extra_control: Option<&gtk::Button>,
    restore_editor_focus: impl FnOnce(),
    keyval: gdk::Key,
    state: gdk::ModifierType,
    panel_focus_allowed: bool,
) -> Option<glib::Propagation> {
    let extras: Vec<gtk::Widget> = extra_control
        .map(|b| b.clone().upcast::<gtk::Widget>())
        .into_iter()
        .collect();
    route_panel_key_press_with_extras(
        sidebar,
        edit_timeline,
        &extras,
        restore_editor_focus,
        keyval,
        state,
        panel_focus_allowed,
    )
}

/// Same as [`route_panel_key_press`], with zero or more extra focusable widget stops (such as the scratch notice's `Move to Project…` button and the composer's working-folder badge).
pub fn route_panel_key_press_with_extras(
    sidebar: Option<&Panel>,
    edit_timeline: Option<&Panel>,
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
    let has_non_shift_mod = state.intersects(
        gdk::ModifierType::CONTROL_MASK
            | gdk::ModifierType::ALT_MASK
            | gdk::ModifierType::SUPER_MASK,
    );
    if has_non_shift_mod {
        return if entry_focused {
            Some(glib::Propagation::Proceed)
        } else {
            None
        };
    }
    let sidebar_focused = sidebar.is_some_and(Panel::focus_inside);
    let timeline_focused = edit_timeline.is_some_and(Panel::focus_inside);
    let ready_extras: Vec<&gtk::Widget> = extra_controls
        .iter()
        .filter(|w| w.is_visible() && w.is_sensitive())
        .collect();
    let focused_extra_idx = ready_extras.iter().position(|w| widget_has_focus(w));
    let any_panel_focused = sidebar_focused || timeline_focused || focused_extra_idx.is_some();

    if keyval == gdk::Key::F6 {
        let sidebar_ready = sidebar.filter(|p| p.has_focusable_control());
        let timeline_ready = edit_timeline.filter(|p| p.has_focusable_control());
        if sidebar_ready.is_none() && timeline_ready.is_none() && ready_extras.is_empty() {
            return None;
        }
        let mut stops: Vec<(u8, usize)> = vec![(0, 0)];
        if sidebar_ready.is_some() {
            stops.push((1, 0));
        }
        if timeline_ready.is_some() {
            stops.push((2, 0));
        }
        for idx in 0..ready_extras.len() {
            stops.push((3, idx));
        }
        let current = if sidebar_focused {
            (1, 0)
        } else if timeline_focused {
            (2, 0)
        } else if let Some(idx) = focused_extra_idx {
            (3, idx)
        } else {
            (0, 0)
        };
        let pos = stops.iter().position(|&s| s == current).unwrap_or(0);
        let next_pos = if state.contains(gdk::ModifierType::SHIFT_MASK) {
            (pos + stops.len() - 1) % stops.len()
        } else {
            (pos + 1) % stops.len()
        };
        match stops[next_pos] {
            (1, _) => {
                if let Some(p) = sidebar_ready {
                    let _ = p.focus_first_control();
                }
            }
            (2, _) => {
                if let Some(p) = sidebar {
                    p.clear_pending_focus();
                }
                if let Some(p) = timeline_ready {
                    let _ = p.focus_first_control();
                }
            }
            (3, idx) => {
                if let Some(p) = sidebar {
                    p.clear_pending_focus();
                }
                let widget = ready_extras[idx];
                if !widget.grab_focus()
                    && let Some(inner) = find_first_focusable_control(widget)
                {
                    let _ = inner.grab_focus();
                }
            }
            _ => {
                if let Some(p) = sidebar {
                    p.clear_pending_focus();
                }
                restore_editor_focus();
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
    let is_tab = matches!(keyval, gdk::Key::Tab | gdk::Key::ISO_Left_Tab);
    let is_nav = matches!(
        keyval,
        gdk::Key::Up
            | gdk::Key::Down
            | gdk::Key::Left
            | gdk::Key::Right
            | gdk::Key::Home
            | gdk::Key::End
            | gdk::Key::Page_Up
            | gdk::Key::Page_Down
    );
    let is_activate = matches!(
        keyval,
        gdk::Key::Return | gdk::Key::KP_Enter | gdk::Key::space
    ) && !state.contains(gdk::ModifierType::SHIFT_MASK);
    if is_tab || is_nav || is_activate {
        return Some(glib::Propagation::Proceed);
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

struct SidebarStructuredListView {
    sink: IntentSink,
    root: gtk::Box,
    content: gtk::Box,
    divider: gtk::Box,
    user_width: Rc<Cell<Option<i32>>>,
    default_width: Rc<Cell<i32>>,
    observatory: Rc<StructuredListDrawer>,
    extensions: RefCell<HashMap<u64, Rc<StructuredListDrawer>>>,
}

impl SidebarStructuredListView {
    fn new(sink: IntentSink) -> Self {
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .width_request(EXTENSION_SIDEBAR_WIDTH_PX)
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
        let default_width = Rc::new(Cell::new(EXTENSION_SIDEBAR_WIDTH_PX));

        let drag = gtk::GestureDrag::builder().button(1).build();
        let drag_start = Rc::new(Cell::new(None::<(i32, Option<f64>)>));
        let capture = Rc::clone(&drag_start);
        let root_weak = root.downgrade();
        drag.connect_drag_begin(move |gesture, _, _| {
            capture.set(root_weak.upgrade().map(|r| {
                let start_width = r.width().max(r.width_request());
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
                let next = clamped_sidebar_width(start_width, delta_x);
                width_store.set(Some(next));
                r.set_width_request(next);
            }
        });
        let capture = Rc::clone(&drag_start);
        drag.connect_drag_end(move |_, _, _| {
            capture.set(None);
        });
        divider.add_controller(drag);

        let double_click = gtk::GestureClick::builder().button(1).build();
        let width_reset = Rc::clone(&user_width);
        let default_reset = Rc::clone(&default_width);
        let root_weak = root.downgrade();
        double_click.connect_pressed(move |_, n_press, _, _| {
            if n_press == 2
                && let Some(r) = root_weak.upgrade()
            {
                width_reset.set(None);
                r.set_width_request(default_reset.get());
            }
        });
        divider.add_controller(double_click);

        let observatory = Rc::new(StructuredListDrawer::new_sidebar(
            StructuredListSurface::Observatory,
            sink.clone(),
        ));
        content.append(&observatory.root_widget());
        root.append(&content);
        root.append(&divider);

        Self {
            sink,
            root,
            content,
            divider,
            user_width,
            default_width,
            observatory,
            extensions: RefCell::new(HashMap::new()),
        }
    }

    fn sidebar_divider(&self) -> gtk::Widget {
        self.divider.clone().upcast()
    }

    fn drag_sidebar_width(&self, delta_x: i32) -> i32 {
        let start_width = self.root.width().max(self.root.width_request());
        let next = clamped_sidebar_width(start_width, f64::from(delta_x));
        self.user_width.set(Some(next));
        self.root.set_width_request(next);
        next
    }

    fn reset_sidebar_width(&self) {
        self.user_width.set(None);
        self.root.set_width_request(self.default_width.get());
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
        self.observatory.has_pending_focus()
            || self
                .extensions
                .borrow()
                .values()
                .any(|drawer| drawer.has_pending_focus())
    }

    fn clear_pending_focus(&self) {
        self.observatory.clear_pending_focus();
        for drawer in self.extensions.borrow().values() {
            drawer.clear_pending_focus();
        }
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
        let obs = model
            .chrome
            .structured_list(StructuredListSurface::Observatory)
            .filter(|list| list.visible());
        let visible_exts: Vec<&StructuredListChrome> = model
            .chrome
            .structured_lists_for(StructuredListSurface::ExtensionSidebar)
            .filter(|list| list.visible())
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

        let active = super::active_leading_sidebar(model.chrome);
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
                        drawer.present_chrome(Some(list));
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
        self.default_width.set(default_width);
        self.root
            .set_width_request(self.user_width.get().unwrap_or(default_width));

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
    Placeholder(Placeholder),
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
            SurfaceKind::Sidebar => PanelInner::Sidebar(SidebarStructuredListView::new(sink)),
            SurfaceKind::EditTimeline => PanelInner::EditTimeline(EditTimelineStripView::new(sink)),
            SurfaceKind::Extension => {
                PanelInner::ExtensionCards(ExtensionPanelCardsView::new(sink))
            }
            _ => PanelInner::Placeholder(Placeholder::new(kind)),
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
            PanelInner::Sidebar(view) => view.root.is_visible(),
            PanelInner::EditTimeline(view) => view.root.is_visible(),
            PanelInner::Home(_) | PanelInner::ExtensionCards(_) | PanelInner::Placeholder(_) => {
                self.widget().is_visible()
            }
        }
    }

    /// Returns true while this panel is visible and holds a focusable interactive control.
    pub fn has_focusable_control(&self) -> bool {
        self.is_visible() && find_first_focusable_control(&self.widget()).is_some()
    }

    /// Moves GTK focus to the first enabled interactive control inside this panel.
    pub fn focus_first_control(&self) -> bool {
        if !self.is_visible() {
            return false;
        }
        find_first_focusable_control(&self.widget()).is_some_and(|w| w.grab_focus())
    }

    /// Returns true while this panel is visible and waiting for an async row bind to restore keyboard focus.
    pub fn has_pending_focus(&self) -> bool {
        match &self.inner {
            PanelInner::Sidebar(view) => view.has_pending_focus(),
            PanelInner::Home(_)
            | PanelInner::EditTimeline(_)
            | PanelInner::ExtensionCards(_)
            | PanelInner::Placeholder(_) => false,
        }
    }

    /// Cancels any deferred row focus restoration on this panel.
    pub fn clear_pending_focus(&self) {
        if let PanelInner::Sidebar(view) = &self.inner {
            view.clear_pending_focus();
        }
    }

    /// Returns the leading-slot sidebar resize divider widget when this panel is the sidebar.
    pub fn sidebar_divider(&self) -> Option<gtk::Widget> {
        match &self.inner {
            PanelInner::Sidebar(view) => Some(view.sidebar_divider()),
            PanelInner::Home(_)
            | PanelInner::EditTimeline(_)
            | PanelInner::ExtensionCards(_)
            | PanelInner::Placeholder(_) => None,
        }
    }

    /// Adjusts the leading-slot sidebar width by `delta_x`, clamping to configured bounds and persisting across refreshes.
    pub fn drag_sidebar_width(&self, delta_x: i32) -> Option<i32> {
        match &self.inner {
            PanelInner::Sidebar(view) => Some(view.drag_sidebar_width(delta_x)),
            PanelInner::Home(_)
            | PanelInner::EditTimeline(_)
            | PanelInner::ExtensionCards(_)
            | PanelInner::Placeholder(_) => None,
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
            PanelInner::Sidebar(view) => view.dispatch_hint_key(key_char),
            PanelInner::Home(_)
            | PanelInner::EditTimeline(_)
            | PanelInner::ExtensionCards(_)
            | PanelInner::Placeholder(_) => false,
        }
    }

    /// Returns true while a sidebar inline filter entry owns GTK keyboard focus.
    pub fn text_entry_focused(&self) -> bool {
        match &self.inner {
            PanelInner::Sidebar(view) => view.text_entry_focused(),
            PanelInner::Home(_)
            | PanelInner::EditTimeline(_)
            | PanelInner::ExtensionCards(_)
            | PanelInner::Placeholder(_) => false,
        }
    }

    /// Commits the focused sidebar filter query and exits filter editing mode.
    pub fn finish_filter(&self) {
        if let PanelInner::Sidebar(view) = &self.inner {
            view.finish_filter();
        }
    }

    /// Clears the focused sidebar filter query and exits filter editing mode.
    pub fn clear_filter(&self) {
        if let PanelInner::Sidebar(view) = &self.inner {
            view.clear_filter();
        }
    }

    /// Returns true while this panel is visible and holds GTK keyboard focus.
    pub fn focus_inside(&self) -> bool {
        match &self.inner {
            PanelInner::Sidebar(view) => view.focus_inside(),
            PanelInner::EditTimeline(view) => view.focus_inside(),
            PanelInner::Home(_) | PanelInner::ExtensionCards(_) | PanelInner::Placeholder(_) => {
                false
            }
        }
    }

    /// Mounts each panel overlay child separately so empty editor space remains click-through.
    pub fn mount_on_overlay(&self, overlay: &gtk::Overlay) {
        match &self.inner {
            PanelInner::Home(home) => overlay.add_overlay(&home.widget()),
            PanelInner::Sidebar(view) => overlay.add_overlay(&view.widget()),
            PanelInner::EditTimeline(view) => overlay.add_overlay(&view.widget()),
            PanelInner::ExtensionCards(view) => view.mount_on_overlay(overlay),
            PanelInner::Placeholder(placeholder) => overlay.add_overlay(&placeholder.widget()),
        }
    }

    /// Returns the overlay widgets owned by this panel surface.
    pub fn overlay_widgets(&self) -> Vec<gtk::Widget> {
        match &self.inner {
            PanelInner::Home(home) => vec![home.widget()],
            PanelInner::Sidebar(view) => vec![view.widget()],
            PanelInner::EditTimeline(view) => vec![view.widget()],
            PanelInner::ExtensionCards(view) => view.overlay_widgets().into(),
            PanelInner::Placeholder(placeholder) => vec![placeholder.widget()],
        }
    }
}

impl Surface for Panel {
    fn kind(&self) -> SurfaceKind {
        match &self.inner {
            PanelInner::Home(home) => home.kind(),
            PanelInner::Sidebar(view) => view.kind(),
            PanelInner::EditTimeline(view) => view.kind(),
            PanelInner::ExtensionCards(view) => view.kind(),
            PanelInner::Placeholder(placeholder) => placeholder.kind(),
        }
    }

    fn widget(&self) -> gtk::Widget {
        match &self.inner {
            PanelInner::Home(home) => home.widget(),
            PanelInner::Sidebar(view) => view.widget(),
            PanelInner::EditTimeline(view) => view.widget(),
            PanelInner::ExtensionCards(view) => view.widget(),
            PanelInner::Placeholder(placeholder) => placeholder.widget(),
        }
    }

    fn present(&self, model: Presented<'_>) {
        match &self.inner {
            PanelInner::Home(home) => home.present(model),
            PanelInner::Sidebar(view) => view.present(model),
            PanelInner::EditTimeline(view) => view.present(model),
            PanelInner::ExtensionCards(view) => view.present(model),
            PanelInner::Placeholder(placeholder) => placeholder.present(model),
        }
    }
}

impl Surface for Rc<Panel> {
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
