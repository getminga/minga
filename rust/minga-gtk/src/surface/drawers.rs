//! Structured list drawers: Diagnostics (`SurfaceKind::DiagnosticsDrawer`) and Quickfix (`SurfaceKind::QuickfixDrawer`), rendered from `gui_structured_list` (0xBB).
//!
//! The BEAM owns all titles, row text, glyphs, tones, flags, hints, empty-state remedies, selection and current markers; GTK draws them natively and emits `GuiAction::SurfaceAction` (0x89) echoing the displayed `surface_id` and `offer`.

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::sync::Arc;

use gtk::prelude::*;
use gtk::{glib, pango};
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

struct Actions {
    sink: IntentSink,
    surface_id: u8,
    offer: Cell<u64>,
}

impl Actions {
    fn send(&self, action_id: Vec<u8>, row_id: u64) {
        let offer = self.offer.get();
        if offer != 0 && !action_id.is_empty() && action_id.len() <= u8::MAX as usize {
            self.sink.action(GuiAction::SurfaceAction {
                surface_id: self.surface_id,
                offer,
                action_id,
                row_id,
            });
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
    list: gtk::Box,
    actions: Rc<Actions>,
    current: RefCell<Option<Arc<StructuredListChrome>>>,
    row_widgets: RefCell<Vec<(u64, gtk::Button)>>,
    showing_empty: Cell<bool>,
    revealed: Cell<u64>,
    available: Cell<i32>,
}

impl StructuredListDrawer {
    pub fn new(kind: SurfaceKind, sink: IntentSink) -> Self {
        let surface = match kind {
            SurfaceKind::QuickfixDrawer => StructuredListSurface::Quickfix,
            _ => StructuredListSurface::Diagnostics,
        };
        let actions = Rc::new(Actions {
            sink,
            surface_id: surface as u8,
            offer: Cell::new(0),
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

        let list = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::ROW_GAP_PX as i32)
            .css_classes(["minga-structured-list-body"])
            .build();
        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .vexpand(true)
            .hexpand(true)
            .child(&list)
            .build();

        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .visible(false)
            .css_classes(["minga-structured-list-drawer"])
            .build();
        root.append(&header);
        root.append(&scroller);

        Self {
            kind,
            surface,
            root,
            title,
            hints_box,
            scroller,
            list,
            actions,
            current: RefCell::new(None),
            row_widgets: RefCell::new(Vec::new()),
            showing_empty: Cell::new(false),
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
            self.actions.offer.set(0);
            self.revealed.set(0);
            self.clear_rows();
            self.clear_hints();
            self.root.set_visible(false);
            return;
        };

        let drawer = &next.drawer;
        let same_offer = self
            .current
            .borrow()
            .as_ref()
            .is_some_and(|prev| prev.drawer.offer == drawer.offer);
        let same_rows = self
            .current
            .borrow()
            .as_ref()
            .is_some_and(|prev| Arc::ptr_eq(&prev.rows, &next.rows));
        let show_current_arrow = drawer.flags & FLAG_SHOW_CURRENT_ARROW != 0;
        let prev_show_arrow = self
            .current
            .borrow()
            .as_ref()
            .is_some_and(|prev| prev.drawer.flags & FLAG_SHOW_CURRENT_ARROW != 0);
        let same_cmd = self
            .current
            .borrow()
            .as_ref()
            .is_some_and(|prev| prev.drawer == *drawer && Arc::ptr_eq(&prev.rows, &next.rows));
        if same_cmd {
            return;
        }
        *self.current.borrow_mut() = Some(Arc::new(next.clone()));

        let focused = drawer.focused != 0;
        let requires_focus = drawer.flags & FLAG_REQUIRES_FOCUS_FOR_HIT_TESTING != 0;
        let allows_hits = !requires_focus || focused;

        self.actions.offer.set(drawer.offer);
        if !same_offer {
            self.revealed.set(0);
        }

        self.present_header(drawer, allows_hits);
        toggle_class(&self.root, "minga-structured-list-focused", focused);
        self.root.set_can_target(allows_hits);

        if !drawer.empty.title.is_empty() {
            self.present_empty(drawer, allows_hits);
        } else {
            if !same_rows
                || !same_offer
                || prev_show_arrow != show_current_arrow
                || self.showing_empty.get()
                || self.row_widgets.borrow().len() != next.rows.len()
            {
                self.rebuild_rows(drawer, &next.rows);
            }
            self.update_row_states(drawer, allows_hits);
            self.reveal(drawer);
        }

        self.apply_height();
        self.root.set_visible(true);
    }

    fn present_header(&self, drawer: &GuiStructuredList, allows_hits: bool) {
        let title_text = checked_text(&drawer.title);
        self.title.set_label(&title_text);
        self.title.set_hexpand(false);
        self.root
            .update_property(&[gtk::accessible::Property::Label(title_text.as_ref())]);
        self.clear_hints();
        for hint in &drawer.hints {
            self.hints_box
                .append(&build_hint_widget(hint, &self.actions, allows_hits));
        }
    }

    fn present_empty(&self, drawer: &GuiStructuredList, allows_hits: bool) {
        self.clear_rows();
        self.showing_empty.set(true);
        self.revealed.set(0);
        let empty = &drawer.empty;
        let wrapper = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::ROW_GAP_PX as i32)
            .css_classes(["minga-structured-list-empty"])
            .build();
        let heading = gtk::Label::builder()
            .label(checked_text(&empty.title))
            .xalign(0.0)
            .accessible_role(gtk::AccessibleRole::Heading)
            .css_classes(["minga-structured-list-empty-title"])
            .build();
        wrapper.append(&heading);
        if !empty.why.is_empty() {
            let why = gtk::Label::builder()
                .label(checked_text(&empty.why))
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
                    .label(checked_text(&action.key))
                    .css_classes(["minga-structured-list-key"])
                    .build();
                key.set_accessible_role(gtk::AccessibleRole::Presentation);
                row.append(&key);
            }
            let label = gtk::Label::builder()
                .label(checked_text(&action.label))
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
            button.connect_clicked(move |_| actions.send(action_id.clone(), 0));
            wrapper.append(&button);
        }
        self.list.append(&wrapper);
    }

    fn rebuild_rows(&self, drawer: &GuiStructuredList, rows: &[StructuredListRow]) {
        self.clear_rows();
        let show_current_arrow = drawer.flags & FLAG_SHOW_CURRENT_ARROW != 0;
        let mut widgets = Vec::with_capacity(rows.len());
        for row in rows {
            let button = build_row_widget(row, show_current_arrow, &self.actions);
            self.list.append(&button);
            widgets.push((row.id, button));
        }
        *self.row_widgets.borrow_mut() = widgets;
    }

    fn update_row_states(&self, drawer: &GuiStructuredList, allows_hits: bool) {
        let focused = drawer.focused != 0;
        let show_current_arrow = drawer.flags & FLAG_SHOW_CURRENT_ARROW != 0;
        let selection_only_focused = drawer.flags & FLAG_SELECTION_ONLY_WHEN_FOCUSED != 0;
        for (id, button) in self.row_widgets.borrow().iter() {
            let selected = (!selection_only_focused || focused) && *id == drawer.selected_id;
            let current = show_current_arrow && *id == drawer.current_id;
            toggle_class(button, "minga-structured-list-selected", selected);
            toggle_class(button, "minga-structured-list-current", current);
            button.set_sensitive(allows_hits);
            button.update_state(&[gtk::accessible::State::Selected(Some(selected))]);
            if show_current_arrow
                && let Some(icon) = button.first_child().and_then(|c| c.first_child())
                && let Ok(label) = icon.downcast::<gtk::Label>()
            {
                label.set_label(if current { "→" } else { "" });
            }
        }
    }

    fn reveal(&self, drawer: &GuiStructuredList) {
        let target_id = drawer.selected_id;
        if target_id == 0 || target_id == self.revealed.replace(target_id) {
            return;
        }
        let target = self
            .row_widgets
            .borrow()
            .iter()
            .find(|(id, _)| *id == target_id)
            .map(|(_, btn)| btn.clone());
        let Some(row) = target else {
            return;
        };
        let scroller = self.scroller.clone();
        let list = self.list.clone();
        glib::idle_add_local_once(move || {
            let adjustment = scroller.vadjustment();
            if let Some(bounds) = row.compute_bounds(&list) {
                let top = f64::from(bounds.y());
                let bottom = top + f64::from(bounds.height());
                let page = adjustment.page_size();
                if top < adjustment.value() || bottom > adjustment.value() + page {
                    adjustment.set_value((top - page / 2.0).max(0.0));
                }
            }
        });
    }

    fn clear_rows(&self) {
        self.showing_empty.set(false);
        self.row_widgets.borrow_mut().clear();
        while let Some(child) = self.list.first_child() {
            self.list.remove(&child);
        }
    }

    fn clear_hints(&self) {
        while let Some(child) = self.hints_box.first_child() {
            self.hints_box.remove(&child);
        }
    }
}

fn build_hint_widget(
    hint: &StructuredListHint,
    actions: &Rc<Actions>,
    allows_hits: bool,
) -> gtk::Widget {
    let key_text = checked_text(&hint.key);
    let label_text = checked_text(&hint.label);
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
            checked_text(&hint.accessibility_label).into_owned()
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
        button.connect_clicked(move |_| actions.send(action_id.clone(), 0));
        button.upcast()
    }
}

