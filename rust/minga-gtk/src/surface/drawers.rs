//! Structured list drawers: Diagnostics (`SurfaceKind::DiagnosticsDrawer`) and Quickfix (`SurfaceKind::QuickfixDrawer`), rendered from `gui_structured_list` (0xBB).
//!
//! The BEAM owns all titles, row text, glyphs, tones, flags, hints, empty-state remedies, selection and current markers; GTK draws them natively inside a virtualized `gtk::ListView` and emits `GuiAction::SurfaceAction` (0x89) echoing the displayed `surface_id` and `offer`.

use std::borrow::Cow;
use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::rc::Rc;
use std::sync::Arc;

use gtk::prelude::*;
use gtk::{gio, glib, pango};
use gtk4 as gtk;
use minga_frontend_core::StructuredListChrome;
use minga_wire::generated::enums::{
    StructuredListGlyph, StructuredListSurface, StructuredListTone,
};
use minga_wire::generated::messages::{GuiStructuredList, StructuredListHint, StructuredListRow};
use minga_wire::outbound::GuiAction;

use super::{IntentSink, Presented, Surface, SurfaceKind};
use crate::editor::columns::checked_text;
use crate::style::metrics::list_drawer as metrics;

/// The surfaces this module owns.
pub const KINDS: [SurfaceKind; 2] = [SurfaceKind::DiagnosticsDrawer, SurfaceKind::QuickfixDrawer];

// Surface flags (`docs/protocol_schema.toml`, `gui_structured_list`).
const FLAG_REQUIRES_FOCUS_FOR_HIT_TESTING: u8 = 0x01;
const FLAG_SELECTION_ONLY_WHEN_FOCUSED: u8 = 0x02;
const FLAG_SHOW_CURRENT_ARROW: u8 = 0x04;

// Row flags (`docs/protocol_schema.toml`, `structured_list_row`).
const ROW_TITLE_ACCENT: u8 = 0x01;
const ROW_TITLE_TRUNCATE_HEAD: u8 = 0x02;
const ROW_TINTED: u8 = 0x04;
const ROW_EDGE_MARK: u8 = 0x08;

const TONE_CLASSES: [&str; 4] = [
    "minga-structured-list-tone-error",
    "minga-structured-list-tone-warning",
    "minga-structured-list-tone-accent",
    "minga-structured-list-tone-muted",
];

struct Actions {
    sink: IntentSink,
    surface_id: u8,
    offer: Cell<u64>,
    allows_hits: Cell<bool>,
}

impl Actions {
    fn send_current(&self, action_id: Vec<u8>, row_id: u64) {
        self.send_for_offer(self.offer.get(), action_id, row_id);
    }

    fn send_for_offer(&self, offer: u64, action_id: Vec<u8>, row_id: u64) {
        if !self.allows_hits.get() {
            return;
        }
        if offer == 0 || offer != self.offer.get() {
            return;
        }
        if action_id.is_empty() || action_id.len() > u8::MAX as usize {
            return;
        }
        self.sink.action(GuiAction::SurfaceAction {
            surface_id: self.surface_id,
            offer,
            action_id,
            row_id,
        });
    }
}

#[derive(Clone)]
struct ListRow {
    offer: u64,
    rows: Arc<Vec<StructuredListRow>>,
    index: usize,
}

