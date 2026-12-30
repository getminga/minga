//! Structured list drawers: Diagnostics, Quickfix, Output, and Install Output, rendered from `gui_structured_list` (0xBB).
//!
//! The BEAM owns all titles, row text, glyphs, tones, flags, hints, controls, empty-state remedies, selection, marked and current markers; GTK draws them natively inside a virtualized `gtk::ListView` and emits `GuiAction::SurfaceAction` (0x89) and `GuiAction::SurfaceActionPayload` (0x8A) echoing the displayed `surface_id` and `offer`.

mod banner;
mod frame;
mod viewport;

pub(super) use banner::{ListBanner, conversation_banner};

use std::borrow::Cow;
use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::rc::Rc;
use std::sync::Arc;

use gtk::prelude::*;
use gtk::{gdk, gio, glib, pango};
use gtk4 as gtk;
use minga_frontend_core::StructuredListChrome;
use minga_model::design_tokens::SpineState;
use minga_wire::generated::enums::{
    StructuredListControlKind, StructuredListGlyph, StructuredListStatus, StructuredListSurface,
    StructuredListTone,
};
use minga_wire::generated::messages::{
    GuiStructuredList, StructuredListControl, StructuredListHint, StructuredListRow,
};
use minga_wire::outbound::GuiAction;

use super::agent::pane_label::{MARK_SIZE_PX, build_state_mark};
use super::agent_approval_card::state_mark_role_class;
use super::{IntentSink, Presented, Surface, SurfaceKind};
use crate::editor::columns::checked_text;
use crate::style::metrics::{list_drawer as metrics, spacing};

use frame::DrawerFrame;
use viewport::{RealizedWidgets, Viewport};

/// The surfaces this module owns.
pub const KINDS: [SurfaceKind; 4] = [
    SurfaceKind::DiagnosticsDrawer,
    SurfaceKind::QuickfixDrawer,
    SurfaceKind::OutputDrawer,
    SurfaceKind::InstallOutputDrawer,
];

const DEFAULT_PERCENT: u8 = 40;
const MIN_PERCENT: u8 = 10;
const MAX_PERCENT: u8 = 60;

// Surface flags (`docs/protocol_schema.toml`, `gui_structured_list`).
const FLAG_REQUIRES_FOCUS_FOR_HIT_TESTING: u8 = 0x01;
const FLAG_SELECTION_ONLY_WHEN_FOCUSED: u8 = 0x02;
const FLAG_SHOW_CURRENT_ARROW: u8 = 0x04;
const FLAG_FOLLOW: u8 = 0x08;
const FLAG_RESIZABLE: u8 = 0x10;
const FLAG_CONTIGUOUS_IDS: u8 = 0x20;

// Row flags (`docs/protocol_schema.toml`, `structured_list_row`).
const ROW_TITLE_ACCENT: u8 = 0x01;
const ROW_TITLE_TRUNCATE_HEAD: u8 = 0x02;
const ROW_TINTED: u8 = 0x04;
const ROW_EDGE_MARK: u8 = 0x08;
const ROW_ACTIONABLE: u8 = 0x10;
const ROW_EXPANDABLE: u8 = 0x20;
const ROW_EXPANDED: u8 = 0x40;
const ROW_SECTION_HEADER: u8 = 0x80;

const TREE_INDENT_PX: i32 = 14;
const SPARKLINE_WIDTH_PX: i32 = 36;
const SPARKLINE_HEIGHT_PX: i32 = 14;

// Control flags (`docs/protocol_schema.toml`, `structured_list_control`).
const CONTROL_ACTIVE: u8 = 0x01;
const CONTROL_DISABLED: u8 = 0x02;

const TONE_CLASSES: [&str; 6] = [
    "minga-structured-list-tone-error",
    "minga-structured-list-tone-warning",
    "minga-structured-list-tone-accent",
    "minga-structured-list-tone-success",
    "minga-structured-list-tone-info",
    "minga-structured-list-tone-muted",
];

type BeforeFollowLatest = Option<Box<dyn Fn(u64)>>;
type RowWidgetEntry = (RowWidgets, Rc<RefCell<Option<ListRow>>>);
type RowWidgetMap = Rc<RefCell<HashMap<usize, RowWidgetEntry>>>;
type PendingFocus = Rc<RefCell<Option<(u64, bool, DrawerFocus)>>>;

struct Actions {
    sink: IntentSink,
    surface: StructuredListSurface,
    offer: Cell<u64>,
    allows_hits: Cell<bool>,
    resizable: Cell<bool>,
    on_before_follow_latest: RefCell<BeforeFollowLatest>,
}

impl Actions {
    fn send_for_offer(&self, offer: u64, action_id: Vec<u8>, row_id: u64) {
        let stale_ok =
            self.surface == StructuredListSurface::InstallOutput && action_id == b"close";
        if !self.allows_hits.get() || offer == 0 {
            return;
        }
        if !stale_ok && offer != self.offer.get() {
            return;
        }
        if action_id.is_empty() || action_id.len() > u8::MAX as usize {
            return;
        }
        if action_id == b"follow_latest"
            && let Some(cb) = self.on_before_follow_latest.borrow().as_ref()
        {
            cb(offer);
        }
        self.sink.action(GuiAction::SurfaceAction {
            surface_id: self.surface.to_wire(),
            offer,
            action_id,
            row_id,
        });
    }

    fn send_payload_for_offer(
        &self,
        offer: u64,
        action_id: Vec<u8>,
        row_id: u64,
        aux_id: u64,
        payload: Vec<u8>,
    ) {
        if offer == 0 || offer != self.offer.get() {
            return;
        }
        if action_id.is_empty() || action_id.len() > u8::MAX as usize {
            return;
        }
        self.sink.action(GuiAction::SurfaceActionPayload {
            surface_id: self.surface.to_wire(),
            offer,
            action_id,
            row_id,
            aux_id,
            payload,
        });
    }
}

fn connect_button(
    button: &gtk::Button,
    target: impl Fn() -> Option<(u64, u64)> + 'static,
    activate: impl Fn(u64, u64) + 'static,
) {
    button.set_focus_on_click(false);
    let target = Rc::new(target);
    let pressed = Rc::new(Cell::new(None));
    let capture = gtk::EventControllerLegacy::new();
    capture.set_propagation_phase(gtk::PropagationPhase::Capture);
    let pointer_target = Rc::clone(&target);
    let pointer_press = Rc::clone(&pressed);
    capture.connect_event(move |_, event| {
        match event.event_type() {
            gdk::EventType::ButtonPress | gdk::EventType::TouchBegin | gdk::EventType::KeyPress => {
                pointer_press.set(Some(pointer_target()));
            }
            gdk::EventType::ButtonRelease
            | gdk::EventType::TouchEnd
            | gdk::EventType::TouchCancel
            | gdk::EventType::KeyRelease => {
                let pressed = Rc::clone(&pointer_press);
                let released = pressed.get();
                glib::idle_add_local_once(move || {
                    if pressed.get() == released {
                        pressed.set(None);
                    }
                });
            }
            _ => {}
        }
        glib::Propagation::Proceed
    });
    button.add_controller(capture);
    button.connect_clicked(move |btn| {
        if !btn.is_sensitive() {
            pressed.set(None);
            return;
        }
        if let Some((offer, row)) = pressed.take().unwrap_or_else(|| target()) {
            activate(offer, row);
        }
    });
}

#[derive(Clone)]
struct ListRow {
    offer: u64,
    row: Arc<StructuredListRow>,
    prev_plain_candidate_id: Option<u64>,
}

fn is_plain_ext_row(state: RowViewState, row_id: u64, flags: u8) -> bool {
    state.is_extension_sidebar
        && (flags & ROW_SECTION_HEADER == 0)
        && (flags & ROW_TINTED == 0)
        && state.selected_id != Some(row_id)
        && state.current_id != Some(row_id)
}