fn build_row_widget(
    row: &StructuredListRow,
    show_current_arrow: bool,
    actions: &Rc<Actions>,
) -> gtk::Button {
    let line = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::HEADER_GAP_PX as i32)
        .build();

    if show_current_arrow {
        let arrow = gtk::Label::builder()
            .width_chars(2)
            .xalign(0.5)
            .css_classes(["minga-structured-list-arrow"])
            .build();
        arrow.set_accessible_role(gtk::AccessibleRole::Presentation);
        line.append(&arrow);
    } else if let Some(glyph_text) = glyph_mark(row.glyph) {
        let icon = gtk::Label::builder()
            .label(glyph_text)
            .xalign(0.5)
            .css_classes(["minga-structured-list-icon", tone_class(row.tone)])
            .build();
        icon.set_accessible_role(gtk::AccessibleRole::Presentation);
        line.append(&icon);
    }

    let title_text = checked_text(&row.title);
    let ellipsize = if row.flags & ROW_TITLE_TRUNCATE_HEAD != 0 {
        pango::EllipsizeMode::Start
    } else {
        pango::EllipsizeMode::End
    };
    let title = gtk::Label::builder()
        .label(title_text.as_ref())
        .xalign(0.0)
        .ellipsize(ellipsize)
        .css_classes(["minga-structured-list-row-title"])
        .build();
    if row.flags & ROW_TITLE_ACCENT != 0 {
        title.add_css_class("minga-structured-list-accent");
    }
    line.append(&title);

    let subtitle_text = checked_text(&row.subtitle);
    if !row.subtitle.is_empty() {
        let subtitle = gtk::Label::builder()
            .label(subtitle_text.as_ref())
            .xalign(0.0)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-structured-list-row-subtitle"])
            .build();
        line.append(&subtitle);
    }

    let spacer = gtk::Box::builder().hexpand(true).build();
    spacer.set_accessible_role(gtk::AccessibleRole::Presentation);
    line.append(&spacer);

    if !row.badge.is_empty() {
        let badge = gtk::Label::builder()
            .label(checked_text(&row.badge))
            .css_classes(["minga-structured-list-badge"])
            .build();
        line.append(&badge);
    }
    if !row.meta.is_empty() {
        let meta = gtk::Label::builder()
            .label(checked_text(&row.meta))
            .xalign(1.0)
            .css_classes(["minga-structured-list-meta"])
            .build();
        line.append(&meta);
    }

    let button = gtk::Button::builder()
        .child(&line)
        .hexpand(true)
        .focus_on_click(false)
        .css_classes(["minga-structured-list-row", tone_class(row.tone)])
        .build();
    if row.flags & ROW_TINTED != 0 {
        button.add_css_class("minga-structured-list-tinted");
    }
    if row.flags & ROW_EDGE_MARK != 0 {
        button.add_css_class("minga-structured-list-edge");
    }

    let a11y_label = if row.subtitle.is_empty() {
        title_text.into_owned()
    } else {
        format!("{title_text}, {subtitle_text}")
    };
    button.update_property(&[gtk::accessible::Property::Label(&a11y_label)]);

    let row_id = row.id;
    let actions = Rc::clone(actions);
    button.connect_clicked(move |_| actions.send(b"visit".to_vec(), row_id));
    button
}

fn glyph_mark(glyph: StructuredListGlyph) -> Option<&'static str> {
    match glyph {
        StructuredListGlyph::None | StructuredListGlyph::CurrentArrow => None,
        StructuredListGlyph::Error => Some("×"),
        StructuredListGlyph::Warning => Some("!"),
        StructuredListGlyph::Info => Some("i"),
        StructuredListGlyph::Hint => Some("○"),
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
    }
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