impl ListRow {
    fn row(&self) -> &StructuredListRow {
        &self.rows[self.index]
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct RowViewState {
    offer: u64,
    selected_id: Option<u64>,
    current_id: Option<u64>,
    show_current_arrow: bool,
    selection_only_focused: bool,
    focused: bool,
    allows_hits: bool,
}

impl RowViewState {
    fn from_drawer(drawer: &GuiStructuredList) -> Self {
        let focused = drawer.focused != 0;
        let requires_focus = drawer.flags & FLAG_REQUIRES_FOCUS_FOR_HIT_TESTING != 0;
        let selection_only_focused = drawer.flags & FLAG_SELECTION_ONLY_WHEN_FOCUSED != 0;
        let show_current_arrow = drawer.flags & FLAG_SHOW_CURRENT_ARROW != 0;
        let allows_hits = !requires_focus || focused;
        let selected_id = ((!selection_only_focused || focused) && drawer.selected_id != 0)
            .then_some(drawer.selected_id);
        let current_id =
            (show_current_arrow && drawer.current_id != 0).then_some(drawer.current_id);
        Self {
            offer: drawer.offer,
            selected_id,
            current_id,
            show_current_arrow,
            selection_only_focused,
            focused,
            allows_hits,
        }
    }
}

struct RowWidgets {
    button: gtk::Button,
    lead: gtk::Label,
    title: gtk::Label,
    subtitle: gtk::Label,
    badge: gtk::Label,
    meta: gtk::Label,
    bound: RefCell<Option<ListRow>>,
}

impl RowWidgets {
    fn new(item: &gtk::ListItem, actions: &Rc<Actions>) -> Self {
        let line = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::HEADER_GAP_PX as i32)
            .build();

        let lead = gtk::Label::builder().xalign(0.5).build();
        lead.set_accessible_role(gtk::AccessibleRole::Presentation);

        let title = gtk::Label::builder()
            .xalign(0.0)
            .css_classes(["minga-structured-list-row-title"])
            .build();

        let subtitle = gtk::Label::builder()
            .xalign(0.0)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-structured-list-row-subtitle"])
            .build();

        let spacer = gtk::Box::builder().hexpand(true).build();
        spacer.set_accessible_role(gtk::AccessibleRole::Presentation);

        let badge = gtk::Label::builder()
            .css_classes(["minga-structured-list-badge"])
            .build();

        let meta = gtk::Label::builder()
            .xalign(1.0)
            .css_classes(["minga-structured-list-meta"])
            .build();

        line.append(&lead);
        line.append(&title);
        line.append(&subtitle);
        line.append(&spacer);
        line.append(&badge);
        line.append(&meta);

        let button = gtk::Button::builder()
            .child(&line)
            .hexpand(true)
            .focus_on_click(false)
            .sensitive(false)
            .css_classes(["minga-structured-list-row"])
            .build();

        let weak_item = item.downgrade();
        let actions = Rc::clone(actions);
        button.connect_clicked(move |_| {
            let Some(item) = weak_item.upgrade() else {
                return;
            };
            let Some(boxed) = list_row(&item) else {
                return;
            };
            let (offer, row_id) = {
                let entry = boxed.borrow::<ListRow>();
                (entry.offer, entry.row().id)
            };
            actions.send_for_offer(offer, b"visit".to_vec(), row_id);
        });

        Self {
            button,
            lead,
            title,
            subtitle,
            badge,
            meta,
            bound: RefCell::new(None),
        }
    }

    fn bind(&self, entry: &ListRow, state: RowViewState) {
        let row = entry.row();
        *self.bound.borrow_mut() = Some(entry.clone());

        let title_text = safe_text(&row.title);
        let ellipsize = if row.flags & ROW_TITLE_TRUNCATE_HEAD != 0 {
            pango::EllipsizeMode::Start
        } else {
            pango::EllipsizeMode::End
        };
        self.title.set_label(title_text.as_ref());
        self.title.set_ellipsize(ellipsize);
        toggle_class(
            &self.title,
            "minga-structured-list-accent",
            row.flags & ROW_TITLE_ACCENT != 0,
        );

        if row.subtitle.is_empty() {
            self.subtitle.set_visible(false);
            self.subtitle.set_label("");
        } else {
            self.subtitle.set_label(safe_text(&row.subtitle).as_ref());
            self.subtitle.set_visible(true);
        }

        if row.badge.is_empty() {
            self.badge.set_visible(false);
            self.badge.set_label("");
        } else {
            self.badge.set_label(safe_text(&row.badge).as_ref());
            self.badge.set_visible(true);
        }

        if row.meta.is_empty() {
            self.meta.set_visible(false);
            self.meta.set_label("");
        } else {
            self.meta.set_label(safe_text(&row.meta).as_ref());
            self.meta.set_visible(true);
        }

        set_tone_class(&self.button, row.tone);
        toggle_class(
            &self.button,
            "minga-structured-list-tinted",
            row.flags & ROW_TINTED != 0,
        );
        toggle_class(
            &self.button,
            "minga-structured-list-edge",
            row.flags & ROW_EDGE_MARK != 0,
        );

        self.apply_dynamic_state(state);
    }

    fn unbind(&self) {
        *self.bound.borrow_mut() = None;
    }

    fn apply_dynamic_state(&self, state: RowViewState) {
        let bound = self.bound.borrow();
        let Some(entry) = bound.as_ref() else {
            return;
        };
        let row = entry.row();
        let selected = state.selected_id == Some(row.id);
        let current = state.current_id == Some(row.id);

        toggle_class(&self.button, "minga-structured-list-selected", selected);
        toggle_class(&self.button, "minga-structured-list-current", current);
        self.button.set_sensitive(state.allows_hits);
        self.button
            .update_state(&[gtk::accessible::State::Selected(Some(selected))]);

        let a11y_label = row_accessible_label(row, current);
        self.button
            .update_property(&[gtk::accessible::Property::Label(&a11y_label)]);

        self.apply_leading(row, state.show_current_arrow, current);
    }

    fn apply_leading(&self, row: &StructuredListRow, show_current_arrow: bool, current: bool) {
        clear_tone_classes(&self.lead);
        if show_current_arrow {
            self.lead.remove_css_class("minga-structured-list-icon");
            self.lead.add_css_class("minga-structured-list-arrow");
            self.lead.set_width_chars(2);
            self.lead.set_label(if current { "→" } else { "" });
            self.lead.set_visible(true);
        } else if let Some(glyph_text) = glyph_mark(row.glyph) {
            self.lead.remove_css_class("minga-structured-list-arrow");
            self.lead.add_css_class("minga-structured-list-icon");
            self.lead.add_css_class(tone_class(row.tone));
            self.lead.set_width_chars(-1);
            self.lead.set_label(glyph_text);
            self.lead.set_visible(true);
        } else {
            self.lead.remove_css_class("minga-structured-list-arrow");
            self.lead.remove_css_class("minga-structured-list-icon");
            self.lead.set_width_chars(-1);
            self.lead.set_label("");
            self.lead.set_visible(false);
        }
    }
}

pub struct StructuredListDrawer {
    kind: SurfaceKind,
    surface: StructuredListSurface,
    root: gtk::Box,
    title: gtk::Label,
    hints_box: gtk::Box,
    scroller: gtk::ScrolledWindow,
    list_view: gtk::ListView,
    empty_scroller: gtk::ScrolledWindow,
    empty_box: gtk::Box,
    store: gio::ListStore,
    widgets: Rc<RefCell<HashMap<usize, RowWidgets>>>,
    realized: Rc<RefCell<HashMap<u64, usize>>>,
    view_state: Rc<Cell<RowViewState>>,
    actions: Rc<Actions>,
    current: RefCell<Option<Arc<StructuredListChrome>>>,
    last_hints: RefCell<Option<(u64, bool, Vec<StructuredListHint>)>>,
    revealed: Cell<u64>,
    available: Cell<i32>,
}

impl StructuredListDrawer {
    pub fn new(kind: SurfaceKind, sink: IntentSink) -> Self {
        let surface = match kind {
            SurfaceKind::QuickfixDrawer => StructuredListSurface::Quickfix,
            _ => StructuredListSurface::Diagnostics,
        };
        let list_label = match surface {
            StructuredListSurface::Quickfix => "Quickfix rows",
            _ => "Diagnostics rows",
        };
        let actions = Rc::new(Actions {
            sink,
            surface_id: surface as u8,
            offer: Cell::new(0),
            allows_hits: Cell::new(false),
        });

        let title = gtk::Label::builder()
            .accessible_role(gtk::AccessibleRole::Heading)
            .ellipsize(pango::EllipsizeMode::End)
            .xalign(0.0)
            .css_classes(["minga-structured-list-title"])
            .build();
        let hints_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::HEADER_GAP_PX as i32)
            .valign(gtk::Align::Center)
            .build();
        let spacer = gtk::Box::builder().hexpand(true).build();
        spacer.set_accessible_role(gtk::AccessibleRole::Presentation);
        let header = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::HEADER_GAP_PX as i32)
            .css_classes(["minga-structured-list-header"])
            .build();
        header.append(&title);
        header.append(&spacer);
        header.append(&hints_box);