fn plain_candidate_id(row: &StructuredListRow) -> Option<u64> {
    if (row.flags & ROW_SECTION_HEADER == 0) && (row.flags & ROW_TINTED == 0) {
        Some(row.id)
    } else {
        None
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct RowViewState {
    offer: u64,
    selected_id: Option<u64>,
    current_id: Option<u64>,
    marked_id: Option<u64>,
    show_current_arrow: bool,
    focused: bool,
    allows_hits: bool,
    is_output: bool,
    is_install_output: bool,
    is_grouped_list: bool,
    is_extension_sidebar: bool,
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
        let current_id = (drawer.current_id != 0).then_some(drawer.current_id);
        let marked_id = (drawer.marked_id != 0).then_some(drawer.marked_id);
        let is_contiguous = drawer.flags & FLAG_CONTIGUOUS_IDS != 0;
        Self {
            offer: drawer.offer,
            selected_id,
            current_id,
            marked_id,
            show_current_arrow,
            focused,
            allows_hits,
            is_output: drawer.surface_id == StructuredListSurface::Output,
            is_install_output: drawer.surface_id == StructuredListSurface::InstallOutput
                && is_contiguous,
            is_grouped_list: drawer.surface_id == StructuredListSurface::InstallOutput
                && !is_contiguous,
            is_extension_sidebar: drawer.surface_id == StructuredListSurface::ExtensionSidebar,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct RowFocusKey {
    id: u64,
    stable: String,
}

impl RowFocusKey {
    fn from_row(surface: StructuredListSurface, row: &StructuredListRow) -> Self {
        Self {
            id: row.id,
            stable: row_stable_key(surface, row),
        }
    }

    fn matches(
        &self,
        surface: StructuredListSurface,
        row: &StructuredListRow,
        match_by_id: bool,
    ) -> bool {
        if match_by_id {
            row.id == self.id
        } else {
            row_stable_key(surface, row) == self.stable
        }
    }

    fn with_id(&self, id: u64) -> Self {
        Self {
            id,
            stable: self.stable.clone(),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum DrawerFocus {
    Hint(Vec<u8>),
    Control(Vec<u8>),
    RowChevron(RowFocusKey),
    RowPrimary(RowFocusKey),
    RowAction(RowFocusKey, Vec<u8>),
}

impl DrawerFocus {
    fn row_key(&self) -> Option<&RowFocusKey> {
        match self {
            DrawerFocus::RowChevron(key)
            | DrawerFocus::RowPrimary(key)
            | DrawerFocus::RowAction(key, _) => Some(key),
            DrawerFocus::Hint(_) | DrawerFocus::Control(_) => None,
        }
    }

    fn with_row_id(&self, id: u64) -> Self {
        match self {
            DrawerFocus::RowChevron(key) => DrawerFocus::RowChevron(key.with_id(id)),
            DrawerFocus::RowPrimary(key) => DrawerFocus::RowPrimary(key.with_id(id)),
            DrawerFocus::RowAction(key, action_id) => {
                DrawerFocus::RowAction(key.with_id(id), action_id.clone())
            }
            DrawerFocus::Hint(_) | DrawerFocus::Control(_) => self.clone(),
        }
    }
}

fn match_row_focus_target<'a>(
    surface: StructuredListSurface,
    rows: impl IntoIterator<Item = &'a StructuredListRow>,
    focus: &DrawerFocus,
    match_by_id: bool,
) -> Option<(DrawerFocus, usize)> {
    let key = focus.row_key()?;
    let mut matched: Option<(usize, &StructuredListRow)> = None;
    let mut count = 0usize;
    for (idx, row) in rows.into_iter().enumerate() {
        if key.matches(surface, row, match_by_id) {
            count += 1;
            matched = Some((idx, row));
        }
    }
    if count == 1
        && let Some((idx, row)) = matched
        && row_has_enabled_focus_target(surface, row, focus)
    {
        Some((focus.with_row_id(row.id), idx))
    } else {
        None
    }
}

fn widget_has_focus(root: &gtk::Widget) -> bool {
    root.root()
        .and_then(|r| r.focus())
        .is_some_and(|w| w == *root || w.is_ancestor(root))
}

fn can_grab_pending_focus(frame: &gtk::Widget) -> bool {
    frame.root().and_then(|r| r.focus()).is_none() || widget_has_focus(frame)
}

fn try_restore_pending_focus(
    btn: &gtk::Button,
    frame: &gtk::Widget,
    widgets_rc: &RowWidgetMap,
    surface: StructuredListSurface,
    key: usize,
    matched_offer: u64,
    pending: &PendingFocus,
) -> bool {
    let Some((offer, match_by_id, pending_target)) = pending.borrow().clone() else {
        return true;
    };
    if offer != matched_offer {
        return true;
    }
    if !can_grab_pending_focus(frame) {
        *pending.borrow_mut() = None;
        return true;
    }
    let still_matches = widgets_rc
        .borrow()
        .get(&key)
        .and_then(|(rw, _)| {
            rw.matching_focus_button(surface, &pending_target, matched_offer, match_by_id)
        })
        .is_some_and(|matched| matched == *btn);
    if !still_matches {
        return true;
    }
    if btn.is_visible() && btn.is_sensitive() && btn.is_mapped() && btn.grab_focus() {
        *pending.borrow_mut() = None;
        return true;
    }
    false
}

fn is_row_control(kind: StructuredListControlKind, is_extension_sidebar: bool) -> bool {
    kind == StructuredListControlKind::RowAction
        || (is_extension_sidebar && kind == StructuredListControlKind::Toolbar)
}

fn row_has_enabled_focus_target(
    surface: StructuredListSurface,
    row: &StructuredListRow,
    focus: &DrawerFocus,
) -> bool {
    match focus {
        DrawerFocus::RowChevron(_) => row.flags & ROW_EXPANDABLE != 0,
        DrawerFocus::RowPrimary(_) => row.flags & ROW_SECTION_HEADER == 0,
        DrawerFocus::RowAction(_, action_id) => row.actions.iter().any(|c| {
            is_row_control(c.kind, surface == StructuredListSurface::ExtensionSidebar)
                && c.action_id == *action_id
                && c.flags & CONTROL_DISABLED == 0
        }),
        DrawerFocus::Hint(_) | DrawerFocus::Control(_) => false,
    }
}

fn row_stable_key(surface: StructuredListSurface, row: &StructuredListRow) -> String {
    match surface {
        StructuredListSurface::Observatory => safe_text(&row.subtitle).into_owned(),
        _ => format!("{}\0{}", safe_text(&row.title), safe_text(&row.subtitle)),
    }
}

enum RowActions {
    Inline(gtk::Box),
    Wrapped(gtk::FlowBox),
}

impl RowActions {
    fn widget(&self) -> &gtk::Widget {
        match self {
            Self::Inline(row) => row.upcast_ref(),
            Self::Wrapped(flow) => flow.upcast_ref(),
        }
    }

    fn clear(&self) {
        while let Some(child) = self.widget().first_child() {
            match self {
                Self::Inline(row) => row.remove(&child),
                Self::Wrapped(flow) => flow.remove(&child),
            }
        }
    }

    fn append(&self, button: &gtk::Button) {
        match self {
            Self::Inline(row) => row.append(button),
            Self::Wrapped(flow) => {
                let child = gtk::FlowBoxChild::builder()
                    .focusable(false)
                    .child(button)
                    .build();
                flow.insert(&child, -1);
            }
        }
    }
}

struct RowWidgets {
    outer: gtk::Box,
    main_row: gtk::Box,
    chevron: gtk::Button,
    button: gtk::Button,
    line: gtk::Box,
    lead: gtk::Label,
    state_mark: RefCell<Option<(SpineState, gtk::DrawingArea)>>,
    title: gtk::Label,
    subtitle: gtk::Label,
    spacer: gtk::Box,
    progress_track: gtk::Box,
    sparkline: gtk::DrawingArea,
    sparkline_data: Rc<RefCell<Vec<u16>>>,
    badge: gtk::Label,
    detail: Option<gtk::Label>,
    meta: gtk::Label,
    visit_button: gtk::Button,
    actions_box: RowActions,
    action_buttons: RefCell<Vec<(Vec<u8>, gtk::Button)>>,
    last_row_actions: RefCell<Vec<StructuredListControl>>,
    trace_button: gtk::Button,
    trace_label: gtk::Label,
    bound: RefCell<Option<ListRow>>,
}

impl RowWidgets {
    fn new(is_extension_sidebar: bool) -> Self {
        let outer = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .css_classes(["minga-structured-list-row-container"])
            .build();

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

        let sparkline_data: Rc<RefCell<Vec<u16>>> = Rc::new(RefCell::new(Vec::new()));
        let sparkline = gtk::DrawingArea::builder()
            .content_width(SPARKLINE_WIDTH_PX)
            .content_height(SPARKLINE_HEIGHT_PX)
            .valign(gtk::Align::Center)
            .visible(false)
            .css_classes(["minga-structured-list-sparkline"])
            .build();
        sparkline.set_accessible_role(gtk::AccessibleRole::Presentation);
        let draw_data = Rc::clone(&sparkline_data);
        sparkline.set_draw_func(move |widget, cr, width, height| {
            let samples = draw_data.borrow();
            if samples.is_empty() || width <= 0 || height <= 0 {
                return;
            }
            let color = widget.color();
            let w = f64::from(width);
            let h = f64::from(height);
            let count = samples.len();
            let step = if count > 1 {
                w / f64::from((count - 1) as u32)
            } else {
                w
            };
            cr.set_source_rgba(
                f64::from(color.red()),
                f64::from(color.green()),
                f64::from(color.blue()),
                0.2,
            );
            cr.move_to(0.0, h);
            for (idx, sample) in samples.iter().enumerate() {
                let x = if count > 1 {
                    step * f64::from(idx as u32)
                } else {
                    w
                };
                let y = h - (f64::from(*sample) / 65_535.0).clamp(0.0, 1.0) * (h - 2.0) - 1.0;
                cr.line_to(x, y);
            }
            cr.line_to(w, h);
            cr.close_path();
            let _ = cr.fill();

            cr.set_source_rgba(
                f64::from(color.red()),
                f64::from(color.green()),
                f64::from(color.blue()),
                f64::from(color.alpha()),
            );
            cr.set_line_width(1.25);
            for (idx, sample) in samples.iter().enumerate() {
                let x = if count > 1 {
                    step * f64::from(idx as u32)
                } else {
                    w / 2.0
                };
                let y = h - (f64::from(*sample) / 65_535.0).clamp(0.0, 1.0) * (h - 2.0) - 1.0;
                if idx == 0 {
                    cr.move_to(x, y);
                } else {
                    cr.line_to(x, y);
                }
            }
            let _ = cr.stroke();
        });

        let badge = gtk::Label::builder()
            .css_classes(["minga-structured-list-badge"])
            .build();

        let meta = gtk::Label::builder()
            .xalign(1.0)
            .css_classes(["minga-structured-list-meta"])
            .build();

        let progress_thumb = gtk::Box::builder()
            .valign(gtk::Align::Center)
            .halign(gtk::Align::Start)
            .css_classes(["minga-structured-list-progress-thumb"])
            .build();
        let progress_track = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .valign(gtk::Align::Center)
            .visible(false)
            .css_classes(["minga-structured-list-progress-track"])
            .build();
        progress_track.set_accessible_role(gtk::AccessibleRole::Presentation);
        progress_track.append(&progress_thumb);

        line.append(&lead);
        let detail = if is_extension_sidebar {
            let detail = gtk::Label::builder()
                .xalign(0.0)
                .wrap(true)
                .wrap_mode(pango::WrapMode::WordChar)
                .visible(false)
                .css_classes(["minga-structured-list-codebox"])
                .build();
            let metadata = gtk::Box::new(gtk::Orientation::Horizontal, spacing::SM as i32);
            badge.set_ellipsize(pango::EllipsizeMode::End);
            metadata.append(&subtitle);
            metadata.append(&spacer);
            metadata.append(&sparkline);
            metadata.append(&badge);
            metadata.append(&meta);
            let body = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(spacing::HAIRLINE as i32)
                .hexpand(true)
                .build();
            body.append(&title);
            body.append(&metadata);
            body.append(&detail);
            line.set_spacing(spacing::SM as i32);
            line.append(&body);
            outer.add_css_class("minga-structured-list-extension-row");
            Some(detail)
        } else {
            line.append(&title);
            line.append(&progress_track);
            line.append(&subtitle);
            line.append(&spacer);
            line.append(&sparkline);
            line.append(&badge);
            line.append(&meta);
            None
        };

        let chevron = gtk::Button::builder()
            .label("▾")
            .valign(gtk::Align::Center)
            .focus_on_click(false)
            .visible(false)
            .css_classes(["minga-structured-list-chevron"])
            .build();
        chevron.update_property(&[gtk::accessible::Property::Label("Toggle section")]);

        let button = gtk::Button::builder()
            .child(&line)
            .hexpand(true)
            .focus_on_click(false)
            .sensitive(false)
            .css_classes(["minga-structured-list-row"])
            .build();

        let visit_button = gtk::Button::builder()
            .label("↗")
            .valign(gtk::Align::Center)
            .focus_on_click(false)
            .visible(false)
            .tooltip_text("Open where this came from (Enter)")
            .css_classes(["minga-structured-list-visit"])
            .build();
        visit_button.update_property(&[gtk::accessible::Property::Label("Open location")]);

        let actions_box = if is_extension_sidebar {
            RowActions::Wrapped(
                gtk::FlowBox::builder()
                    .selection_mode(gtk::SelectionMode::None)
                    .focusable(false)
                    .column_spacing(spacing::SM)
                    .row_spacing(spacing::XS)
                    .visible(false)
                    .css_classes(["minga-structured-list-extension-actions"])
                    .build(),
            )
        } else {
            RowActions::Inline(
                gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(spacing::XS as i32)
                    .valign(gtk::Align::Center)
                    .visible(false)
                    .build(),
            )
        };

        let main_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .hexpand(true)
            .build();
        main_row.append(&chevron);
        main_row.append(&button);
        main_row.append(&visit_button);
        if !is_extension_sidebar {
            main_row.append(actions_box.widget());
        }

        let trace_label = gtk::Label::builder()
            .xalign(0.0)
            .wrap(true)
            .selectable(false)
            .css_classes(["minga-structured-list-trace-text"])
            .build();
        let trace_button = gtk::Button::builder()
            .child(&trace_label)
            .hexpand(true)
            .focus_on_click(false)
            .visible(false)
            .css_classes(["minga-structured-list-trace"])
            .build();
        trace_button.update_property(&[gtk::accessible::Property::Label("Stack trace")]);

        outer.append(&main_row);
        outer.append(&trace_button);
        if is_extension_sidebar {
            outer.append(actions_box.widget());
        }

        let bound: RefCell<Option<ListRow>> = RefCell::new(None);
        Self {
            outer,
            main_row,
            chevron,
            button,
            line,
            lead,
            state_mark: RefCell::new(None),
            title,
            subtitle,
            spacer,
            progress_track,
            sparkline,
            sparkline_data,
            badge,
            detail,
            meta,
            visit_button,
            actions_box,
            action_buttons: RefCell::new(Vec::new()),
            last_row_actions: RefCell::new(Vec::new()),
            trace_button,
            trace_label,
            bound,
        }
    }

    fn wire_actions(
        &self,
        actions: &Rc<Actions>,
        slot: Rc<RefCell<Option<ListRow>>>,
        view_state: Rc<Cell<RowViewState>>,
    ) {
        let s = Rc::clone(&slot);
        let a = Rc::clone(actions);
        let vs = Rc::clone(&view_state);
        connect_button(
            &self.button,
            move || s.borrow().as_ref().map(|entry| (entry.offer, entry.row.id)),
            move |offer, row_id| {
                let state = vs.get();
                let action_bytes = if state.is_output || state.is_install_output {
                    b"select".to_vec()
                } else {
                    b"visit".to_vec()
                };
                a.send_for_offer(offer, action_bytes, row_id);
            },
        );

        let s = Rc::clone(&slot);
        let a = Rc::clone(actions);
        connect_button(
            &self.chevron,
            move || s.borrow().as_ref().map(|entry| (entry.offer, entry.row.id)),
            move |offer, row_id| a.send_for_offer(offer, b"toggle".to_vec(), row_id),
        );

        let s = Rc::clone(&slot);
        let a = Rc::clone(actions);
        connect_button(
            &self.visit_button,
            move || s.borrow().as_ref().map(|entry| (entry.offer, entry.row.id)),
            move |offer, row_id| a.send_for_offer(offer, b"visit".to_vec(), row_id),
        );

        let s = Rc::clone(&slot);
        let a = Rc::clone(actions);
        connect_button(
            &self.trace_button,
            move || s.borrow().as_ref().map(|entry| (entry.offer, entry.row.id)),
            move |offer, row_id| a.send_for_offer(offer, b"select".to_vec(), row_id),
        );

        let secondary = gtk::GestureClick::new();
        secondary.set_button(gdk::BUTTON_SECONDARY);
        let s = Rc::clone(&slot);
        let a = Rc::clone(actions);
        secondary.connect_pressed(move |gesture, _, _, _| {
            let target = s
                .borrow()
                .as_ref()
                .filter(|entry| entry.row.flags & ROW_SECTION_HEADER == 0)
                .map(|entry| (entry.offer, entry.row.id));
            if let Some((offer, row_id)) = target {
                gesture.set_state(gtk::EventSequenceState::Claimed);
                a.send_for_offer(offer, b"act_menu".to_vec(), row_id);
            }
        });
        self.outer.add_controller(secondary);
    }

    fn bind(
        &self,
        entry: &ListRow,
        state: RowViewState,
        actions: &Rc<Actions>,
        slot: &Rc<RefCell<Option<ListRow>>>,
    ) {
        let row = &entry.row;
        *self.bound.borrow_mut() = Some(entry.clone());

        let raw_title = safe_text(&row.title);
        self.main_row
            .set_margin_start(i32::from(row.depth) * TREE_INDENT_PX);
        let is_expandable = row.flags & ROW_EXPANDABLE != 0;
        let is_expanded = row.flags & ROW_EXPANDED != 0;
        self.chevron.set_visible(is_expandable);
        if is_expandable {
            self.chevron.set_label(if is_expanded { "▾" } else { "▸" });
            self.chevron
                .update_state(&[gtk::accessible::State::Expanded(Some(is_expanded))]);
            let chevron_label = if is_expanded {
                if raw_title.is_empty() {
                    "Collapse".to_string()
                } else {
                    format!("Collapse {raw_title}")
                }
            } else if raw_title.is_empty() {
                "Expand".to_string()
            } else {
                format!("Expand {raw_title}")
            };
            self.chevron.set_tooltip_text(Some(&chevron_label));
            self.chevron
                .update_property(&[gtk::accessible::Property::Label(&chevron_label)]);
        }

        if state.is_install_output {
            let display = if raw_title.is_empty() {
                " "
            } else {
                raw_title.as_ref()
            };
            self.title.set_label(display);
            self.title.set_wrap(false);
            self.title.set_ellipsize(pango::EllipsizeMode::End);
            self.title.add_css_class("minga-structured-list-mono");
            self.title.set_hexpand(true);
            self.button.add_css_class("minga-structured-list-mono-row");
            self.spacer.set_visible(false);
        } else if state.is_output {
            self.title.set_label(raw_title.as_ref());
            self.title.set_wrap(true);
            self.title.set_ellipsize(pango::EllipsizeMode::None);
            self.title.remove_css_class("minga-structured-list-mono");
            self.title.set_hexpand(true);
            self.button
                .remove_css_class("minga-structured-list-mono-row");
            self.spacer.set_visible(false);
        } else {
            let ellipsize = if row.flags & ROW_TITLE_TRUNCATE_HEAD != 0 {
                pango::EllipsizeMode::Start
            } else {
                pango::EllipsizeMode::End
            };
            self.title.set_label(raw_title.as_ref());
            if state.is_extension_sidebar {
                self.title.set_wrap(true);
                self.title.set_wrap_mode(pango::WrapMode::WordChar);
                self.title.set_lines(2);
            } else {
                self.title.set_wrap(false);
                self.title.set_lines(-1);
            }
            self.title.set_ellipsize(ellipsize);
            self.title.remove_css_class("minga-structured-list-mono");
            self.title.set_hexpand(false);
            self.button
                .remove_css_class("minga-structured-list-mono-row");
            self.spacer.set_visible(true);
        }

        if row.samples.is_empty() {
            self.sparkline_data.borrow_mut().clear();
            self.sparkline.set_visible(false);
        } else {
            *self.sparkline_data.borrow_mut() = row.samples.iter().map(|s| s.value).collect();
            set_tone_class(&self.sparkline, row.tone);
            self.sparkline.set_visible(true);
            self.sparkline.queue_draw();
        }

        let keyed = state.is_grouped_list
            && (row.flags & ROW_ACTIONABLE != 0
                || row.actions.iter().any(|action| !action.key.is_empty()));
        toggle_class(&self.outer, "minga-structured-list-keyed", keyed);
        let actions_changed = *self.last_row_actions.borrow() != row.actions;
        if actions_changed {
            self.action_buttons.borrow_mut().clear();
            self.actions_box.clear();
            for control in &row.actions {
                if !is_row_control(control.kind, state.is_extension_sidebar) {
                    continue;
                }
                let btn_label = if control.label == b"info.circle" {
                    Cow::Borrowed("ⓘ")
                } else {
                    safe_text(&control.label)
                };
                let a11y = if control.accessibility_label.is_empty() {
                    btn_label.clone().into_owned()
                } else {
                    safe_text(&control.accessibility_label).into_owned()
                };
                let disabled = control.flags & CONTROL_DISABLED != 0;
                let btn = gtk::Button::builder()
                    .valign(gtk::Align::Center)
                    .focus_on_click(false)
                    .sensitive(state.allows_hits && !disabled)
                    .tooltip_text(&a11y)
                    .css_classes(["minga-structured-list-row-action"])
                    .build();
                if control.key.is_empty() {
                    btn.set_label(btn_label.as_ref());
                } else {
                    let inner = gtk::Box::new(gtk::Orientation::Horizontal, spacing::XS as i32);
                    let label = gtk::Label::builder().label(btn_label.as_ref()).build();
                    let key_lbl = gtk::Label::builder()
                        .label(safe_text(&control.key).as_ref())
                        .css_classes(["minga-structured-list-inline-key"])
                        .build();
                    key_lbl.set_accessible_role(gtk::AccessibleRole::Presentation);
                    inner.append(&key_lbl);
                    if keyed {
                        inner.append(&label);
                    } else {
                        inner.prepend(&label);
                    }
                    btn.set_child(Some(&inner));
                }
                if state.is_extension_sidebar {
                    btn.set_halign(gtk::Align::Start);
                    btn.add_css_class(tone_class(control.tone));
                }
                btn.update_property(&[gtk::accessible::Property::Label(&a11y)]);
                let s = Rc::clone(slot);
                let a = Rc::clone(actions);
                let action_id = control.action_id.clone();
                connect_button(
                    &btn,
                    move || s.borrow().as_ref().map(|entry| (entry.offer, entry.row.id)),
                    move |offer, row_id| a.send_for_offer(offer, action_id.clone(), row_id),
                );
                self.action_buttons
                    .borrow_mut()
                    .push((control.action_id.clone(), btn.clone()));
                self.actions_box.append(&btn);
            }
            *self.last_row_actions.borrow_mut() = row.actions.clone();
        } else {
            self.sync_row_action_sensitivity(row, state);
        }
        self.actions_box
            .widget()
            .set_visible(!row.actions.is_empty() && !state.is_output);

        toggle_class(
            &self.title,
            "minga-structured-list-accent",
            row.flags & ROW_TITLE_ACCENT != 0,
        );
        toggle_class(
            &self.outer,
            "minga-structured-list-section-header",
            row.flags & ROW_SECTION_HEADER != 0,
        );
        self.sync_extension_plain_classes(entry, state);

        if state.is_output {
            self.subtitle.set_visible(false);
            self.subtitle.set_label("");
            if row.subtitle.is_empty() {
                self.trace_button.set_visible(false);
                self.trace_label.set_label("");
            } else {
                let trace = safe_text(&row.subtitle);
                self.trace_label.set_label(trace.as_ref());
                self.trace_button
                    .update_property(&[gtk::accessible::Property::Description(trace.as_ref())]);
                self.trace_button.set_visible(true);
            }
        } else {
            self.trace_button.set_visible(false);
            self.trace_label.set_label("");
            if row.subtitle.is_empty() {
                self.subtitle.set_visible(false);
                self.subtitle.set_label("");
            } else {
                self.subtitle.set_label(safe_text(&row.subtitle).as_ref());
                self.subtitle.set_visible(true);
            }
        }

        let show_detail = self.detail.is_some() && row.flags & ROW_TINTED != 0;
        if let Some(detail) = &self.detail {
            detail.set_visible(show_detail && !row.badge.is_empty());
            if show_detail {
                detail.set_label(safe_text(&row.badge).as_ref());
            }
        }
        self.badge
            .set_visible(!show_detail && !row.badge.is_empty());
        if !show_detail {
            self.badge.set_label(safe_text(&row.badge).as_ref());
        }

        if row.meta.is_empty() {
            self.meta.set_visible(false);
            self.meta.set_label("");
        } else {
            self.meta.set_label(safe_text(&row.meta).as_ref());
            self.meta.set_visible(true);
        }

        self.visit_button
            .set_visible(state.is_output && (row.flags & ROW_ACTIONABLE != 0));

        set_tone_class(&self.outer, row.tone);
        set_tone_class(&self.button, row.tone);
        toggle_class(
            &self.outer,
            "minga-structured-list-tinted",
            row.flags & ROW_TINTED != 0,
        );
        toggle_class(
            &self.button,
            "minga-structured-list-tinted",
            row.flags & ROW_TINTED != 0,
        );
        toggle_class(
            &self.outer,
            "minga-structured-list-edge",
            row.flags & ROW_EDGE_MARK != 0,
        );
        toggle_class(
            &self.button,
            "minga-structured-list-edge",
            row.flags & ROW_EDGE_MARK != 0,
        );

        if state.is_grouped_list && !keyed {
            self.line.reorder_child_after(&self.meta, Some(&self.title));
            self.line
                .reorder_child_after(&self.progress_track, Some(&self.meta));
            self.line
                .reorder_child_after(&self.subtitle, Some(&self.progress_track));
            self.meta.set_xalign(0.0);
            set_tone_class(&self.meta, row.tone);
        } else if !state.is_extension_sidebar {
            self.line
                .reorder_child_after(&self.subtitle, Some(&self.title));
            self.line.reorder_child_after(&self.meta, Some(&self.badge));
            self.meta.set_xalign(1.0);
            clear_tone_classes(&self.meta);
        }
        toggle_class(
            &self.outer,
            "minga-structured-list-grouped",
            state.is_grouped_list,
        );
        self.progress_track.set_visible(
            state.is_grouped_list
                && !keyed
                && row.flags & ROW_SECTION_HEADER == 0
                && row.glyph == StructuredListGlyph::Working,
        );

        self.apply_dynamic_state(state);
    }

    fn sync_row_action_sensitivity(&self, row: &StructuredListRow, state: RowViewState) {
        let buttons = self.action_buttons.borrow();
        for ((_, button), control) in buttons.iter().zip(
            row.actions
                .iter()
                .filter(|c| is_row_control(c.kind, state.is_extension_sidebar)),
        ) {
            let disabled = control.flags & CONTROL_DISABLED != 0;
            button.set_sensitive(state.allows_hits && !disabled);
        }
    }

    fn unbind(&self) {
        *self.bound.borrow_mut() = None;
    }

    fn matching_focus_button(
        &self,
        surface: StructuredListSurface,
        focus: &DrawerFocus,
        expected_offer: u64,
        match_by_id: bool,
    ) -> Option<gtk::Button> {
        let bound = self.bound.borrow();
        let entry = bound
            .as_ref()
            .filter(|entry| entry.offer == expected_offer)?;
        let candidate = match focus {
            DrawerFocus::RowChevron(key) if key.matches(surface, &entry.row, match_by_id) => {
                Some(self.chevron.clone())
            }
            DrawerFocus::RowPrimary(key) if key.matches(surface, &entry.row, match_by_id) => {
                Some(self.button.clone())
            }
            DrawerFocus::RowAction(key, action_id)
                if key.matches(surface, &entry.row, match_by_id) =>
            {
                self.action_buttons
                    .borrow()
                    .iter()
                    .find(|(id, btn)| *id == *action_id && btn.is_sensitive())
                    .map(|(_, btn)| btn.clone())
            }
            _ => None,
        };
        candidate.filter(|btn| btn.is_visible() && btn.is_sensitive())
    }

    fn sync_extension_plain_classes(&self, entry: &ListRow, state: RowViewState) {
        let is_plain = is_plain_ext_row(state, entry.row.id, entry.row.flags);
        let top_hairline = is_plain
            && entry
                .prev_plain_candidate_id
                .is_some_and(|pid| state.selected_id != Some(pid) && state.current_id != Some(pid));
        toggle_class(
            &self.outer,
            "minga-structured-list-extension-plain",
            is_plain,
        );
        toggle_class(
            &self.outer,
            "minga-structured-list-top-hairline",
            top_hairline,
        );
    }

    fn apply_dynamic_state(&self, state: RowViewState) {
        let bound = self.bound.borrow();
        let Some(entry) = bound.as_ref() else {
            return;
        };
        let row = &entry.row;
        let failing = state.marked_id == Some(row.id);
        let selected = if failing && state.is_install_output {
            false
        } else {
            state.selected_id == Some(row.id)
        };
        let current = state.current_id == Some(row.id);

        toggle_class(&self.outer, "minga-structured-list-selected", selected);
        toggle_class(&self.button, "minga-structured-list-selected", selected);
        toggle_class(&self.outer, "minga-structured-list-failing", failing);
        toggle_class(&self.button, "minga-structured-list-failing", failing);
        toggle_class(&self.outer, "minga-structured-list-current", current);
        toggle_class(&self.button, "minga-structured-list-current", current);
        self.sync_extension_plain_classes(entry, state);
        let is_section = row.flags & ROW_SECTION_HEADER != 0;
        let interactive = state.allows_hits && !is_section;
        self.button.set_sensitive(interactive);
        self.chevron.set_sensitive(state.allows_hits);
        self.visit_button.set_sensitive(state.allows_hits);
        self.trace_button.set_sensitive(state.allows_hits);
        self.sync_row_action_sensitivity(row, state);
        if is_section {
            self.button
                .set_accessible_role(gtk::AccessibleRole::Heading);
        } else {
            self.button.set_accessible_role(gtk::AccessibleRole::Button);
        }
        self.button
            .update_state(&[gtk::accessible::State::Selected(Some(
                state.selected_id == Some(row.id),
            ))]);
        if row.flags & ROW_EXPANDABLE != 0 {
            self.button
                .update_state(&[gtk::accessible::State::Expanded(Some(
                    row.flags & ROW_EXPANDED != 0,
                ))]);
        }

        let a11y_label = row_accessible_label(row, current);
        self.button
            .update_property(&[gtk::accessible::Property::Label(&a11y_label)]);
        if failing {
            self.button
                .update_property(&[gtk::accessible::Property::Description("failing line")]);
        } else {
            self.button
                .reset_property(gtk::AccessibleProperty::Description);
        }

        self.apply_leading(
            row,
            state.show_current_arrow,
            current,
            state.is_grouped_list,
        );
    }

    // A virtual row can be rebound to another state. Reuse its mark across selection changes,
    // and remove a running orbit as soon as a different glyph takes the slot.
    fn show_state_mark(&self, state: Option<SpineState>) -> bool {
        let mut mark = self.state_mark.borrow_mut();
        if mark.as_ref().map(|(previous, _)| *previous) != state {
            if let Some((_, widget)) = mark.take() {
                self.line.remove(&widget);
            }
            if let Some(next) = state {
                let widget = build_state_mark(next, MARK_SIZE_PX);
                if self.detail.is_some() {
                    widget.set_valign(gtk::Align::Start);
                }
                self.line.prepend(&widget);
                self.lead.set_visible(false);
                *mark = Some((next, widget));
            }
        }
        state.is_some()
    }

    fn apply_leading(
        &self,
        row: &StructuredListRow,
        show_current_arrow: bool,
        current: bool,
        is_grouped_list: bool,
    ) {
        let mark = match row.glyph {
            _ if show_current_arrow => None,
            StructuredListGlyph::Waiting
                if self.detail.is_some() && row.tone == StructuredListTone::Warning =>
            {
                Some(SpineState::NeedsYou)
            }
            StructuredListGlyph::Working => Some(SpineState::Working),
            StructuredListGlyph::Failed => Some(SpineState::Failed),
            _ => None,
        };
        if self.show_state_mark(mark) {
            return;
        }
        clear_tone_classes(&self.lead);
        if show_current_arrow {
            self.lead.remove_css_class("minga-structured-list-icon");
            self.lead.add_css_class("minga-structured-list-arrow");
            self.lead.set_width_chars(2);
            self.lead.set_label(if current { "→" } else { "" });
            self.lead.set_visible(true);
        } else if let Some(glyph_text) =
            if is_grouped_list && row.glyph == StructuredListGlyph::Warning {
                Some("↑")
            } else {
                glyph_mark(row.glyph)
            }
        {
            self.lead.remove_css_class("minga-structured-list-arrow");
            self.lead.add_css_class("minga-structured-list-icon");
            self.lead.add_css_class(tone_class(row.tone));
            self.lead.set_width_chars(-1);
            self.lead.set_label(glyph_text);
            self.lead.set_visible(true);
        } else if !row.icon.is_empty() {
            self.lead.remove_css_class("minga-structured-list-arrow");
            self.lead.add_css_class("minga-structured-list-icon");
            self.lead.add_css_class(tone_class(row.tone));
            self.lead.set_width_chars(-1);
            self.lead.set_label(safe_text(&row.icon).as_ref());
            self.lead.set_visible(true);
        } else if current {
            self.lead.remove_css_class("minga-structured-list-arrow");
            self.lead.add_css_class("minga-structured-list-icon");
            self.lead
                .add_css_class(tone_class(StructuredListTone::Accent));
            self.lead.set_width_chars(-1);
            self.lead.set_label("●");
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

struct ControlPill {
    button: gtk::Button,
    content: gtk::Box,
    words: gtk::Label,
    full_label: String,
    compact_label: Option<String>,
}

struct HeaderFit {
    header: gtk::Box,
    gap: i32,
    pills: RefCell<Vec<ControlPill>>,
    full_width: Cell<i32>,
    width: Cell<i32>,
}

impl HeaderFit {
    fn fit(&self, width: i32) {
        self.width.set(width);
        let compact = width > 0 && width < self.full_width.get();
        self.header.remove_css_class("minga-structured-list-tight");
        self.header.set_spacing(self.gap);
        for pill in self.pills.borrow().iter() {
            if compact {
                if let Some(short) = &pill.compact_label {
                    pill.words.set_label(short);
                    pill.words.set_visible(true);
                } else {
                    pill.words.set_visible(false);
                }
            } else {
                pill.words.set_label(&pill.full_label);
                pill.words.set_visible(true);
            }
            pill.content.set_spacing(spacing::MD as i32);
        }
        let tight = compact && self.header.measure(gtk::Orientation::Horizontal, -1).1 > width;
        if tight {
            self.header.add_css_class("minga-structured-list-tight");
            self.header.set_spacing(spacing::XS as i32);
            for pill in self.pills.borrow().iter() {
                pill.content.set_spacing(spacing::XS as i32);
            }
        }
    }

    fn measure_full(&self) {
        self.header.remove_css_class("minga-structured-list-tight");
        self.header.set_spacing(self.gap);
        for pill in self.pills.borrow().iter() {
            pill.words.set_label(&pill.full_label);
            pill.words.set_visible(true);
            pill.content.set_spacing(spacing::MD as i32);
        }
        self.full_width
            .set(self.header.measure(gtk::Orientation::Horizontal, -1).1);
        self.fit(self.width.get());
    }
}

pub struct StructuredListDrawer {
    kind: SurfaceKind,
    surface: StructuredListSurface,
    frame: DrawerFrame,
    divider: gtk::Box,
    title: gtk::Label,
    subtitle: gtk::Label,
    status_mark: gtk::Label,
    status_label: gtk::Label,
    filters_box: gtk::Box,
    extension_tabs_scroller: Option<gtk::ScrolledWindow>,
    toolbar_box: gtk::Box,
    hints_box: gtk::Box,
    header_fit: Rc<HeaderFit>,
    query_wrap: gtk::Box,
    query_entry: gtk::Entry,
    query_active: Rc<Cell<bool>>,
    suppress_query: Rc<Cell<bool>>,
    pending_query: Rc<RefCell<Option<String>>>,
    last_sent_query_offer: Rc<Cell<u64>>,
    banner: ListBanner,
    scroller: gtk::ScrolledWindow,
    list_view: gtk::ListView,
    empty_scroller: gtk::ScrolledWindow,
    empty_box: gtk::Box,
    output_empty: gtk::Label,
    footer_row: gtk::Box,
    footer_caption: gtk::Label,
    footer_controls: gtk::Box,
    store: gio::ListStore,
    widgets: RowWidgetMap,
    realized: Rc<RefCell<HashMap<u64, usize>>>,
    view_state: Rc<Cell<RowViewState>>,
    actions: Rc<Actions>,
    current: Rc<RefCell<Option<Arc<StructuredListChrome>>>>,
    last_hints: RefCell<Option<(bool, u64, Vec<StructuredListHint>)>>,
    last_controls: RefCell<Option<(bool, u64, Vec<StructuredListControl>)>>,
    hint_buttons: RefCell<Vec<(Vec<u8>, gtk::Button)>>,
    control_buttons: RefCell<Vec<(Vec<u8>, gtk::Button)>>,
    pending_focus: PendingFocus,
    viewport: Option<Rc<Viewport>>,
    revealed: Cell<u64>,
    revealed_row_key: RefCell<Option<String>>,
}

impl StructuredListDrawer {
    pub fn new(kind: SurfaceKind, sink: IntentSink) -> Self {
        let surface = match kind {
            SurfaceKind::QuickfixDrawer => StructuredListSurface::Quickfix,
            SurfaceKind::OutputDrawer => StructuredListSurface::Output,
            SurfaceKind::InstallOutputDrawer => StructuredListSurface::InstallOutput,
            _ => StructuredListSurface::Diagnostics,
        };
        Self::new_for_surface(kind, surface, sink, false)
    }

    /// Builds a structured list view hosted inside the leading sidebar slot.
    pub fn new_sidebar(surface: StructuredListSurface, sink: IntentSink) -> Self {
        Self::new_for_surface(SurfaceKind::Sidebar, surface, sink, true)
    }

    fn new_for_surface(
        kind: SurfaceKind,
        surface: StructuredListSurface,
        sink: IntentSink,
        sidebar_mode: bool,
    ) -> Self {
        let list_label = match surface {
            StructuredListSurface::Quickfix => "Quickfix rows",
            StructuredListSurface::Output => "Output messages",
            StructuredListSurface::InstallOutput => "Install output lines",
            StructuredListSurface::Observatory => "BEAM Observatory processes",
            StructuredListSurface::ExtensionSidebar => "Extension sidebar rows",
            _ => "Diagnostics rows",
        };
        let actions = Rc::new(Actions {
            sink,
            surface,
            offer: Cell::new(0),
            allows_hits: Cell::new(false),
            resizable: Cell::new(false),
            on_before_follow_latest: RefCell::new(None),
        });

        let title = gtk::Label::builder()
            .accessible_role(gtk::AccessibleRole::Heading)
            .ellipsize(pango::EllipsizeMode::End)
            .xalign(0.0)
            .css_classes(["minga-structured-list-title"])
            .build();
        let subtitle = gtk::Label::builder()
            .visible(false)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-structured-list-subtitle"])
            .build();
        let status_mark = gtk::Label::builder()
            .visible(false)
            .css_classes(["minga-structured-list-status-mark"])
            .build();
        status_mark.set_accessible_role(gtk::AccessibleRole::Presentation);
        let status_label = gtk::Label::builder()
            .visible(false)
            .css_classes(["minga-structured-list-status-label"])
            .build();
        let is_extension_sidebar = surface == StructuredListSurface::ExtensionSidebar;
        let filters_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(if is_extension_sidebar {
                spacing::SM as i32
            } else {
                metrics::HEADER_GAP_PX as i32
            })
            .valign(gtk::Align::Center)
            .build();
        let extension_tabs_scroller = if is_extension_sidebar {
            Some(
                gtk::ScrolledWindow::builder()
                    .hscrollbar_policy(gtk::PolicyType::External)
                    .vscrollbar_policy(gtk::PolicyType::Never)
                    .propagate_natural_height(true)
                    .visible(false)
                    .css_classes(["minga-structured-list-extension-tabs"])
                    .child(&filters_box)
                    .build(),
            )
        } else {
            None
        };
        let toolbar_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(if is_extension_sidebar {
                spacing::HAIRLINE as i32
            } else {
                metrics::HEADER_GAP_PX as i32
            })
            .valign(gtk::Align::Center)
            .build();
        let hints_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::HEADER_GAP_PX as i32)
            .valign(gtk::Align::Center)
            .build();
        let spacer = gtk::Box::builder().hexpand(true).build();
        spacer.set_accessible_role(gtk::AccessibleRole::Presentation);
        let header_gap = if sidebar_mode {
            spacing::XS as i32
        } else {
            metrics::HEADER_GAP_PX as i32
        };
        let header = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(header_gap)
            .css_classes(["minga-structured-list-header"])
            .build();
        if is_extension_sidebar {
            let icon = gtk::Image::from_icon_name("folder-symbolic");
            icon.set_accessible_role(gtk::AccessibleRole::Presentation);
            icon.add_css_class("minga-structured-list-header-project");
            header.append(&icon);
        }
        header.append(&title);
        header.append(&subtitle);
        header.append(&status_mark);
        header.append(&status_label);
        if extension_tabs_scroller.is_none() {
            header.append(&filters_box);
        }
        header.append(&spacer);
        header.append(&toolbar_box);
        header.append(&hints_box);

        let store = gio::ListStore::new::<glib::BoxedAnyObject>();
        let selection = gtk::NoSelection::new(Some(store.clone()));
        let widgets: RowWidgetMap = Rc::new(RefCell::new(HashMap::new()));
        let realized: Rc<RefCell<HashMap<u64, usize>>> = Rc::new(RefCell::new(HashMap::new()));
        let realized_widgets = RealizedWidgets::default();
        let view_state = Rc::new(Cell::new(RowViewState::default()));
        let pending_focus: PendingFocus = Rc::new(RefCell::new(None));
        let frame_weak: Rc<RefCell<Option<glib::WeakRef<gtk::Widget>>>> =
            Rc::new(RefCell::new(None));

        let factory = gtk::SignalListItemFactory::new();

        let setup_widgets = Rc::clone(&widgets);
        let setup_actions = Rc::clone(&actions);
        let setup_state = Rc::clone(&view_state);
        factory.connect_setup(move |_, object| {
            let item = object
                .downcast_ref::<gtk::ListItem>()
                .expect("structured list item");
            item.set_selectable(false);
            item.set_activatable(false);
            item.set_focusable(false);
            let row_widgets = RowWidgets::new(is_extension_sidebar);
            let slot = Rc::new(RefCell::new(None));
            row_widgets.wire_actions(&setup_actions, Rc::clone(&slot), Rc::clone(&setup_state));
            item.set_child(Some(&row_widgets.outer));
            setup_widgets
                .borrow_mut()
                .insert(item.as_ptr() as usize, (row_widgets, slot));
        });

        let bind_widgets = Rc::clone(&widgets);
        let bind_realized = Rc::clone(&realized);
        let bind_realized_widgets = Rc::clone(&realized_widgets);
        let bind_state = Rc::clone(&view_state);
        let bind_actions = Rc::clone(&actions);
        let bind_pending_focus = Rc::clone(&pending_focus);
        let bind_frame_weak = Rc::clone(&frame_weak);
        factory.connect_bind(move |_, object| {
            let item = object
                .downcast_ref::<gtk::ListItem>()
                .expect("structured list item");
            let key = item.as_ptr() as usize;
            let Some(boxed) = list_row(item) else {
                return;
            };
            let entry = boxed.borrow::<ListRow>();
            let row_id = entry.row.id;
            let focus_match = if let Some((row_widgets, slot)) = bind_widgets.borrow().get(&key) {
                *slot.borrow_mut() = Some(entry.clone());
                row_widgets.bind(&entry, bind_state.get(), &bind_actions, slot);
                bind_realized.borrow_mut().insert(row_id, key);
                let widget: &gtk::Widget = row_widgets.outer.upcast_ref();
                bind_realized_widgets
                    .borrow_mut()
                    .insert(row_id, widget.downgrade());
                let pending = bind_pending_focus.borrow().clone();
                pending.and_then(|(expected_offer, match_by_id, target)| {
                    if entry.offer != expected_offer {
                        return None;
                    }
                    row_widgets
                        .matching_focus_button(
                            bind_actions.surface,
                            &target,
                            expected_offer,
                            match_by_id,
                        )
                        .map(|btn| (expected_offer, btn))
                })
            } else {
                None
            };
            if let Some((matched_offer, btn)) = focus_match
                && let Some(frame) = bind_frame_weak.borrow().as_ref().and_then(|w| w.upgrade())
            {
                if !can_grab_pending_focus(&frame) || (btn.is_mapped() && btn.grab_focus()) {
                    *bind_pending_focus.borrow_mut() = None;
                } else {
                    let map_handler: Rc<RefCell<Option<glib::SignalHandlerId>>> =
                        Rc::new(RefCell::new(None));
                    let map_frame_w = frame.downgrade();
                    let map_widgets = Rc::downgrade(&bind_widgets);
                    let map_pending = Rc::clone(&bind_pending_focus);
                    let map_handler_cb = Rc::clone(&map_handler);
                    let surface = bind_actions.surface;
                    let handler_id = btn.connect_map(move |mapped_btn| {
                        let id = map_handler_cb.borrow_mut().take();
                        if let Some(id) = id {
                            mapped_btn.disconnect(id);
                        }
                        let (Some(frame), Some(widgets_rc)) =
                            (map_frame_w.upgrade(), map_widgets.upgrade())
                        else {
                            return;
                        };
                        let _ = try_restore_pending_focus(
                            mapped_btn,
                            &frame,
                            &widgets_rc,
                            surface,
                            key,
                            matched_offer,
                            &map_pending,
                        );
                    });
                    *map_handler.borrow_mut() = Some(handler_id);

                    let idle_btn_weak = btn.downgrade();
                    let idle_frame_w = frame.downgrade();
                    let idle_widgets = Rc::downgrade(&bind_widgets);
                    let idle_pending = Rc::clone(&bind_pending_focus);
                    let idle_map_handler = Rc::clone(&map_handler);
                    glib::idle_add_local_once(move || {
                        let (Some(btn), Some(frame), Some(widgets_rc)) = (
                            idle_btn_weak.upgrade(),
                            idle_frame_w.upgrade(),
                            idle_widgets.upgrade(),
                        ) else {
                            return;
                        };
                        let finished = try_restore_pending_focus(
                            &btn,
                            &frame,
                            &widgets_rc,
                            surface,
                            key,
                            matched_offer,
                            &idle_pending,
                        );
                        if finished && let Some(id) = idle_map_handler.borrow_mut().take() {
                            btn.disconnect(id);
                        }
                    });
                }
            }
        });

        let unbind_widgets = Rc::clone(&widgets);
        let unbind_realized = Rc::clone(&realized);
        let unbind_realized_widgets = Rc::clone(&realized_widgets);
        factory.connect_unbind(move |_, object| {
            let item = object
                .downcast_ref::<gtk::ListItem>()
                .expect("structured list item");
            let key = item.as_ptr() as usize;
            let bound_id = unbind_widgets
                .borrow()
                .get(&key)
                .and_then(|(row_widgets, slot)| {
                    *slot.borrow_mut() = None;
                    let id = row_widgets
                        .bound
                        .borrow()
                        .as_ref()
                        .map(|entry| entry.row.id);
                    row_widgets.unbind();
                    id
                });
            if let Some(id) = bound_id {
                let mut map = unbind_realized.borrow_mut();
                if map.get(&id) == Some(&key) {
                    map.remove(&id);
                }
                let mut wmap = unbind_realized_widgets.borrow_mut();
                if wmap.get(&id).and_then(glib::WeakRef::upgrade) == item.child() {
                    wmap.remove(&id);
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
            .overlay_scrolling(false)
            .focusable(false)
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
            .focusable(false)
            .vexpand(true)
            .hexpand(true)
            .visible(false)
            .child(&empty_box)
            .build();

        let output_empty = gtk::Label::builder()
            .label("No matching messages")
            .wrap(true)
            .xalign(0.0)
            .yalign(0.0)
            .vexpand(true)
            .visible(false)
            .css_classes(["minga-structured-list-output-empty"])
            .build();

        let footer_caption = gtk::Label::builder()
            .xalign(0.0)
            .hexpand(true)
            .css_classes(["minga-structured-list-footer-caption"])
            .build();
        let footer_controls = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::HEADER_GAP_PX as i32)
            .valign(gtk::Align::Center)
            .build();
        let footer_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::HEADER_GAP_PX as i32)
            .visible(false)
            .css_classes(["minga-structured-list-footer"])
            .build();
        footer_row.append(&footer_caption);
        footer_row.append(&footer_controls);

        let suppress_query = Rc::new(Cell::new(false));
        let query_active = Rc::new(Cell::new(false));
        let pending_query: Rc<RefCell<Option<String>>> = Rc::new(RefCell::new(None));
        let last_sent_query_offer = Rc::new(Cell::new(0));
        let query_entry = gtk::Entry::builder()
            .hexpand(true)
            .placeholder_text("Filter...")
            .css_classes(["minga-structured-list-query-entry"])
            .build();
        {
            let actions_send = Rc::clone(&actions);
            let suppress = Rc::clone(&suppress_query);
            let pending = Rc::clone(&pending_query);
            let last_offer = Rc::clone(&last_sent_query_offer);
            query_entry.connect_changed(move |entry| {
                if suppress.get() {
                    return;
                }
                let text = entry.text().to_string();
                let offer = actions_send.offer.get();
                *pending.borrow_mut() = Some(text.clone());
                last_offer.set(offer);
                actions_send.send_payload_for_offer(
                    offer,
                    b"set_query".to_vec(),
                    0,
                    0,
                    text.into_bytes(),
                );
            });
        }
        {
            let actions_send = Rc::clone(&actions);
            let active = Rc::clone(&query_active);
            query_entry.connect_activate(move |_| {
                if active.replace(false) {
                    actions_send.send_for_offer(
                        actions_send.offer.get(),
                        b"finish_filter".to_vec(),
                        0,
                    );
                }
            });
        }
        {
            let actions_send = Rc::clone(&actions);
            let active = Rc::clone(&query_active);
            let focus_ctrl = gtk::EventControllerFocus::new();
            focus_ctrl.connect_leave(move |_| {
                if active.replace(false) {
                    actions_send.send_for_offer(
                        actions_send.offer.get(),
                        b"finish_filter".to_vec(),
                        0,
                    );
                }
            });
            query_entry.add_controller(focus_ctrl);
        }
        {
            let actions_send = Rc::clone(&actions);
            let key_ctrl = gtk::EventControllerKey::new();
            key_ctrl.set_propagation_phase(gtk::PropagationPhase::Capture);
            key_ctrl.connect_key_pressed(move |_, keyval, _, state| {
                let has_ctrl = state.contains(gdk::ModifierType::CONTROL_MASK);
                let has_other_mod =
                    state.intersects(gdk::ModifierType::ALT_MASK | gdk::ModifierType::SUPER_MASK);
                if has_other_mod {
                    return glib::Propagation::Proceed;
                }
                let action = if !has_ctrl && !state.contains(gdk::ModifierType::SHIFT_MASK) {
                    match keyval {
                        gdk::Key::Down => Some(b"select_next".as_slice()),
                        gdk::Key::Up => Some(b"select_prev".as_slice()),
                        _ => None,
                    }
                } else if has_ctrl {
                    match keyval {
                        gdk::Key::j | gdk::Key::J | gdk::Key::n | gdk::Key::N => {
                            Some(b"select_next".as_slice())
                        }
                        gdk::Key::k | gdk::Key::K | gdk::Key::p | gdk::Key::P => {
                            Some(b"select_prev".as_slice())
                        }
                        _ => None,
                    }
                } else {
                    None
                };
                if let Some(action_id) = action {
                    actions_send.send_for_offer(actions_send.offer.get(), action_id.to_vec(), 0);
                    glib::Propagation::Stop
                } else {
                    glib::Propagation::Proceed
                }
            });
            query_entry.add_controller(key_ctrl);
        }
        let query_clear = gtk::Button::builder()
            .label("×")
            .focus_on_click(false)
            .css_classes(["minga-structured-list-pill"])
            .build();
        {
            let actions_send = Rc::clone(&actions);
            let active = Rc::clone(&query_active);
            let entry = query_entry.clone();
            let suppress = Rc::clone(&suppress_query);
            let pending = Rc::clone(&pending_query);
            let last_offer = Rc::clone(&last_sent_query_offer);
            query_clear.connect_clicked(move |_| {
                active.set(false);
                *pending.borrow_mut() = None;
                last_offer.set(0);
                suppress.set(true);
                entry.set_text("");
                suppress.set(false);
                actions_send.send_for_offer(actions_send.offer.get(), b"clear_filter".to_vec(), 0);
            });
        }
        let query_wrap = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(spacing::XS as i32)
            .visible(false)
            .css_classes(["minga-structured-list-query"])
            .build();
        query_wrap.append(&query_entry);
        query_wrap.append(&query_clear);

        let banner = ListBanner::new(actions.sink.clone(), sidebar_mode);

        let column = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .build();
        column.append(&header);
        if let Some(tabs) = &extension_tabs_scroller {
            column.append(tabs);
        }
        column.append(&query_wrap);
        column.append(&banner.button);
        column.append(&scroller);
        column.append(&empty_scroller);
        column.append(&output_empty);
        column.append(&footer_row);

        let overlay = gtk::Overlay::new();
        overlay.set_child(Some(&column));
        let divider = gtk::Box::builder()
            .accessible_role(gtk::AccessibleRole::Separator)
            .height_request(metrics::DIVIDER_HIT_HEIGHT_PX as i32)
            .valign(gtk::Align::Start)
            .visible(false)
            .css_classes(["minga-structured-list-divider"])
            .build();
        divider.set_cursor_from_name(Some("ns-resize"));
        divider.set_tooltip_text(Some("Resize drawer · double-click to reset"));
        divider.update_property(&[
            gtk::accessible::Property::Label("Output drawer height"),
            gtk::accessible::Property::Description("Drag to resize or double-click to reset."),
            gtk::accessible::Property::Orientation(gtk::Orientation::Horizontal),
        ]);
        overlay.add_overlay(&divider);

        let frame = DrawerFrame::new(&overlay);
        frame.set_hexpand(true);
        frame.set_vexpand(sidebar_mode);
        frame.set_sidebar_mode(sidebar_mode);
        if sidebar_mode {
            frame.add_css_class("minga-structured-list-sidebar");
            if is_extension_sidebar {
                frame.add_css_class("minga-structured-list-extension-sidebar");
            }
        }
        frame.set_visible(false);
        frame::wire_resize(&frame, &divider, &actions);
        *frame_weak.borrow_mut() = Some(frame.upcast_ref::<gtk::Widget>().downgrade());
        let focus_ctrl = gtk::EventControllerFocus::new();
        if sidebar_mode {
            focus_ctrl.connect_contains_focus_notify(|controller| {
                if let Some(widget) = controller.widget() {
                    toggle_class(
                        &widget,
                        "minga-structured-list-native-focus",
                        controller.contains_focus(),
                    );
                }
            });
        }
        let leave_frame = frame.upcast_ref::<gtk::Widget>().downgrade();
        let leave_pending = Rc::clone(&pending_focus);
        focus_ctrl.connect_leave(move |_| {
            let Some(frame) = leave_frame.upgrade() else {
                return;
            };
            if !can_grab_pending_focus(&frame) {
                *leave_pending.borrow_mut() = None;
            }
        });
        frame.add_controller(focus_ctrl);

        let current = Rc::new(RefCell::new(None));
        let viewport = if surface == StructuredListSurface::Output {
            let vp = Viewport::new(
                &scroller,
                &list_view,
                Rc::clone(&realized_widgets),
                &actions,
                Rc::clone(&current),
            );
            let vp_cb = Rc::downgrade(&vp);
            *actions.on_before_follow_latest.borrow_mut() = Some(Box::new(move |offer| {
                if let Some(vp) = vp_cb.upgrade() {
                    vp.before_follow_latest(offer);
                }
            }));
            Some(vp)
        } else {
            None
        };

        let header_fit = Rc::new(HeaderFit {
            header,
            gap: header_gap,
            pills: RefCell::new(Vec::new()),
            full_width: Cell::new(0),
            width: Cell::new(0),
        });
        let fit_ref = Rc::downgrade(&header_fit);
        frame.set_on_width_change(move |width| {
            let fit_ref = fit_ref.clone();
            glib::idle_add_local_once(move || {
                if let Some(fit) = fit_ref.upgrade() {
                    fit.fit(width);
                }
            });
        });

        Self {
            kind,
            surface,
            frame,
            divider,
            title,
            subtitle,
            status_mark,
            status_label,
            filters_box,
            extension_tabs_scroller,
            toolbar_box,
            hints_box,
            header_fit,
            query_wrap,
            query_entry,
            query_active,
            suppress_query,
            pending_query,
            last_sent_query_offer,
            banner,
            scroller,
            list_view,
            empty_scroller,
            empty_box,
            output_empty,
            footer_row,
            footer_caption,
            footer_controls,
            store,
            widgets,
            realized,
            view_state,
            actions,
            current,
            last_hints: RefCell::new(None),
            last_controls: RefCell::new(None),
            hint_buttons: RefCell::new(Vec::new()),
            control_buttons: RefCell::new(Vec::new()),
            pending_focus,
            viewport,
            revealed: Cell::new(0),
            revealed_row_key: RefCell::new(None),
        }
    }

    /// Publish any preceding wheel hold before forwarding a key to the BEAM.
    pub fn before_key_input(&self) {
        if let Some(vp) = &self.viewport {
            vp.before_key_input();
        }
    }

    /// The height of the editor column, which the drawer takes its share of.
    pub fn set_available_height(&self, height: i32) {
        self.frame.set_available_height(height);
    }

    /// Presents an already-selected `StructuredListChrome` (used by sidebar hosts).
    pub fn present_chrome(&self, next: Option<&StructuredListChrome>) {
        self.present_drawer(next, false);
    }

    pub(super) fn present_extension(&self, list: &StructuredListChrome, model: Presented<'_>) {
        self.present_drawer(
            Some(list),
            conversation_banner(model)
                .is_some_and(|drawer| drawer.instance_id == list.drawer.instance_id),
        );
    }

    /// Returns true while a refreshed row is waiting for `ListView` bind to restore keyboard focus.
    pub fn has_pending_focus(&self) -> bool {
        self.pending_focus.borrow().is_some()
    }

    /// Returns true while this view's inline filter entry owns GTK keyboard focus.
    pub fn query_entry_focused(&self) -> bool {
        self.query_wrap.is_visible() && widget_has_focus(self.query_entry.upcast_ref())
    }

    /// Commits the current inline filter text and exits filter editing mode on the active offer.
    pub fn finish_filter(&self) {
        self.query_active.set(false);
        self.actions
            .send_for_offer(self.actions.offer.get(), b"finish_filter".to_vec(), 0);
    }

    /// Clears the inline filter text and exits filter editing mode on the active offer.
    pub fn clear_filter(&self) {
        self.query_active.set(false);
        *self.pending_query.borrow_mut() = None;
        self.last_sent_query_offer.set(0);
        self.suppress_query.set(true);
        self.query_entry.set_text("");
        self.suppress_query.set(false);
        self.actions
            .send_for_offer(self.actions.offer.get(), b"clear_filter".to_vec(), 0);
    }

    /// Cancels any deferred row focus restoration (for example when focus moves out of the sidebar).
    pub fn clear_pending_focus(&self) {
        *self.pending_focus.borrow_mut() = None;
    }

    /// Dispatches an actionable header hint matching a single-character shortcut key.
    pub fn dispatch_hint_key(&self, key_char: char) -> bool {
        let matched = {
            let current = self.current.borrow();
            let Some(chrome) = current.as_deref().filter(|c| c.visible()) else {
                return false;
            };
            if chrome.drawer.offer == 0 || !self.actions.allows_hits.get() {
                return false;
            }
            chrome.drawer.hints.iter().find_map(|hint| {
                if hint.action_id.is_empty() {
                    return None;
                }
                let key = std::str::from_utf8(&hint.key).ok()?;
                let mut chars = key.chars();
                let first = chars.next()?;
                if chars.next().is_some() || first != key_char {
                    return None;
                }
                Some((chrome.drawer.offer, hint.action_id.clone()))
            })
        };
        let Some((offer, action_id)) = matched else {
            return false;
        };
        self.actions.send_for_offer(offer, action_id, 0);
        true
    }

    /// Returns the underlying root widget.
    pub fn root_widget(&self) -> gtk::Widget {
        self.frame.clone().upcast()
    }

    fn capture_focus(&self) -> Option<DrawerFocus> {
        if !widget_has_focus(self.frame.upcast_ref()) {
            return None;
        }
        for (action_id, btn) in self.hint_buttons.borrow().iter() {
            if btn.has_focus() {
                return Some(DrawerFocus::Hint(action_id.clone()));
            }
        }
        for (action_id, btn) in self.control_buttons.borrow().iter() {
            if btn.has_focus() {
                return Some(DrawerFocus::Control(action_id.clone()));
            }
        }
        for (row_widgets, _slot) in self.widgets.borrow().values() {
            let row_key = row_widgets
                .bound
                .borrow()
                .as_ref()
                .map(|entry| RowFocusKey::from_row(self.surface, &entry.row));
            let Some(key) = row_key else { continue };
            if row_widgets.chevron.has_focus() {
                return Some(DrawerFocus::RowChevron(key));
            }
            if row_widgets.button.has_focus() {
                return Some(DrawerFocus::RowPrimary(key));
            }
            for (action_id, btn) in row_widgets.action_buttons.borrow().iter() {
                if btn.has_focus() {
                    return Some(DrawerFocus::RowAction(key, action_id.clone()));
                }
            }
        }
        None
    }

    fn find_realized_focus_button(
        &self,
        focus: &DrawerFocus,
        expected_offer: u64,
        match_by_id: bool,
    ) -> Option<gtk::Button> {
        for (row_widgets, _slot) in self.widgets.borrow().values() {
            if let Some(btn) =
                row_widgets.matching_focus_button(self.surface, focus, expected_offer, match_by_id)
            {
                return Some(btn);
            }
        }
        None
    }

    fn present_drawer(&self, next: Option<&StructuredListChrome>, banner_in_chat: bool) {
        let next = next.filter(|held| held.visible());
        self.banner.present(if banner_in_chat {
            None
        } else {
            next.map(|list| &list.drawer)
        });
        let Some(next) = next else {
            *self.current.borrow_mut() = None;
            *self.last_hints.borrow_mut() = None;
            *self.last_controls.borrow_mut() = None;
            *self.pending_focus.borrow_mut() = None;
            self.actions.offer.set(0);
            self.actions.allows_hits.set(false);
            self.actions.resizable.set(false);
            self.view_state.set(RowViewState::default());
            self.revealed.set(0);
            *self.revealed_row_key.borrow_mut() = None;
            if let Some(vp) = &self.viewport {
                vp.clear();
            }
            self.frame.set_preview(None);
            self.clear_empty();
            self.store.remove_all();
            self.clear_hints();
            self.clear_controls();
            self.subtitle.set_visible(false);
            self.subtitle.set_label("");
            self.query_wrap.set_visible(false);
            self.query_active.set(false);
            *self.pending_query.borrow_mut() = None;
            self.last_sent_query_offer.set(0);
            self.frame.set_can_target(false);
            self.frame.set_visible(false);
            return;
        };

        let drawer = &next.drawer;
        let prev_arc = self.current.borrow().clone();
        let (same_offer, same_rows, same_gen, same_cmd) = {
            let prev = prev_arc.as_deref();
            let same_offer = prev.is_some_and(|p| p.drawer.offer == drawer.offer);
            let same_rows = prev.is_some_and(|p| p.same_rows(next));
            let same_gen = prev.is_some_and(|p| p.same_row_generation(next));
            let same_cmd = prev.is_some_and(|p| p.drawer == *drawer && p.same_rows(next));
            (same_offer, same_rows, same_gen, same_cmd)
        };
        if same_cmd {
            return;
        }

        let prev_state = self.view_state.get();
        let next_state = RowViewState::from_drawer(drawer);
        let root_focus_is_none = self.frame.root().and_then(|r| r.focus()).is_none();
        let captured_focus = self.capture_focus();
        let prior_pending = if captured_focus.is_none() && root_focus_is_none {
            self.pending_focus
                .borrow()
                .as_ref()
                .map(|(_, _, focus)| focus.clone())
        } else {
            None
        };
        let saved_focus = captured_focus.or(prior_pending);
        *self.pending_focus.borrow_mut() = None;

        let match_by_id = same_offer;
        let allows_cross_offer_row =
            self.surface == StructuredListSurface::Observatory || same_offer;
        let has_rows =
            drawer.empty.title.is_empty() && !(next_state.is_output && next.rows.is_empty());
        let (pending_row_focus, pending_focus_index) =
            if has_rows && next_state.allows_hits && allows_cross_offer_row {
                saved_focus
                    .as_ref()
                    .and_then(|focus| {
                        match_row_focus_target(
                            self.surface,
                            next.rows.iter().map(Arc::as_ref),
                            focus,
                            match_by_id,
                        )
                        .map(|(matched, idx)| (Some(matched), Some(idx)))
                    })
                    .unwrap_or((None, None))
            } else {
                (None, None)
            };
        if let Some(focus) = pending_row_focus.as_ref() {
            *self.pending_focus.borrow_mut() = Some((drawer.offer, match_by_id, focus.clone()));
        }

        let resizable =
            drawer.flags & FLAG_RESIZABLE != 0 && (10..=60).contains(&drawer.height_percent);

        *self.current.borrow_mut() = Some(Arc::new(next.clone()));
        self.actions.offer.set(drawer.offer);
        self.actions.allows_hits.set(next_state.allows_hits);
        self.actions.resizable.set(resizable);
        self.view_state.set(next_state);
        if !same_offer {
            if self.surface != StructuredListSurface::Observatory {
                self.revealed.set(0);
            }
            self.frame.set_preview(None);
        }

        self.frame.set_resizable(resizable);
        self.divider.set_visible(resizable);
        if resizable {
            self.frame.set_height_percent(drawer.height_percent);
            self.divider
                .update_property(&[gtk::accessible::Property::ValueText(&format!(
                    "{} percent",
                    drawer.height_percent
                ))]);
        }

        self.present_header(drawer, next_state.allows_hits);
        self.present_query(drawer);
        self.present_footer(drawer, next_state.allows_hits);
        toggle_class(
            &self.frame,
            "minga-structured-list-focused",
            next_state.focused,
        );
        self.frame.set_can_target(next_state.allows_hits);

        if pending_row_focus.is_none()
            && matches!(
                saved_focus,
                Some(
                    DrawerFocus::RowChevron(_)
                        | DrawerFocus::RowPrimary(_)
                        | DrawerFocus::RowAction(_, _)
                )
            )
            && widget_has_focus(self.frame.upcast_ref())
            && let Some(root) = self.frame.root()
        {
            root.set_focus(None::<&gtk::Widget>);
        }

        if !drawer.empty.title.is_empty() {
            self.present_empty(drawer, next_state.allows_hits);
            self.scroller.set_visible(false);
            self.output_empty.set_visible(false);
            self.empty_scroller.set_visible(true);
            self.store.remove_all();
            self.revealed.set(0);
            *self.revealed_row_key.borrow_mut() = None;
        } else if next_state.is_output && next.rows.is_empty() {
            self.empty_scroller.set_visible(false);
            self.clear_empty();
            self.scroller.set_visible(false);
            self.output_empty.set_visible(true);
            self.store.remove_all();
            self.revealed.set(0);
            *self.revealed_row_key.borrow_mut() = None;
        } else {
            self.empty_scroller.set_visible(false);
            self.clear_empty();
            self.output_empty.set_visible(false);
            self.scroller.set_visible(true);

            self.sync_store(
                drawer.offer,
                prev_arc.as_deref(),
                next,
                same_offer,
                same_rows,
                same_gen,
            );
            if same_gen && same_offer {
                self.update_realized_rows(prev_state, next_state);
            }
            if let Some(vp) = &self.viewport {
                vp.present(next, prev_arc.as_deref());
            } else {
                self.reveal(drawer, next);
            }
        }

        self.frame.set_visible(true);

        if let Some(focus) = saved_focus {
            let header_btn = match &focus {
                DrawerFocus::Hint(action_id) => self
                    .hint_buttons
                    .borrow()
                    .iter()
                    .find(|(id, btn)| *id == *action_id && btn.is_sensitive())
                    .map(|(_, btn)| btn.clone()),
                DrawerFocus::Control(action_id) => self
                    .control_buttons
                    .borrow()
                    .iter()
                    .find(|(id, btn)| *id == *action_id && btn.is_sensitive())
                    .map(|(_, btn)| btn.clone()),
                DrawerFocus::RowChevron(_)
                | DrawerFocus::RowPrimary(_)
                | DrawerFocus::RowAction(_, _) => None,
            };
            if let Some(btn) = header_btn {
                *self.pending_focus.borrow_mut() = None;
                if can_grab_pending_focus(self.frame.upcast_ref()) {
                    let _ = btn.grab_focus();
                }
            } else if let Some(row_focus) = pending_row_focus.as_ref()
                && self.pending_focus.borrow().is_some()
            {
                if !can_grab_pending_focus(self.frame.upcast_ref()) {
                    *self.pending_focus.borrow_mut() = None;
                } else if let Some(btn) =
                    self.find_realized_focus_button(row_focus, drawer.offer, match_by_id)
                {
                    if btn.grab_focus() {
                        *self.pending_focus.borrow_mut() = None;
                    }
                } else if let Some(focus_index) = pending_focus_index
                    && focus_index < self.store.n_items() as usize
                {
                    self.list_view.scroll_to(
                        focus_index as u32,
                        gtk::ListScrollFlags::empty(),
                        None,
                    );
                } else {
                    *self.pending_focus.borrow_mut() = None;
                }
            } else if pending_row_focus.is_none()
                && self.pending_focus.borrow().is_none()
                && widget_has_focus(self.frame.upcast_ref())
                && let Some(root) = self.frame.root()
            {
                root.set_focus(None::<&gtk::Widget>);
            }
        }
    }

    fn sync_store(
        &self,
        offer: u64,
        prev: Option<&StructuredListChrome>,
        next: &StructuredListChrome,
        same_offer: bool,
        same_rows: bool,
        same_gen: bool,
    ) {
        if same_offer && same_rows && self.store.n_items() as usize == next.rows.len() {
            return;
        }
        if same_offer
            && same_gen
            && let Some(prev) = prev
        {
            let first_next = next.rows.front().map_or(u64::MAX, |r| r.id);
            let dropped = prev.rows.iter().take_while(|r| r.id < first_next).count() as u32;
            let last_kept = if prev.rows.len() > dropped as usize {
                prev.rows.back().map_or(0, |r| r.id)
            } else {
                0
            };
            let append_start = match next.rows.binary_search_by_key(&last_kept, |r| r.id) {
                Ok(i) => i + 1,
                Err(i) => i,
            };
            if dropped as usize <= self.store.n_items() as usize {
                if dropped > 0 {
                    self.store
                        .splice(0, dropped, &[] as &[glib::BoxedAnyObject]);
                }
                if append_start < next.rows.len() {
                    let mut prev_plain = append_start
                        .checked_sub(1)
                        .and_then(|idx| next.rows.get(idx))
                        .and_then(|r| plain_candidate_id(r));
                    let added: Vec<glib::BoxedAnyObject> = next
                        .rows
                        .iter()
                        .skip(append_start)
                        .map(|row| {
                            let item = glib::BoxedAnyObject::new(ListRow {
                                offer,
                                row: Arc::clone(row),
                                prev_plain_candidate_id: prev_plain,
                            });
                            prev_plain = plain_candidate_id(row);
                            item
                        })
                        .collect();
                    self.store.splice(self.store.n_items(), 0, &added);
                }
                return;
            }
        }
        let mut prev_plain = None;
        let items: Vec<glib::BoxedAnyObject> = next
            .rows
            .iter()
            .map(|row| {
                let item = glib::BoxedAnyObject::new(ListRow {
                    offer,
                    row: Arc::clone(row),
                    prev_plain_candidate_id: prev_plain,
                });
                prev_plain = plain_candidate_id(row);
                item
            })
            .collect();
        self.store.splice(0, self.store.n_items(), &items);
    }

    fn update_realized_rows(&self, prev: RowViewState, next: RowViewState) {
        let widgets = self.widgets.borrow();
        let realized = self.realized.borrow();
        if prev.show_current_arrow != next.show_current_arrow
            || prev.allows_hits != next.allows_hits
            || prev.focused != next.focused
            || (next.is_extension_sidebar
                && (prev.selected_id != next.selected_id || prev.current_id != next.current_id))
        {
            for key in realized.values() {
                if let Some((row_widgets, _)) = widgets.get(key) {
                    row_widgets.apply_dynamic_state(next);
                }
            }
            return;
        }

        let mut changed = [None; 6];
        let mut count = 0;
        for id in [
            prev.selected_id,
            next.selected_id,
            prev.current_id,
            next.current_id,
            prev.marked_id,
            next.marked_id,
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
                && let Some((row_widgets, _)) = widgets.get(key)
            {
                row_widgets.apply_dynamic_state(next);
            }
        }
    }

    fn present_header(&self, drawer: &GuiStructuredList, allows_hits: bool) {
        let title_text = safe_text(&drawer.title);
        self.title.set_label(title_text.as_ref());
        self.title.set_hexpand(false);
        let subtitle_text = safe_text(&drawer.subtitle);
        let is_install_log = self.surface == StructuredListSurface::InstallOutput
            && (drawer.flags & FLAG_CONTIGUOUS_IDS != 0);
        let region_label = if is_install_log {
            format!("{title_text} install output")
        } else if subtitle_text.is_empty() {
            title_text.into_owned()
        } else {
            format!("{title_text}, {subtitle_text}")
        };
        self.frame
            .update_property(&[gtk::accessible::Property::Label(&region_label)]);
        if subtitle_text.is_empty() {
            self.subtitle.set_visible(false);
            self.subtitle.set_label("");
        } else {
            let failed = state_mark_role_class(SpineState::Failed);
            toggle_class(
                &self.subtitle,
                &failed,
                drawer.status == StructuredListStatus::Error,
            );
            self.subtitle.set_label(subtitle_text.as_ref());
            self.subtitle.set_visible(true);
        }

        if drawer.status_label.is_empty() || !drawer.subtitle.is_empty() {
            self.status_mark.set_visible(false);
            self.status_label.set_visible(false);
        } else {
            let (shape, role) = status_mark(drawer.status);
            for class in self.status_mark.css_classes() {
                if class.starts_with("minga-role-") {
                    self.status_mark.remove_css_class(&class);
                }
            }
            self.status_mark.set_label(shape.token().glyph);
            self.status_mark.add_css_class(&state_mark_role_class(role));
            self.status_mark.set_visible(true);
            let failed = state_mark_role_class(SpineState::Failed);
            toggle_class(
                &self.status_label,
                &failed,
                drawer.status == StructuredListStatus::Error,
            );
            self.status_label
                .set_label(safe_text(&drawer.status_label).as_ref());
            self.status_label.set_visible(true);
        }

        let hints_unchanged =
            self.last_hints
                .borrow()
                .as_ref()
                .is_some_and(|(prev_hits, prev_offer, hints)| {
                    *prev_hits == allows_hits
                        && *prev_offer == drawer.offer
                        && *hints == drawer.hints
                });
        if !hints_unchanged {
            *self.last_hints.borrow_mut() = Some((allows_hits, drawer.offer, drawer.hints.clone()));
            self.clear_hints();
            for hint in &drawer.hints {
                let (widget, maybe_btn) = build_hint_widget(
                    hint,
                    &self.actions,
                    allows_hits,
                    drawer.offer,
                    self.surface == StructuredListSurface::InstallOutput,
                );
                if let Some(btn) = maybe_btn {
                    self.hint_buttons
                        .borrow_mut()
                        .push((hint.action_id.clone(), btn));
                }
                self.hints_box.append(&widget);
            }
        }

        let controls_unchanged = self.last_controls.borrow().as_ref().is_some_and(
            |(prev_hits, prev_offer, controls)| {
                *prev_hits == allows_hits
                    && *prev_offer == drawer.offer
                    && *controls == drawer.controls
            },
        );
        if !controls_unchanged {
            *self.last_controls.borrow_mut() =
                Some((allows_hits, drawer.offer, drawer.controls.clone()));
            self.clear_controls();
            let mut pills = Vec::new();
            let mut has_extension_filters = false;
            for control in &drawer.controls {
                match control.kind {
                    StructuredListControlKind::Filter if control.action_id == b"set_query" => {}
                    StructuredListControlKind::Filter => {
                        let pill =
                            build_control_pill(control, &self.actions, allows_hits, drawer.offer);
                        self.control_buttons
                            .borrow_mut()
                            .push((control.action_id.clone(), pill.button.clone()));
                        self.filters_box.append(&pill.button);
                        if self.extension_tabs_scroller.is_some() {
                            has_extension_filters = true;
                        } else {
                            pills.push(pill);
                        }
                    }
                    StructuredListControlKind::Toolbar => {
                        let pill =
                            build_control_pill(control, &self.actions, allows_hits, drawer.offer);
                        self.control_buttons
                            .borrow_mut()
                            .push((control.action_id.clone(), pill.button.clone()));
                        self.toolbar_box.append(&pill.button);
                        if !pill
                            .button
                            .has_css_class("minga-structured-list-header-icon")
                        {
                            pills.push(pill);
                        }
                    }
                    StructuredListControlKind::Footer => {
                        let btn = build_footer_control(
                            control,
                            &self.actions,
                            allows_hits,
                            drawer.offer,
                            &self.current,
                        );
                        self.control_buttons
                            .borrow_mut()
                            .push((control.action_id.clone(), btn.clone()));
                        self.footer_controls.append(&btn);
                    }
                    StructuredListControlKind::RowAction => {}
                }
            }
            if let Some(tabs) = &self.extension_tabs_scroller {
                tabs.set_visible(has_extension_filters);
            }
            *self.header_fit.pills.borrow_mut() = pills;
            self.header_fit.measure_full();
        }
    }

    fn present_query(&self, drawer: &GuiStructuredList) {
        let query_ctrl = drawer
            .controls
            .iter()
            .find(|c| c.kind == StructuredListControlKind::Filter && c.action_id == b"set_query");
        if let Some(qc) = query_ctrl {
            let active = qc.flags & CONTROL_ACTIVE != 0;
            let was_active = self.query_active.replace(active);
            toggle_class(
                &self.query_wrap,
                "minga-structured-list-query-focused",
                active && drawer.focused != 0,
            );
            let is_grouped = self.surface == StructuredListSurface::InstallOutput
                && (drawer.flags & FLAG_CONTIGUOUS_IDS == 0);
            let show = active || !qc.value.is_empty() || is_grouped;
            self.query_wrap.set_visible(show);
            if !was_active && active && drawer.focused != 0 {
                self.query_entry.grab_focus();
            }
            if !show {
                *self.pending_query.borrow_mut() = None;
                self.last_sent_query_offer.set(0);
            } else {
                let next_val = safe_text(&qc.value);
                let resend_draft = {
                    let mut pending = self.pending_query.borrow_mut();
                    if let Some(draft) = pending.as_deref() {
                        if draft == next_val.as_ref() {
                            *pending = None;
                            self.last_sent_query_offer.set(0);
                            None
                        } else if drawer.offer != 0
                            && drawer.offer != self.last_sent_query_offer.get()
                        {
                            self.last_sent_query_offer.set(drawer.offer);
                            Some(draft.to_string())
                        } else {
                            None
                        }
                    } else {
                        if self.query_entry.text().as_str() != next_val.as_ref() {
                            self.suppress_query.set(true);
                            self.query_entry.set_text(next_val.as_ref());
                            self.suppress_query.set(false);
                        }
                        None
                    }
                };
                if let Some(draft) = resend_draft {
                    self.actions.send_payload_for_offer(
                        drawer.offer,
                        b"set_query".to_vec(),
                        0,
                        0,
                        draft.into_bytes(),
                    );
                }
            }
        } else {
            self.query_wrap.set_visible(false);
            self.query_active.set(false);
            *self.pending_query.borrow_mut() = None;
            self.last_sent_query_offer.set(0);
        }
    }

    fn present_footer(&self, drawer: &GuiStructuredList, _allows_hits: bool) {
        let has_footer_controls = drawer
            .controls
            .iter()
            .any(|c| c.kind == StructuredListControlKind::Footer);
        let show = !drawer.footer_caption.is_empty() || has_footer_controls;
        self.footer_row.set_visible(show);
        if show {
            self.footer_caption
                .set_label(safe_text(&drawer.footer_caption).as_ref());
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
        if self.surface == StructuredListSurface::InstallOutput
            && drawer.flags & FLAG_CONTIGUOUS_IDS == 0
            && !drawer
                .controls
                .iter()
                .any(|control| control.kind == StructuredListControlKind::Filter)
        {
            wrapper.add_css_class("minga-structured-list-setup");
        }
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
            let actions_send = Rc::clone(&self.actions);
            let presented_offer = drawer.offer;
            connect_button(
                &button,
                move || (presented_offer != 0).then_some((presented_offer, 0)),
                move |offer, _| actions_send.send_for_offer(offer, action_id.clone(), 0),
            );
            wrapper.append(&button);
        }
        self.empty_box.append(&wrapper);
    }

    fn reveal(&self, drawer: &GuiStructuredList, list: &StructuredListChrome) {
        let follow = drawer.flags & FLAG_FOLLOW != 0;
        if follow && !list.rows.is_empty() {
            let last = (list.rows.len() - 1) as u32;
            let scroller = self.scroller.clone();
            let view = self.list_view.clone();
            glib::idle_add_local_once(move || {
                view.scroll_to(last, gtk::ListScrollFlags::empty(), None);
                let adj = scroller.vadjustment();
                adj.set_value((adj.upper() - adj.page_size()).max(adj.lower()));
            });
            return;
        }
        let target_id = drawer.selected_id;
        if target_id == 0 {
            return;
        }
        let Some(index) = list.row_index(target_id) else {
            return;
        };
        if self.surface == StructuredListSurface::Observatory {
            let key = row_stable_key(self.surface, &list.rows[index]);
            if self.revealed_row_key.borrow().as_deref() == Some(key.as_str()) {
                return;
            }
            *self.revealed_row_key.borrow_mut() = Some(key);
        } else if target_id == self.revealed.replace(target_id) {
            return;
        }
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
        self.hint_buttons.borrow_mut().clear();
        while let Some(child) = self.hints_box.first_child() {
            self.hints_box.remove(&child);
        }
    }

    fn clear_controls(&self) {
        self.control_buttons.borrow_mut().clear();
        while let Some(child) = self.filters_box.first_child() {
            self.filters_box.remove(&child);
        }
        if let Some(tabs) = &self.extension_tabs_scroller {
            tabs.set_visible(false);
        }
        while let Some(child) = self.toolbar_box.first_child() {
            self.toolbar_box.remove(&child);
        }
        while let Some(child) = self.footer_controls.first_child() {
            self.footer_controls.remove(&child);
        }
        self.header_fit.pills.borrow_mut().clear();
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
    if !row.samples.is_empty() {
        let peak = row.samples.iter().map(|s| s.value).max().unwrap_or(0);
        let pct = ((u32::from(peak) * 100) / 65_535).min(100);
        parts.push(Cow::Owned(format!("peak {pct}%")));
    }
    if row.depth > 0 {
        parts.push(Cow::Owned(format!("depth {}", row.depth)));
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
        StructuredListGlyph::Debug => Some("Debug"),
        StructuredListGlyph::Waiting => Some("Waiting"),
        StructuredListGlyph::Working => Some("Working"),
        StructuredListGlyph::Done => Some("Done"),
        StructuredListGlyph::Failed => Some("Failed"),
        StructuredListGlyph::Supervisor => Some("Supervisor"),
        StructuredListGlyph::Buffer => Some("Buffer"),
        StructuredListGlyph::AgentSession => Some("Agent"),
        StructuredListGlyph::Lsp => Some("LSP"),
        StructuredListGlyph::Service => Some("Service"),
        StructuredListGlyph::Worker => Some("Worker"),
        StructuredListGlyph::GitModified => Some("Modified"),
        StructuredListGlyph::GitAdded => Some("Added"),
        StructuredListGlyph::GitDeleted => Some("Deleted"),
        StructuredListGlyph::GitRenamed => Some("Renamed"),
        StructuredListGlyph::GitCopied => Some("Copied"),
        StructuredListGlyph::GitUntracked => Some("Untracked"),
        StructuredListGlyph::GitConflicted => Some("Conflicted"),
        StructuredListGlyph::None | StructuredListGlyph::CurrentArrow => None,
    }
}

fn status_mark(status: StructuredListStatus) -> (SpineState, SpineState) {
    match status {
        StructuredListStatus::Waiting => (SpineState::Waiting, SpineState::Waiting),
        StructuredListStatus::Working | StructuredListStatus::Loading => {
            (SpineState::Working, SpineState::Waiting)
        }
        StructuredListStatus::Error => (SpineState::Failed, SpineState::Failed),
        StructuredListStatus::Ready | StructuredListStatus::Empty => {
            (SpineState::Done, SpineState::Done)
        }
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
    presented_offer: u64,
    inline: bool,
) -> (gtk::Widget, Option<gtk::Button>) {
    let key_text = safe_text(&hint.key);
    let label_text = safe_text(&hint.label);
    let content = gtk::Box::new(gtk::Orientation::Horizontal, spacing::MD as i32);
    let label = gtk::Label::builder()
        .label(label_text.as_ref())
        .ellipsize(pango::EllipsizeMode::End)
        .build();
    let key = gtk::Label::builder()
        .label(key_text.as_ref())
        .css_classes(["minga-structured-list-key"])
        .build();
    key.set_accessible_role(gtk::AccessibleRole::Presentation);
    content.append(&key);
    if inline && hint.action_id.is_empty() {
        content.append(&label);
        content.add_css_class("minga-structured-list-inline-hint");
        return (content.upcast(), None);
    }
    content.prepend(&label);

    if hint.action_id.is_empty() {
        let pill = gtk::Box::builder()
            .valign(gtk::Align::Center)
            .css_classes(["minga-structured-list-pill"])
            .build();
        pill.append(&content);
        (pill.upcast(), None)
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
        let actions_send = Rc::clone(actions);
        connect_button(
            &button,
            move || (presented_offer != 0).then_some((presented_offer, 0)),
            move |offer, _| actions_send.send_for_offer(offer, action_id.clone(), 0),
        );
        let tracked = button.clone();
        (button.upcast(), Some(tracked))
    }
}

fn control_icon(action_id: &[u8]) -> Option<&'static str> {
    match action_id {
        b"open_levels" => Some("≡"),
        b"open_subsystems" => Some("▤"),
        b"open_query" | b"toggle_filter" => Some("⌕"),
        b"toggle_projects" => Some("⊞"),
        b"new_session" => Some("+"),
        b"reset_filters" => Some("↺"),
        b"follow_latest" => Some("↧"),
        b"close" => Some("×"),
        _ => None,
    }
}

fn build_control_pill(
    control: &StructuredListControl,
    actions: &Rc<Actions>,
    allows_hits: bool,
    presented_offer: u64,
) -> ControlPill {
    let key_text = safe_text(&control.key);
    let label_text = safe_text(&control.label);
    let value_text = safe_text(&control.value);
    let display = if !value_text.is_empty() {
        if control.action_id == b"open_query" {
            format!("“{value_text}”")
        } else if actions.surface == StructuredListSurface::ExtensionSidebar
            && !label_text.is_empty()
        {
            format!("{label_text} {value_text}")
        } else {
            value_text.into_owned()
        }
    } else {
        label_text.clone().into_owned()
    };

    let icon = control_icon(&control.action_id);
    let sidebar_icon = if actions.surface == StructuredListSurface::ExtensionSidebar
        && control.kind == StructuredListControlKind::Toolbar
    {
        match control.action_id.as_slice() {
            b"toggle_filter" => Some("system-search-symbolic"),
            b"toggle_projects" => Some("view-grid-symbolic"),
            b"new_session" => Some("list-add-symbolic"),
            b"close" => Some("window-close-symbolic"),
            _ => None,
        }
    } else {
        None
    };
    let content = gtk::Box::new(gtk::Orientation::Horizontal, spacing::MD as i32);
    if let Some(name) = sidebar_icon {
        let image = gtk::Image::from_icon_name(name);
        image.set_accessible_role(gtk::AccessibleRole::Presentation);
        content.append(&image);
    } else if let Some(icon_str) = icon {
        let icon_text =
            if control.action_id == b"follow_latest" && (control.flags & CONTROL_ACTIVE != 0) {
                "◇"
            } else {
                icon_str
            };
        let icon = gtk::Label::builder()
            .label(icon_text)
            .css_classes(["minga-structured-list-pill-icon"])
            .build();
        icon.set_accessible_role(gtk::AccessibleRole::Presentation);
        content.append(&icon);
    }
    let words = gtk::Label::builder()
        .label(&display)
        .ellipsize(pango::EllipsizeMode::End)
        .max_width_chars(22)
        .build();
    if sidebar_icon.is_none() {
        content.append(&words);
    }
    let sidebar_tab = actions.surface == StructuredListSurface::ExtensionSidebar
        && control.kind == StructuredListControlKind::Filter;
    if sidebar_icon.is_none() && !sidebar_tab && !key_text.is_empty() {
        let key = gtk::Label::builder()
            .label(key_text.as_ref())
            .css_classes(["minga-structured-list-key"])
            .build();
        key.set_accessible_role(gtk::AccessibleRole::Presentation);
        content.append(&key);
    }

    let a11y = if control.accessibility_label.is_empty() {
        label_text.into_owned()
    } else {
        safe_text(&control.accessibility_label).into_owned()
    };
    let disabled = control.flags & CONTROL_DISABLED != 0;
    let button = gtk::Button::builder()
        .child(&content)
        .valign(gtk::Align::Center)
        .focus_on_click(false)
        .sensitive(allows_hits && !disabled)
        .tooltip_text(if key_text.is_empty() {
            a11y.clone()
        } else {
            format!("{a11y} ({key_text})")
        })
        .css_classes(["minga-structured-list-pill"])
        .build();
    if sidebar_icon.is_some() {
        button.add_css_class("minga-structured-list-header-icon");
    }
    if control.flags & CONTROL_ACTIVE != 0 {
        button.add_css_class("minga-structured-list-pill-active");
    }
    button.update_property(&[gtk::accessible::Property::Label(&a11y)]);
    if !key_text.is_empty() {
        button.update_property(&[gtk::accessible::Property::KeyShortcuts(key_text.as_ref())]);
    }

    let action_id = control.action_id.clone();
    let actions_send = Rc::clone(actions);
    connect_button(
        &button,
        move || (presented_offer != 0).then_some((presented_offer, 0)),
        move |offer, _| actions_send.send_for_offer(offer, action_id.clone(), 0),
    );
    let compact_label = if icon.is_some() || !key_text.is_empty() {
        None
    } else {
        Some(short_compact_label(&display))
    };
    ControlPill {
        button,
        content,
        words,
        full_label: display,
        compact_label,
    }
}

fn short_compact_label(display: &str) -> String {
    match display.split_once(" (") {
        Some((prefix, _)) if !prefix.is_empty() => prefix.to_owned(),
        _ => display.to_owned(),
    }
}

fn build_footer_control(
    control: &StructuredListControl,
    actions: &Rc<Actions>,
    allows_hits: bool,
    presented_offer: u64,
    current: &Rc<RefCell<Option<Arc<StructuredListChrome>>>>,
) -> gtk::Button {
    let key_text = safe_text(&control.key);
    let label_text = safe_text(&control.label);
    let is_split_menu = control.action_id == b"open_split_menu";
    let content = gtk::Box::new(gtk::Orientation::Horizontal, spacing::MD as i32);
    let label = gtk::Label::builder().label(label_text.as_ref()).build();
    content.append(&label);
    if !key_text.is_empty() {
        let key = gtk::Label::builder()
            .label(key_text.as_ref())
            .css_classes(["minga-structured-list-key"])
            .build();
        key.set_accessible_role(gtk::AccessibleRole::Presentation);
        content.append(&key);
    }

    let a11y = if control.accessibility_label.is_empty() {
        label_text.into_owned()
    } else {
        safe_text(&control.accessibility_label).into_owned()
    };
    let disabled = control.flags & CONTROL_DISABLED != 0;
    let css_classes: &[&str] = if is_split_menu {
        &[
            "minga-structured-list-footer-pill",
            "minga-structured-list-footer-action",
        ]
    } else {
        &["minga-structured-list-footer-pill"]
    };
    let button = gtk::Button::builder()
        .child(&content)
        .valign(gtk::Align::Center)
        .focus_on_click(false)
        .sensitive(allows_hits && !disabled)
        .tooltip_text(if key_text.is_empty() {
            a11y.clone()
        } else {
            format!("{a11y} ({key_text})")
        })
        .css_classes(css_classes)
        .build();
    button.update_property(&[gtk::accessible::Property::Label(&a11y)]);
    if !key_text.is_empty() {
        button.update_property(&[gtk::accessible::Property::KeyShortcuts(key_text.as_ref())]);
    }
    let action_id = control.action_id.clone();
    let actions_send = Rc::clone(actions);
    let current_selected = Rc::clone(current);
    connect_button(
        &button,
        move || {
            let row_id = if is_split_menu {
                current_selected
                    .borrow()
                    .as_ref()
                    .map_or(0, |c| c.drawer.selected_id)
            } else {
                0
            };
            (presented_offer != 0).then_some((presented_offer, row_id))
        },
        move |offer, row_id| actions_send.send_for_offer(offer, action_id.clone(), row_id),
    );
    button
}

fn glyph_mark(glyph: StructuredListGlyph) -> Option<&'static str> {
    match glyph {
        StructuredListGlyph::Error => Some("×"),
        StructuredListGlyph::Warning => Some("!"),
        StructuredListGlyph::Info => Some("i"),
        StructuredListGlyph::Hint => Some("○"),
        StructuredListGlyph::Debug => Some("d"),
        StructuredListGlyph::Waiting => Some("○"),
        StructuredListGlyph::Working | StructuredListGlyph::Failed => None,
        StructuredListGlyph::Done => Some("●"),
        StructuredListGlyph::Supervisor => Some("⊞"),
        StructuredListGlyph::Buffer => Some("▤"),
        StructuredListGlyph::AgentSession => Some("✦"),
        StructuredListGlyph::Lsp => Some("λ"),
        StructuredListGlyph::Service => Some("⚙"),
        StructuredListGlyph::Worker => Some("◇"),
        StructuredListGlyph::GitModified => Some("M"),
        StructuredListGlyph::GitAdded => Some("A"),
        StructuredListGlyph::GitDeleted => Some("D"),
        StructuredListGlyph::GitRenamed => Some("R"),
        StructuredListGlyph::GitCopied => Some("C"),
        StructuredListGlyph::GitUntracked => Some("?"),
        StructuredListGlyph::GitConflicted => Some("!"),
        StructuredListGlyph::None | StructuredListGlyph::CurrentArrow => None,
    }
}

fn tone_class(tone: StructuredListTone) -> &'static str {
    match tone {
        StructuredListTone::Error => "minga-structured-list-tone-error",
        StructuredListTone::Warning => "minga-structured-list-tone-warning",
        StructuredListTone::Accent => "minga-structured-list-tone-accent",
        StructuredListTone::Success => "minga-structured-list-tone-success",
        StructuredListTone::Info => "minga-structured-list-tone-info",
        StructuredListTone::None | StructuredListTone::Hint | StructuredListTone::Muted => {
            "minga-structured-list-tone-muted"
        }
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
        self.frame.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        self.present_drawer(model.chrome.structured_list(self.surface), false);
    }
}

/// Routes key presses when a bottom `StructuredListDrawer` filter entry has GTK focus.
pub fn route_query_entry_key_press(
    drawers: &[Rc<StructuredListDrawer>],
    restore_editor_focus: impl FnOnce(),
    keyval: gdk::Key,
    state: gdk::ModifierType,
) -> Option<glib::Propagation> {
    let drawer = drawers.iter().find(|d| d.query_entry_focused())?;
    let has_non_shift_mod = state.intersects(
        gdk::ModifierType::CONTROL_MASK
            | gdk::ModifierType::ALT_MASK
            | gdk::ModifierType::SUPER_MASK,
    );
    if has_non_shift_mod {
        return Some(glib::Propagation::Proceed);
    }
    if keyval == gdk::Key::Escape && !state.contains(gdk::ModifierType::SHIFT_MASK) {
        drawer.clear_filter();
        drawer.clear_pending_focus();
        restore_editor_focus();
        return Some(glib::Propagation::Stop);
    }
    if matches!(keyval, gdk::Key::Return | gdk::Key::KP_Enter)
        && !state.contains(gdk::ModifierType::SHIFT_MASK)
    {
        drawer.finish_filter();
        drawer.clear_pending_focus();
        restore_editor_focus();
        return Some(glib::Propagation::Stop);
    }
    Some(glib::Propagation::Proceed)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extension_row_toolbar_controls_are_available_to_row_focus() {
        let row = StructuredListRow {
            id: 2,
            actions: vec![StructuredListControl {
                kind: StructuredListControlKind::Toolbar,
                action_id: b"inspect".to_vec(),
                ..StructuredListControl::default()
            }],
            ..StructuredListRow::default()
        };
        let focus = DrawerFocus::RowAction(
            RowFocusKey::from_row(StructuredListSurface::ExtensionSidebar, &row),
            b"inspect".to_vec(),
        );

        assert!(row_has_enabled_focus_target(
            StructuredListSurface::ExtensionSidebar,
            &row,
            &focus,
        ));
        assert!(!row_has_enabled_focus_target(
            StructuredListSurface::Diagnostics,
            &row,
            &focus,
        ));
    }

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

    #[test]
    fn same_offer_focus_matches_by_row_id_even_when_labels_collide() {
        let first = StructuredListRow {
            id: 1,
            flags: ROW_ACTIONABLE | ROW_EXPANDABLE,
            title: b"Duplicate".to_vec(),
            subtitle: b"shared".to_vec(),
            actions: vec![StructuredListControl {
                kind: StructuredListControlKind::RowAction,
                action_id: b"open".to_vec(),
                ..StructuredListControl::default()
            }],
            ..StructuredListRow::default()
        };
        let second = StructuredListRow {
            id: 2,
            ..first.clone()
        };
        let rows = [first, second];
        for focus in [
            DrawerFocus::RowPrimary(RowFocusKey::from_row(
                StructuredListSurface::ExtensionSidebar,
                &rows[1],
            )),
            DrawerFocus::RowChevron(RowFocusKey::from_row(
                StructuredListSurface::ExtensionSidebar,
                &rows[1],
            )),
            DrawerFocus::RowAction(
                RowFocusKey::from_row(StructuredListSurface::ExtensionSidebar, &rows[1]),
                b"open".to_vec(),
            ),
        ] {
            let matched = match_row_focus_target(
                StructuredListSurface::ExtensionSidebar,
                rows.iter(),
                &focus,
                true,
            );
            assert_eq!(matched, Some((focus, 1)));
        }
    }

    #[test]
    fn cross_offer_observatory_focus_uses_stable_key_and_refreshes_row_id() {
        let old_row = StructuredListRow {
            id: 10,
            title: b"Worker".to_vec(),
            subtitle: b"<0.42.0>".to_vec(),
            ..StructuredListRow::default()
        };
        let refreshed_rows = [
            StructuredListRow {
                id: 99,
                title: b"Other".to_vec(),
                subtitle: b"<0.1.0>".to_vec(),
                ..StructuredListRow::default()
            },
            StructuredListRow {
                id: 77,
                title: b"Worker".to_vec(),
                subtitle: b"<0.42.0>".to_vec(),
                ..StructuredListRow::default()
            },
        ];
        let focus = DrawerFocus::RowPrimary(RowFocusKey::from_row(
            StructuredListSurface::Observatory,
            &old_row,
        ));
        let matched = match_row_focus_target(
            StructuredListSurface::Observatory,
            refreshed_rows.iter(),
            &focus,
            false,
        );
        assert_eq!(
            matched,
            Some((
                DrawerFocus::RowPrimary(RowFocusKey {
                    id: 77,
                    stable: "<0.42.0>".to_string(),
                }),
                1
            ))
        );

        let ambiguous = [
            StructuredListRow {
                id: 77,
                subtitle: b"<0.42.0>".to_vec(),
                ..StructuredListRow::default()
            },
            StructuredListRow {
                id: 78,
                subtitle: b"<0.42.0>".to_vec(),
                ..StructuredListRow::default()
            },
        ];
        assert_eq!(
            match_row_focus_target(
                StructuredListSurface::Observatory,
                ambiguous.iter(),
                &focus,
                false,
            ),
            None
        );
    }
}