        let store = gio::ListStore::new::<glib::BoxedAnyObject>();
        let selection = gtk::NoSelection::new(Some(store.clone()));
        let widgets: Rc<RefCell<HashMap<usize, RowWidgets>>> =
            Rc::new(RefCell::new(HashMap::new()));
        let realized: Rc<RefCell<HashMap<u64, usize>>> = Rc::new(RefCell::new(HashMap::new()));
        let view_state = Rc::new(Cell::new(RowViewState::default()));

        let factory = gtk::SignalListItemFactory::new();

        let setup_widgets = Rc::clone(&widgets);
        let setup_actions = Rc::clone(&actions);
        factory.connect_setup(move |_, object| {
            let item = object
                .downcast_ref::<gtk::ListItem>()
                .expect("structured list item");
            item.set_selectable(false);
            item.set_activatable(false);
            item.set_focusable(false);
            let row_widgets = RowWidgets::new(item, &setup_actions);
            item.set_child(Some(&row_widgets.button));
            setup_widgets
                .borrow_mut()
                .insert(item.as_ptr() as usize, row_widgets);
        });

        let bind_widgets = Rc::clone(&widgets);
        let bind_realized = Rc::clone(&realized);
        let bind_state = Rc::clone(&view_state);
        factory.connect_bind(move |_, object| {
            let item = object
                .downcast_ref::<gtk::ListItem>()
                .expect("structured list item");
            let key = item.as_ptr() as usize;
            let Some(boxed) = list_row(item) else {
                return;
            };
            let entry = boxed.borrow::<ListRow>();
            let row_id = entry.row().id;
            if let Some(row_widgets) = bind_widgets.borrow().get(&key) {
                row_widgets.bind(&entry, bind_state.get());
                bind_realized.borrow_mut().insert(row_id, key);
            }
        });

        let unbind_widgets = Rc::clone(&widgets);
        let unbind_realized = Rc::clone(&realized);
        factory.connect_unbind(move |_, object| {
            let item = object
                .downcast_ref::<gtk::ListItem>()
                .expect("structured list item");
            let key = item.as_ptr() as usize;
            let bound_id = unbind_widgets.borrow().get(&key).and_then(|row_widgets| {
                let id = row_widgets
                    .bound
                    .borrow()
                    .as_ref()
                    .map(|entry| entry.row().id);
                row_widgets.unbind();
                id
            });
            if let Some(id) = bound_id {
                let mut map = unbind_realized.borrow_mut();
                if map.get(&id) == Some(&key) {
                    map.remove(&id);
                }
            }
        });

        let teardown_widgets = Rc::clone(&widgets);
        factory.connect_teardown(move |_, object| {
            let item = object
                .downcast_ref::<gtk::ListItem>()
                .expect("structured list item");
            teardown_widgets
                .borrow_mut()
                .remove(&(item.as_ptr() as usize));
        });

        let list_view = gtk::ListView::new(Some(selection), Some(factory));
        list_view.set_focusable(false);
        list_view.add_css_class("minga-structured-list-view");
        list_view.update_property(&[gtk::accessible::Property::Label(list_label)]);

        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .vexpand(true)
            .hexpand(true)
            .child(&list_view)
            .build();

        let empty_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::ROW_GAP_PX as i32)
            .css_classes(["minga-structured-list-body"])
            .build();
        let empty_scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .vexpand(true)
            .hexpand(true)
            .visible(false)
            .child(&empty_box)
            .build();

        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .visible(false)
            .css_classes(["minga-structured-list-drawer"])
            .build();
        root.append(&header);
        root.append(&scroller);
        root.append(&empty_scroller);

        Self {
            kind,
            surface,
            root,
            title,
            hints_box,
            scroller,
            list_view,
            empty_scroller,
            empty_box,
            store,
            widgets,
            realized,
            view_state,
            actions,
            current: RefCell::new(None),
            last_hints: RefCell::new(None),
            revealed: Cell::new(0),
            available: Cell::new(0),
        }
    }

    /// The height of the editor column, which the drawer takes its default share of.
    pub fn set_available_height(&self, height: i32) {
        self.available.set(height);
        self.apply_height();
    }

    fn apply_height(&self) {
        let share = (f64::from(self.available.get()) * metrics::DEFAULT_SHARE) as i32;
        self.root
            .set_height_request(share.max(metrics::MINIMUM_HEIGHT_PX as i32));
    }

    fn present_drawer(&self, next: Option<&StructuredListChrome>) {
        let Some(next) = next.filter(|held| held.visible()) else {
            *self.current.borrow_mut() = None;
            *self.last_hints.borrow_mut() = None;
            self.actions.offer.set(0);
            self.actions.allows_hits.set(false);
            self.view_state.set(RowViewState::default());
            self.revealed.set(0);
            self.clear_empty();
            self.store.remove_all();
            self.clear_hints();
            self.root.set_can_target(false);
            self.root.set_visible(false);
            return;
        };

        let drawer = &next.drawer;
        let (same_offer, same_rows, same_cmd) = {
            let current = self.current.borrow();
            let prev = current.as_ref();
            let same_offer = prev.is_some_and(|p| p.drawer.offer == drawer.offer);
            let same_rows = prev.is_some_and(|p| Arc::ptr_eq(&p.rows, &next.rows));
            let same_cmd =
                prev.is_some_and(|p| p.drawer == *drawer && Arc::ptr_eq(&p.rows, &next.rows));
            (same_offer, same_rows, same_cmd)
        };
        if same_cmd {
            return;
        }

        let prev_state = self.view_state.get();
        let next_state = RowViewState::from_drawer(drawer);

        // Update all shared state and drop borrows before touching `self.store`,
        // because GTK fires bind/unbind callbacks synchronously during splice/remove_all.
        *self.current.borrow_mut() = Some(Arc::new(next.clone()));
        self.actions.offer.set(drawer.offer);
        self.actions.allows_hits.set(next_state.allows_hits);
        self.view_state.set(next_state);
        if !same_offer {
            self.revealed.set(0);
        }

        self.present_header(drawer, next_state.allows_hits);
        toggle_class(
            &self.root,
            "minga-structured-list-focused",
            next_state.focused,
        );
        self.root.set_can_target(next_state.allows_hits);

        if !drawer.empty.title.is_empty() {
            self.present_empty(drawer, next_state.allows_hits);
            self.scroller.set_visible(false);
            self.empty_scroller.set_visible(true);
            self.store.remove_all();
            self.revealed.set(0);
        } else {
            self.empty_scroller.set_visible(false);
            self.clear_empty();
            self.scroller.set_visible(true);

            let needs_splice =
                !same_rows || !same_offer || self.store.n_items() as usize != next.rows.len();
            if needs_splice {
                let items: Vec<glib::BoxedAnyObject> = (0..next.rows.len())
                    .map(|index| {
                        glib::BoxedAnyObject::new(ListRow {
                            offer: drawer.offer,
                            rows: Arc::clone(&next.rows),
                            index,
                        })
                    })
                    .collect();
                self.store.splice(0, self.store.n_items(), &items);
            } else {
                self.update_realized_rows(prev_state, next_state);
            }
            self.reveal(drawer, &next.rows);
        }

        self.apply_height();
        self.root.set_visible(true);
    }

    fn update_realized_rows(&self, prev: RowViewState, next: RowViewState) {
        let widgets = self.widgets.borrow();
        let realized = self.realized.borrow();
        if prev.show_current_arrow != next.show_current_arrow
            || prev.allows_hits != next.allows_hits
        {
            for key in realized.values() {
                if let Some(row_widgets) = widgets.get(key) {
                    row_widgets.apply_dynamic_state(next);
                }
            }
            return;
        }

        let mut changed = [None; 4];
        let mut count = 0;
        for id in [
            prev.selected_id,
            next.selected_id,
            prev.current_id,
            next.current_id,
        ] {
            if let Some(id) = id
                && !changed[..count].contains(&Some(id))
            {
                changed[count] = Some(id);
                count += 1;
            }
        }
        for id in changed[..count].iter().flatten() {
            if let Some(key) = realized.get(id)
                && let Some(row_widgets) = widgets.get(key)
            {
                row_widgets.apply_dynamic_state(next);
            }
        }
    }

    fn present_header(&self, drawer: &GuiStructuredList, allows_hits: bool) {
        let title_text = safe_text(&drawer.title);
        self.title.set_label(title_text.as_ref());
        self.title.set_hexpand(false);
        self.root
            .update_property(&[gtk::accessible::Property::Label(title_text.as_ref())]);

        let unchanged =
            self.last_hints
                .borrow()
                .as_ref()
                .is_some_and(|(offer, prev_hits, hints)| {
                    *offer == drawer.offer && *prev_hits == allows_hits && *hints == drawer.hints
                });
        if unchanged {
            return;
        }
        *self.last_hints.borrow_mut() = Some((drawer.offer, allows_hits, drawer.hints.clone()));

        self.clear_hints();
        for hint in &drawer.hints {
            self.hints_box
                .append(&build_hint_widget(hint, &self.actions, allows_hits));
        }
    }

    fn present_empty(&self, drawer: &GuiStructuredList, allows_hits: bool) {
        self.clear_empty();
        let empty = &drawer.empty;
        let wrapper = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::ROW_GAP_PX as i32)
            .css_classes(["minga-structured-list-empty"])
            .build();
        let heading = gtk::Label::builder()
            .label(safe_text(&empty.title).as_ref())
            .xalign(0.0)
            .accessible_role(gtk::AccessibleRole::Heading)
            .css_classes(["minga-structured-list-empty-title"])
            .build();
        wrapper.append(&heading);
        if !empty.why.is_empty() {
            let why = gtk::Label::builder()
                .label(safe_text(&empty.why).as_ref())
                .xalign(0.0)
                .wrap(true)
                .css_classes(["minga-structured-list-empty-why"])
                .build();
            wrapper.append(&why);
        }
        for (index, action) in empty.actions.iter().enumerate() {
            let selected = index == empty.selected as usize;
            let row = gtk::Box::new(gtk::Orientation::Horizontal, metrics::HEADER_GAP_PX as i32);
            if !action.key.is_empty() {
                let key = gtk::Label::builder()
                    .label(safe_text(&action.key).as_ref())
                    .css_classes(["minga-structured-list-key"])
                    .build();
                key.set_accessible_role(gtk::AccessibleRole::Presentation);
                row.append(&key);
            }
            let label = gtk::Label::builder()
                .label(safe_text(&action.label).as_ref())
                .xalign(0.0)
                .hexpand(true)
                .build();
            row.append(&label);
            let button = gtk::Button::builder()
                .child(&row)
                .hexpand(true)
                .focus_on_click(false)
                .sensitive(allows_hits)
                .css_classes(["minga-structured-list-row"])
                .build();
            toggle_class(&button, "minga-structured-list-selected", selected);
            button.update_state(&[gtk::accessible::State::Selected(Some(selected))]);
            let action_id = action.id.clone();
            let actions = Rc::clone(&self.actions);
            button.connect_clicked(move |_| actions.send_current(action_id.clone(), 0));
            wrapper.append(&button);
        }
        self.empty_box.append(&wrapper);
    }

    fn reveal(&self, drawer: &GuiStructuredList, rows: &[StructuredListRow]) {
        let target_id = drawer.selected_id;
        if target_id == 0 || target_id == self.revealed.replace(target_id) {
            return;
        }
        let Ok(index) = rows.binary_search_by_key(&target_id, |row| row.id) else {
            return;
        };
        if index < self.store.n_items() as usize {
            self.list_view
                .scroll_to(index as u32, gtk::ListScrollFlags::empty(), None);
        }
    }

    fn clear_empty(&self) {
        while let Some(child) = self.empty_box.first_child() {
            self.empty_box.remove(&child);
        }
    }

    fn clear_hints(&self) {
        while let Some(child) = self.hints_box.first_child() {
            self.hints_box.remove(&child);
        }
    }
}

/// Builds the Orca/ATK accessible label for one structured list row.
pub fn row_accessible_label(row: &StructuredListRow, current: bool) -> String {
    let mut parts: Vec<Cow<'_, str>> = Vec::with_capacity(6);
    if let Some(severity) = severity_word(row.glyph) {
        parts.push(Cow::Borrowed(severity));
    }
    let title = safe_text(&row.title);
    if !title.is_empty() {
        parts.push(title);
    }
    if !row.subtitle.is_empty() {
        let subtitle = safe_text(&row.subtitle);
        if !subtitle.is_empty() {
            parts.push(subtitle);
        }
    }
    if !row.badge.is_empty() {
        let badge = safe_text(&row.badge);
        if !badge.is_empty() {
            parts.push(badge);
        }
    }
    if !row.meta.is_empty() {
        let meta = safe_text(&row.meta);
        if !meta.is_empty() {
            parts.push(meta);
        }
    }
    if current {
        parts.push(Cow::Borrowed("current"));
    }
    parts.join(", ")
}

fn severity_word(glyph: StructuredListGlyph) -> Option<&'static str> {
    match glyph {
        StructuredListGlyph::Error => Some("Error"),
        StructuredListGlyph::Warning => Some("Warning"),
        StructuredListGlyph::Info => Some("Info"),
        StructuredListGlyph::Hint => Some("Hint"),
        StructuredListGlyph::None | StructuredListGlyph::CurrentArrow => None,
        #[allow(unreachable_patterns)]
        _ => None,
    }
}

fn safe_text(bytes: &[u8]) -> Cow<'_, str> {
    let text = checked_text(bytes);
    if text.contains('\0') {
        Cow::Owned(text.replace('\0', "\u{FFFD}"))
    } else {
        text
    }
}

fn list_row(item: &gtk::ListItem) -> Option<glib::BoxedAnyObject> {
    item.item()?.downcast().ok()
}

fn build_hint_widget(
    hint: &StructuredListHint,
    actions: &Rc<Actions>,
    allows_hits: bool,
) -> gtk::Widget {
    let key_text = safe_text(&hint.key);
    let label_text = safe_text(&hint.label);
    let content = gtk::Box::new(gtk::Orientation::Horizontal, metrics::CHIP_SIDE_PX as i32);
    let key = gtk::Label::builder()
        .label(key_text.as_ref())
        .css_classes(["minga-structured-list-key"])
        .build();
    key.set_accessible_role(gtk::AccessibleRole::Presentation);
    let label = gtk::Label::builder()
        .label(label_text.as_ref())
        .ellipsize(pango::EllipsizeMode::End)
        .build();
    content.append(&key);
    content.append(&label);

    if hint.action_id.is_empty() {
        let pill = gtk::Box::builder()
            .valign(gtk::Align::Center)
            .css_classes(["minga-structured-list-pill"])
            .build();
        pill.append(&content);
        pill.upcast()
    } else {
        let a11y = if hint.accessibility_label.is_empty() {
            label_text.into_owned()
        } else {
            safe_text(&hint.accessibility_label).into_owned()
        };
        let button = gtk::Button::builder()
            .child(&content)
            .valign(gtk::Align::Center)
            .focus_on_click(false)
            .sensitive(allows_hits)
            .tooltip_text(format!("{a11y} ({key_text})"))
            .css_classes(["minga-structured-list-pill"])
            .build();
        button.update_property(&[
            gtk::accessible::Property::Label(&a11y),
            gtk::accessible::Property::KeyShortcuts(key_text.as_ref()),
        ]);
        let action_id = hint.action_id.clone();
        let actions = Rc::clone(actions);
        button.connect_clicked(move |_| actions.send_current(action_id.clone(), 0));
        button.upcast()
    }
}

fn glyph_mark(glyph: StructuredListGlyph) -> Option<&'static str> {
    match glyph {
        StructuredListGlyph::Error => Some("×"),
        StructuredListGlyph::Warning => Some("!"),
        StructuredListGlyph::Info => Some("i"),
        StructuredListGlyph::Hint => Some("○"),
        StructuredListGlyph::None | StructuredListGlyph::CurrentArrow => None,
        #[allow(unreachable_patterns)]
        _ => None,
    }
}

fn tone_class(tone: StructuredListTone) -> &'static str {
    match tone {
        StructuredListTone::Error => "minga-structured-list-tone-error",
        StructuredListTone::Warning => "minga-structured-list-tone-warning",
        StructuredListTone::Accent => "minga-structured-list-tone-accent",
        StructuredListTone::None | StructuredListTone::Info | StructuredListTone::Hint => {
            "minga-structured-list-tone-muted"
        }
        #[allow(unreachable_patterns)]
        _ => "minga-structured-list-tone-muted",
    }
}

fn clear_tone_classes(widget: &impl IsA<gtk::Widget>) {
    for class in TONE_CLASSES {
        widget.remove_css_class(class);
    }
}

fn set_tone_class(widget: &impl IsA<gtk::Widget>, tone: StructuredListTone) {
    clear_tone_classes(widget);
    widget.add_css_class(tone_class(tone));
}

fn toggle_class(widget: &impl IsA<gtk::Widget>, class: &str, on: bool) {
    if on {
        widget.add_css_class(class);
    } else {
        widget.remove_css_class(class);
    }
}

impl Surface for Rc<StructuredListDrawer> {
    fn kind(&self) -> SurfaceKind {
        self.kind
    }

    fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        self.present_drawer(model.chrome.structured_list(self.surface));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accessible_label_includes_severity_badge_and_meta_for_diagnostics() {
        let row = StructuredListRow {
            id: 1,
            glyph: StructuredListGlyph::Error,
            tone: StructuredListTone::Error,
            flags: ROW_TINTED | ROW_EDGE_MARK,
            title: b"undefined function foo/0".to_vec(),
            badge: b"expert".to_vec(),
            meta: b"12:4".to_vec(),
            ..StructuredListRow::default()
        };
        assert_eq!(
            row_accessible_label(&row, false),
            "Error, undefined function foo/0, expert, 12:4"
        );
    }

    #[test]
    fn accessible_label_announces_current_quickfix_row_and_sanitizes_nul() {
        let row = StructuredListRow {
            id: 2,
            glyph: StructuredListGlyph::None,
            tone: StructuredListTone::Accent,
            flags: ROW_TITLE_ACCENT | ROW_TITLE_TRUNCATE_HEAD,
            title: b"lib/a.ex:12".to_vec(),
            subtitle: b"bad\0text".to_vec(),
            ..StructuredListRow::default()
        };
        assert_eq!(
            row_accessible_label(&row, false),
            "lib/a.ex:12, bad\u{FFFD}text"
        );
        assert_eq!(
            row_accessible_label(&row, true),
            "lib/a.ex:12, bad\u{FFFD}text, current"
        );
    }
}
