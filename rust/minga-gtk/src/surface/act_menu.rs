//! The shared action menu overlay (`gui_act_menu`, 0xB1; `macos/Sources/Views/Overlays/ActMenuOverlay.swift`; `ActMenu_DirectionA.dc.html`; `Mouse_ActMenu.dc.html`).
//!
//! Draws a window-level floating panel anchored to a grid cell, the active caret, or centered in the window, clamped `8 px` inside the window bounds. The surface holds no selection or filter state of its own: clicks, key presses, and composed filter text send the `act_menu_action` or `key_press` intents the macOS app sends, and the selection and filtered rows follow the BEAM. Appearance and dismissal are immediate with no transition animation, matching `ActMenuOverlay.swift:17-49` and `ContentView.swift:704-720`, including under Reduce Motion (`gtk-enable-animations = false`).

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::rc::Rc;

use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk::{gdk, glib, pango};
use gtk4 as gtk;
use minga_wire::generated::messages::{ActMenuRow, GuiActMenu};
use minga_wire::outbound::{ActMenuAction, GuiAction};

use super::{IntentSink, Presented, Surface, SurfaceKind};
use crate::editor::columns::checked_text;
use crate::shell::keys::{self, KeyRoute};
use crate::style::metrics;

/// How `gui_act_menu` positions the panel (`docs/GUI_PROTOCOL.md`, 0xB1; `ActMenuOverlay.swift:51-65`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Anchor {
    /// `0xFFFF, 0xFFFF`: centered in the window.
    Centered,
    /// `0xFFFE, 0xFFFE`: anchored to the last presented caret rect.
    Caret,
    /// `(row, column)`: anchored to a 0-based grid cell in the editor pane.
    Grid { row: u16, column: u16 },
}

impl Anchor {
    /// Decodes the wire `(anchor_row, anchor_column)` pair.
    pub fn from_wire(row: u16, column: u16) -> Anchor {
        match (row, column) {
            (0xFFFF, 0xFFFF) => Anchor::Centered,
            (0xFFFE, 0xFFFE) => Anchor::Caret,
            (row, column) => Anchor::Grid { row, column },
        }
    }
}

/// Geometry supplied by the shell so `ActMenu` can resolve grid and caret anchors into its own coordinate space.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct AnchorContext {
    /// Origin of the editor pane in `ActMenu`'s coordinate space, when known.
    pub editor_origin: Option<(f64, f64)>,
    /// Width of one editor cell in pixels.
    pub cell_w: f64,
    /// Height of one editor row in pixels.
    pub pitch: f64,
    /// Last presented caret rectangle `(x, y, width, height)` in `ActMenu`'s coordinate space.
    pub caret_rect: Option<(f64, f64, f64, f64)>,
}

/// Resolved pixel rectangle of the panel inside the window overlay.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PlacementRect {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

/// Converts `anchor` and `ctx` into a target rectangle `(x, y, width, height)` in overlay coordinates, or `None` when centered (`ActMenuOverlay.swift:51-65`).
pub fn resolve_anchor_rect(anchor: Anchor, ctx: &AnchorContext) -> Option<(f64, f64, f64, f64)> {
    match anchor {
        Anchor::Centered => None,
        Anchor::Caret => ctx.caret_rect,
        Anchor::Grid { row, column } => {
            if ctx.cell_w <= 0.0 || ctx.pitch <= 0.0 {
                return None;
            }
            let (ox, oy) = ctx.editor_origin.unwrap_or((0.0, 0.0));
            Some((
                ox + f64::from(column) * ctx.cell_w,
                oy + f64::from(row) * ctx.pitch,
                ctx.cell_w,
                ctx.pitch,
            ))
        }
    }
}

/// Places the panel anchored below `anchor` (or above when below would overflow) and clamps inside `bounds_width` x `bounds_height` with `WINDOW_INSET_PX` margin (`ActMenuOverlay.swift:21, 33, 78-94`).
pub fn place_panel(
    bounds_width: i32,
    bounds_height: i32,
    ideal_height: i32,
    anchor: Option<(f64, f64, f64, f64)>,
) -> PlacementRect {
    let inset = metrics::act_menu::WINDOW_INSET_PX as i32;
    let gap = metrics::act_menu::ANCHOR_GAP_PX as i32;
    let min_width = metrics::act_menu::MIN_WIDTH_PX as i32;
    let max_width = metrics::act_menu::MAX_WIDTH_PX as i32;

    let avail_w = (bounds_width - 2 * inset).max(0);
    let width = avail_w.clamp(min_width.min(avail_w), max_width);
    let max_height = (bounds_height - 2 * inset).max(0);
    let height = ideal_height.clamp(0, max_height);

    let x = match anchor {
        Some((ax, _, _, _)) => ax.round() as i32,
        None => (bounds_width - width) / 2,
    };
    let y = match anchor {
        Some((_, ay, _, ah)) => {
            let top = ay.round() as i32;
            let bottom = (ay + ah).round() as i32;
            if bottom + gap + height <= bounds_height - inset {
                bottom + gap
            } else {
                top - gap - height
            }
        }
        None => (bounds_height - height) / 2,
    };

    let max_x = (bounds_width - width - inset).max(inset);
    let max_y = (bounds_height - height - inset).max(inset);
    PlacementRect {
        x: x.clamp(inset, max_x),
        y: y.clamp(inset, max_y),
        width,
        height,
    }
}

/// Maximum full-title height allowed when `bound_keys` is set (`ActMenuOverlay.swift:35`).
pub fn max_label_height(bounds_height: i32) -> i32 {
    (bounds_height - 2 * (metrics::spacing::MD as i32 + metrics::spacing::LG as i32)).max(0)
}

/// CSS role class for the menu's role byte (`ActMenuOverlay.swift:127-133`).
pub fn role_class(role: u8) -> &'static str {
    match role {
        1 => "minga-act-role-minga",
        2 => "minga-act-role-failure",
        _ => "minga-act-role-neutral",
    }
}

/// Whether an action row can be activated (`id == 0` is dismiss and `u16::MAX` is filter).
pub fn row_enabled(offer_id: u64, row_id: u16) -> bool {
    offer_id != 0 && row_id != 0 && row_id != u16::MAX
}

/// Formats the accessible description of one action row (`ActMenuOverlay.swift:353, 372-373`).
pub fn row_accessible_description(row: &ActMenuRow) -> String {
    let key = checked_text(&row.key);
    let hint = checked_text(&row.hint);
    let detail = checked_text(&row.detail);
    let mut parts = Vec::new();
    if !key.is_empty() {
        parts.push(key.into_owned());
    }
    if !hint.is_empty() {
        parts.push(hint.into_owned());
    }
    if !detail.is_empty() {
        parts.push(detail.into_owned());
    }
    parts.join(", ")
}

type AnchorProvider = Rc<dyn Fn() -> AnchorContext>;
type AllocCallback = Rc<dyn Fn(i32, i32)>;

mod host_imp {
    use super::*;

    #[derive(Default)]
    pub struct ActMenuHost {
        pub(super) scrim: RefCell<Option<gtk::Widget>>,
        pub(super) panel: RefCell<Option<gtk::Widget>>,
        pub(super) anchor: Cell<Option<(f64, f64, f64, f64)>>,
        pub(super) last_size: Cell<(i32, i32)>,
        pub(super) on_alloc: RefCell<Option<AllocCallback>>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for ActMenuHost {
        const NAME: &'static str = "MingaActMenuHost";
        type Type = super::ActMenuHost;
        type ParentType = gtk::Widget;

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-act-host");
        }
    }

    impl ObjectImpl for ActMenuHost {
        fn dispose(&self) {
            while let Some(child) = self.obj().first_child() {
                child.unparent();
            }
        }
    }

    impl WidgetImpl for ActMenuHost {
        fn request_mode(&self) -> gtk::SizeRequestMode {
            gtk::SizeRequestMode::ConstantSize
        }

        fn measure(&self, _orientation: gtk::Orientation, _for_size: i32) -> (i32, i32, i32, i32) {
            (0, 0, -1, -1)
        }

        fn size_allocate(&self, width: i32, height: i32, _baseline: i32) {
            if let Some(scrim) = self.scrim.borrow().as_ref()
                && scrim.should_layout()
            {
                scrim.size_allocate(&gtk::Allocation::new(0, 0, width, height), -1);
            }
            if let Some(panel) = self.panel.borrow().as_ref()
                && panel.should_layout()
            {
                let inset = metrics::act_menu::WINDOW_INSET_PX as i32;
                let max_width = metrics::act_menu::MAX_WIDTH_PX as i32;
                let target_w = (width - 2 * inset).clamp(0, max_width);
                let (min_h, ideal_h, _, _) = panel.measure(gtk::Orientation::Vertical, target_w);
                let rect = place_panel(width, height, ideal_h, self.anchor.get());
                let (min_w, _, _, _) = panel.measure(gtk::Orientation::Horizontal, -1);
                let alloc_w = rect.width.max(min_w).min(width.max(min_w));
                let alloc_h = rect.height.max(min_h).min(height.max(min_h));
                panel.size_allocate(&gtk::Allocation::new(rect.x, rect.y, alloc_w, alloc_h), -1);
            }
            let prev = self.last_size.get();
            if prev != (width, height) {
                self.last_size.set((width, height));
                if let Some(cb) = self.on_alloc.borrow().as_ref().cloned() {
                    glib::idle_add_local_once(move || cb(width, height));
                }
            }
        }
    }
}

glib::wrapper! {
    pub struct ActMenuHost(ObjectSubclass<host_imp::ActMenuHost>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl ActMenuHost {
    fn new(scrim: &impl IsA<gtk::Widget>, panel: &impl IsA<gtk::Widget>) -> ActMenuHost {
        let host: ActMenuHost = glib::Object::new();
        let scrim_w: gtk::Widget = scrim.clone().upcast();
        let panel_w: gtk::Widget = panel.clone().upcast();
        scrim_w.set_parent(&host);
        panel_w.set_parent(&host);
        *host.imp().scrim.borrow_mut() = Some(scrim_w);
        *host.imp().panel.borrow_mut() = Some(panel_w);
        host
    }

    fn set_anchor(&self, anchor: Option<(f64, f64, f64, f64)>) {
        if self.imp().anchor.get() != anchor {
            self.imp().anchor.set(anchor);
            self.queue_allocate();
        }
    }

    fn set_on_alloc(&self, cb: AllocCallback) {
        *self.imp().on_alloc.borrow_mut() = Some(cb);
    }

    fn allocated_size(&self) -> Option<(i32, i32)> {
        let w = self.width();
        let h = self.height();
        (w > 0 && h > 0).then_some((w, h))
    }
}

struct ActMenuInner {
    last_menu: Option<GuiActMenu>,
    offer_id: u64,
    bound_keys: bool,
    title_fully_visible: bool,
    anchor: Anchor,
    anchor_ctx: AnchorContext,
    anchor_provider: Option<AnchorProvider>,
    title_label: Option<gtk::Label>,
    filter_width: i32,
    scrolled: Option<gtk::ScrolledWindow>,
    list_box: Option<gtk::Box>,
    row_widgets: HashMap<u16, gtk::Widget>,
    pending_scroll_selected: Option<u16>,
}

/// The window-level act menu overlay surface (`SurfaceKind::ActMenu`).
pub struct ActMenu {
    host: ActMenuHost,
    panel: gtk::Overlay,
    panel_box: gtk::Box,
    sink: IntentSink,
    state: Rc<RefCell<ActMenuInner>>,
}

impl ActMenu {
    pub fn new(sink: IntentSink) -> Rc<ActMenu> {
        let scrim = gtk::Box::builder()
            .hexpand(true)
            .vexpand(true)
            .can_focus(false)
            .css_classes(["minga-act-scrim"])
            .build();
        scrim.set_accessible_role(gtk::AccessibleRole::Presentation);

        let panel_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .build();
        let edge = gtk::Box::builder()
            .width_request(metrics::act_menu::EDGE_WIDTH_PX as i32)
            .halign(gtk::Align::Start)
            .vexpand(true)
            .can_target(false)
            .focusable(false)
            .css_classes(["minga-act-edge"])
            .build();
        edge.set_accessible_role(gtk::AccessibleRole::Presentation);

        let panel = gtk::Overlay::builder()
            .overflow(gtk::Overflow::Hidden)
            .css_classes(["minga-act-panel", "minga-act-role-neutral"])
            .build();
        panel.set_accessible_role(gtk::AccessibleRole::Menu);
        panel.set_child(Some(&panel_box));
        panel.add_overlay(&edge);

        let host = ActMenuHost::new(&scrim, &panel);
        host.set_visible(false);
        host.set_hexpand(true);
        host.set_vexpand(true);

        let state = Rc::new(RefCell::new(ActMenuInner {
            last_menu: None,
            offer_id: 0,
            bound_keys: false,
            title_fully_visible: false,
            anchor: Anchor::Centered,
            anchor_ctx: AnchorContext::default(),
            anchor_provider: None,
            title_label: None,
            filter_width: 0,
            scrolled: None,
            list_box: None,
            row_widgets: HashMap::new(),
            pending_scroll_selected: None,
        }));

        // Left and right clicks on the backdrop scrim dismiss the menu (`ActMenuOverlay.swift:27-30`).
        for button in [1u32, 3u32] {
            let click = gtk::GestureClick::builder().button(button).build();
            let sink_click = sink.clone();
            let state_click = Rc::clone(&state);
            click.connect_released(move |gesture, _, _, _| {
                gesture.set_state(gtk::EventSequenceState::Claimed);
                let offer_id = state_click.borrow().offer_id;
                if offer_id != 0 {
                    sink_click.action(GuiAction::ActMenuAction(ActMenuAction::Pointer {
                        offer_id,
                        action_id: 0,
                    }));
                }
            });
            scrim.add_controller(click);
        }

        // Standalone keyboard handler when mounted outside `Shell` (which intercepts keys in Capture phase).
        let key_ctrl = gtk::EventControllerKey::new();
        let state_key = Rc::clone(&state);
        let sink_key = sink.clone();
        let host_key = host.clone();
        key_ctrl.connect_key_pressed(move |controller, keyval, keycode, modifiers| {
            let (offer_id, bound_keys, title_fully_visible) = {
                let s = state_key.borrow();
                (s.offer_id, s.bound_keys, s.title_fully_visible)
            };
            if offer_id == 0 {
                return glib::Propagation::Proceed;
            }
            let unshifted = controller
                .widget()
                .and_then(|w| {
                    w.display().translate_key(
                        keycode,
                        gdk::ModifierType::empty(),
                        controller.group() as i32,
                    )
                })
                .map(|(k, ..)| k);
            let KeyRoute::Key {
                codepoint,
                modifiers: mod_bits,
            } = keys::route(keyval, unshifted, modifiers)
            else {
                return glib::Propagation::Proceed;
            };
            if bound_keys {
                let target_visible = title_fully_visible && host_key.is_mapped();
                sink_key.action(GuiAction::ActMenuAction(ActMenuAction::Key {
                    offer_id,
                    codepoint,
                    modifiers: mod_bits,
                    target_visible,
                }));
            } else {
                sink_key.key(codepoint, mod_bits);
            }
            glib::Propagation::Stop
        });
        host.add_controller(key_ctrl);

        let menu = Rc::new(ActMenu {
            host: host.clone(),
            panel,
            panel_box,
            sink,
            state,
        });

        let weak = Rc::downgrade(&menu);
        host.set_on_alloc(Rc::new(move |w, h| {
            if let Some(menu) = weak.upgrade() {
                menu.on_host_resized(w, h);
            }
        }));

        menu
    }

    /// Registers a provider invoked when presenting or resizing to resolve editor origin and caret rect into `ActMenu` coordinates.
    pub fn set_anchor_provider(&self, provider: impl Fn() -> AnchorContext + 'static) {
        self.state.borrow_mut().anchor_provider = Some(Rc::new(provider));
    }

    /// Updates editor cell metrics and optional origin/caret when used without a dynamic provider (e.g., in standalone tests).
    pub fn set_anchor_context(&self, ctx: AnchorContext) {
        let mut s = self.state.borrow_mut();
        s.anchor_ctx = ctx;
        let rect = resolve_anchor_rect(s.anchor, &s.anchor_ctx);
        drop(s);
        self.host.set_anchor(rect);
    }

    /// Whether the complete request title of `offer_id` is currently painted and visible (`ActMenuOverlay.swift:178-186, 351`).
    pub fn request_visible(&self, offer_id: u64) -> bool {
        let s = self.state.borrow();
        offer_id != 0 && s.offer_id == offer_id && s.title_fully_visible && self.host.is_mapped()
    }

    /// Sends composed filter text for the active bound menu (`ActMenuAction::FilterText`).
    pub fn send_filter_text(&self, text: &str) -> bool {
        let s = self.state.borrow();
        if s.offer_id == 0 || !s.bound_keys || text.is_empty() {
            return false;
        }
        self.sink
            .action(GuiAction::ActMenuAction(ActMenuAction::FilterText {
                offer_id: s.offer_id,
                text: text.as_bytes().to_vec(),
            }))
    }

    /// Returns whether the menu is currently visible.
    pub fn is_open(&self) -> bool {
        self.host.is_visible()
    }

    /// Returns the panel widget for inspection in tests.
    pub fn panel_widget(&self) -> gtk::Widget {
        self.panel.clone().upcast()
    }

    /// Returns the panel's allocated `(x, y, width, height)` inside the host overlay, if laid out.
    pub fn panel_bounds(&self) -> Option<(i32, i32, i32, i32)> {
        let bounds = self.panel.compute_bounds(&self.host)?;
        Some((
            bounds.x().round() as i32,
            bounds.y().round() as i32,
            bounds.width().round() as i32,
            bounds.height().round() as i32,
        ))
    }

    fn on_host_resized(&self, width: i32, height: i32) {
        let provider = self.state.borrow().anchor_provider.clone();
        if let Some(provider) = provider {
            let ctx = provider();
            let mut s = self.state.borrow_mut();
            s.anchor_ctx = ctx;
            let rect = resolve_anchor_rect(s.anchor, &s.anchor_ctx);
            drop(s);
            self.host.set_anchor(rect);
        }
        self.sync_title_fit(width, height);
        self.scroll_selected_into_view();
    }

    fn scroll_selected_into_view(&self) {
        let mut s = self.state.borrow_mut();
        let Some(selected_id) = s.pending_scroll_selected else {
            return;
        };
        let (Some(scrolled), Some(list_box), Some(row_w)) = (
            s.scrolled.as_ref(),
            s.list_box.as_ref(),
            s.row_widgets.get(&selected_id),
        ) else {
            s.pending_scroll_selected = None;
            return;
        };
        let adj = scrolled.vadjustment();
        let page = adj.page_size();
        let upper = adj.upper();
        if page <= 0.0 || upper <= page {
            return;
        }
        let Some(bounds) = row_w.compute_bounds(list_box) else {
            return;
        };
        if bounds.height() <= 0.0 {
            return;
        }
        let top = f64::from(bounds.y());
        let bottom = top + f64::from(bounds.height());
        let cur = adj.value();
        if top < cur {
            adj.set_value(top);
        } else if bottom > cur + page {
            adj.set_value((bottom - page).max(0.0));
        }
        s.pending_scroll_selected = None;
    }

    fn sync_title_fit(&self, bounds_width: i32, bounds_height: i32) {
        let mut s = self.state.borrow_mut();
        let Some(title_label) = s.title_label.clone() else {
            return;
        };
        if !s.bound_keys {
            s.title_fully_visible = false;
            return;
        }
        let query_empty = s
            .last_menu
            .as_ref()
            .is_none_or(|m| checked_text(&m.query).is_empty());
        let inset = metrics::act_menu::WINDOW_INSET_PX as i32;
        let max_w = metrics::act_menu::MAX_WIDTH_PX as i32;
        let panel_w = (bounds_width - 2 * inset).clamp(0, max_w);
        let pad_h = metrics::spacing::LG as i32;
        let mut title_w = (panel_w - 2 * pad_h).max(1);
        if query_empty && s.filter_width > 0 {
            title_w = (title_w - s.filter_width - metrics::spacing::SM as i32).max(1);
        }
        let max_h = max_label_height(bounds_height);
        let full_text = title_label.text().to_string();
        let fits = max_h > 0 && title_fits_height(&title_label, &full_text, title_w, max_h);
        if fits != s.title_fully_visible {
            s.title_fully_visible = fits;
            drop(s);
            if fits {
                title_label.set_lines(-1);
                title_label.set_ellipsize(pango::EllipsizeMode::None);
            } else {
                title_label.set_lines(2);
                title_label.set_ellipsize(pango::EllipsizeMode::End);
            }
        }
    }

    fn rebuild(&self, menu: &GuiActMenu) {
        clear_box(&self.panel_box);

        for cls in [
            "minga-act-role-neutral",
            "minga-act-role-minga",
            "minga-act-role-failure",
        ] {
            self.panel.remove_css_class(cls);
        }
        self.panel.add_css_class(role_class(menu.role));

        let title_text = checked_text(&menu.title).into_owned();
        let query_text = checked_text(&menu.query).into_owned();
        self.panel
            .update_property(&[gtk::accessible::Property::Label(&title_text)]);

        let offer_id = menu.offer_id;
        let bound_keys = menu.bound_keys != 0;

        // Header (`ActMenuOverlay.swift:173-241`).
        let header = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::XS as i32)
            .hexpand(true)
            .css_classes(["minga-act-header"])
            .build();

        let title_label = gtk::Label::builder()
            .label(&title_text)
            .xalign(0.0)
            .hexpand(true)
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .lines(2)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-act-title"])
            .build();
        title_label.set_accessible_role(gtk::AccessibleRole::Heading);

        let filter_label_text = if query_text.is_empty() {
            "\u{203a} filter".to_string()
        } else {
            format!("\u{203a} {query_text}")
        };
        let filter_lbl = gtk::Label::builder()
            .label(&filter_label_text)
            .single_line_mode(true)
            .xalign(0.0)
            .css_classes(["monospace"])
            .build();
        let filter_classes = if query_text.is_empty() {
            vec!["flat", "minga-act-filter"]
        } else {
            vec!["flat", "minga-act-filter", "minga-act-filter-active"]
        };
        let filter_btn = gtk::Button::builder()
            .child(&filter_lbl)
            .can_focus(false)
            .focus_on_click(false)
            .valign(gtk::Align::Baseline)
            .halign(if query_text.is_empty() {
                gtk::Align::End
            } else {
                gtk::Align::Start
            })
            .css_classes(filter_classes)
            .build();
        filter_btn.set_cursor_from_name(Some("pointer"));
        filter_btn.update_property(&[
            gtk::accessible::Property::Label("Filter actions"),
            gtk::accessible::Property::Description(&query_text),
        ]);
        {
            let sink = self.sink.clone();
            filter_btn.connect_clicked(move |_| {
                if offer_id != 0 {
                    sink.action(GuiAction::ActMenuAction(ActMenuAction::Pointer {
                        offer_id,
                        action_id: u16::MAX,
                    }));
                }
            });
        }
        let (_, filter_nat_w, _, _) = filter_btn.measure(gtk::Orientation::Horizontal, -1);
        let inline_filter =
            query_text.is_empty() || (query_text.chars().count() <= 16 && filter_nat_w <= 160);
        if inline_filter {
            filter_btn.set_halign(gtk::Align::End);
        }

        let title_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .build();
        title_row.append(&title_label);
        if inline_filter {
            title_row.append(&filter_btn);
            header.append(&title_row);
        } else {
            header.append(&title_row);
            header.append(&filter_btn);
        }
        self.panel_box.append(&header);

        // Lead decision bar (`ActMenuOverlay.swift:198-213`).
        if let Some(primary) = menu.lead.first() {
            self.panel_box.append(&build_rule());
            let bar = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::MD as i32)
                .hexpand(true)
                .css_classes(["minga-act-decision-bar"])
                .build();
            if menu.lead.len() == 2 {
                let secondary = &menu.lead[1];
                let shows_shortcut = !primary.hint.is_empty() || !secondary.hint.is_empty();
                let compact = primary.detail.is_empty() && secondary.detail.is_empty();
                bar.set_homogeneous(true);
                bar.append(&self.build_decision_button(menu, primary, shows_shortcut, compact));
                bar.append(&self.build_decision_button(menu, secondary, shows_shortcut, compact));
            } else {
                let shows_shortcut = !primary.hint.is_empty();
                let compact = primary.detail.is_empty();
                bar.append(&self.build_decision_button(menu, primary, shows_shortcut, compact));
            }
            self.panel_box.append(&bar);
        }

        // Body: empty state or scrollable grouped list (`ActMenuOverlay.swift:136-154, 243-278`).
        let mut row_widgets = HashMap::new();
        let mut scrolled_out = None;
        let mut list_box_out = None;

        if menu.lead.is_empty() && menu.rows.is_empty() {
            self.panel_box.append(&build_rule());
            let empty_text = if query_text.is_empty() {
                "No actions"
            } else {
                "No matching actions"
            };
            let empty = gtk::Label::builder()
                .label(empty_text)
                .xalign(0.0)
                .hexpand(true)
                .css_classes(["minga-act-empty"])
                .build();
            empty.set_accessible_role(gtk::AccessibleRole::Status);
            self.panel_box.append(&empty);
        } else if !menu.rows.is_empty() {
            let list_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(0)
                .hexpand(true)
                .css_classes(["minga-act-list"])
                .build();

            for (idx, row) in menu.rows.iter().enumerate() {
                let same_section = idx > 0 && row.section == menu.rows[idx - 1].section;
                if !same_section {
                    if row.section.is_empty() {
                        list_box.append(&build_rule());
                    } else {
                        let section_text = checked_text(&row.section);
                        let sec_row = gtk::Box::builder()
                            .orientation(gtk::Orientation::Horizontal)
                            .spacing(metrics::spacing::SM as i32)
                            .hexpand(true)
                            .css_classes(["minga-act-section-wrap"])
                            .build();
                        let sec_lbl = gtk::Label::builder()
                            .label(section_text.as_ref())
                            .single_line_mode(true)
                            .xalign(0.0)
                            .css_classes(["minga-act-section"])
                            .build();
                        sec_lbl.set_accessible_role(gtk::AccessibleRole::Heading);
                        sec_row.append(&sec_lbl);
                        sec_row.append(&build_rule());
                        list_box.append(&sec_row);
                    }
                }
                let item = self.build_list_row(menu, row);
                row_widgets.insert(row.id, item.clone());
                list_box.append(&item);
            }

            let scrolled = gtk::ScrolledWindow::builder()
                .hscrollbar_policy(gtk::PolicyType::Never)
                .vscrollbar_policy(gtk::PolicyType::Automatic)
                .propagate_natural_height(true)
                .min_content_height(0)
                .vexpand(true)
                .hexpand(true)
                .child(&list_box)
                .build();
            self.panel_box.append(&scrolled);
            scrolled_out = Some(scrolled);
            list_box_out = Some(list_box);
        }

        let pending_scroll_selected = (menu.selected != 0
            && menu.rows.iter().any(|r| r.id == menu.selected))
        .then_some(menu.selected);
        {
            let mut s = self.state.borrow_mut();
            s.title_label = Some(title_label);
            s.filter_width = filter_nat_w;
            s.scrolled = scrolled_out.clone();
            s.list_box = list_box_out;
            s.row_widgets = row_widgets;
            s.title_fully_visible = false;
            s.bound_keys = bound_keys;
            s.pending_scroll_selected = pending_scroll_selected;
        }
        let (bounds_w, bounds_h) = self.host.allocated_size().unwrap_or((800, 600));
        self.sync_title_fit(bounds_w, bounds_h);

        // Scroll selected list row into view once the ScrolledWindow receives its layout (`ActMenuOverlay.swift:147-151`).
        if let (Some(scrolled), Some(selected_id)) = (scrolled_out, pending_scroll_selected) {
            let state_scroll = Rc::clone(&self.state);
            let try_scroll = Rc::new(move || {
                let mut s = state_scroll.borrow_mut();
                if s.pending_scroll_selected != Some(selected_id) {
                    return;
                }
                let (Some(sc), Some(lb), Some(rw)) = (
                    s.scrolled.as_ref(),
                    s.list_box.as_ref(),
                    s.row_widgets.get(&selected_id),
                ) else {
                    s.pending_scroll_selected = None;
                    return;
                };
                let adj = sc.vadjustment();
                let page = adj.page_size();
                let upper = adj.upper();
                if page <= 0.0 || upper <= page {
                    return;
                }
                if let Some(bounds) = rw.compute_bounds(lb)
                    && bounds.height() > 0.0
                {
                    let top = f64::from(bounds.y());
                    let bottom = top + f64::from(bounds.height());
                    let cur = adj.value();
                    if top < cur {
                        adj.set_value(top);
                    } else if bottom > cur + page {
                        adj.set_value((bottom - page).max(0.0));
                    }
                    s.pending_scroll_selected = None;
                }
            });
            let adj = scrolled.vadjustment();
            let cb1 = Rc::clone(&try_scroll);
            adj.connect_notify_local(Some("page-size"), move |_, _| {
                let f = Rc::clone(&cb1);
                glib::idle_add_local_once(move || f());
            });
            let cb2 = Rc::clone(&try_scroll);
            adj.connect_notify_local(Some("upper"), move |_, _| {
                let f = Rc::clone(&cb2);
                glib::idle_add_local_once(move || f());
            });
            glib::idle_add_local_once(move || try_scroll());
        }
    }

    fn build_decision_button(
        &self,
        menu: &GuiActMenu,
        row: &ActMenuRow,
        shows_shortcut: bool,
        compact: bool,
    ) -> gtk::Widget {
        let content = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::XS as i32)
            .hexpand(true)
            .vexpand(true)
            .build();

        let top = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .hexpand(true)
            .build();
        let key_lbl = gtk::Label::builder()
            .label(checked_text(&row.key).as_ref())
            .single_line_mode(true)
            .xalign(0.0)
            .valign(gtk::Align::Baseline)
            .width_request(metrics::act_menu::DECISION_KEY_WIDTH_PX as i32)
            .css_classes(["minga-act-key", "monospace"])
            .build();
        let title_lbl = gtk::Label::builder()
            .label(checked_text(&row.label).as_ref())
            .xalign(0.0)
            .hexpand(true)
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .lines(2)
            .ellipsize(pango::EllipsizeMode::End)
            .valign(gtk::Align::Baseline)
            .css_classes(["minga-act-decision-label"])
            .build();
        let detail_text = checked_text(&row.detail);
        let single_line = detail_text.is_empty();
        if single_line {
            content.set_vexpand(false);
            content.set_valign(gtk::Align::Center);
        }
        top.append(&key_lbl);
        top.append(&title_lbl);
        if single_line && shows_shortcut {
            let hint_text = checked_text(&row.hint);
            if !hint_text.is_empty() {
                let shortcut_lbl = gtk::Label::builder()
                    .label(hint_text.as_ref())
                    .single_line_mode(true)
                    .xalign(1.0)
                    .valign(gtk::Align::Baseline)
                    .css_classes(["minga-act-shortcut", "monospace"])
                    .build();
                top.append(&shortcut_lbl);
            }
        }
        content.append(&top);

        if !single_line {
            let detail_lbl = gtk::Label::builder()
                .label(detail_text.as_ref())
                .xalign(0.0)
                .hexpand(true)
                .wrap(true)
                .wrap_mode(pango::WrapMode::WordChar)
                .lines(3)
                .ellipsize(pango::EllipsizeMode::End)
                .margin_start(metrics::act_menu::DECISION_DETAIL_INDENT_PX as i32)
                .css_classes(["minga-act-detail"])
                .build();
            content.append(&detail_lbl);
        }

        if shows_shortcut && !single_line {
            let spacer = gtk::Box::builder().vexpand(true).build();
            content.append(&spacer);
            let hint_text = checked_text(&row.hint);
            let shortcut_lbl = gtk::Label::builder()
                .label(if hint_text.is_empty() {
                    " "
                } else {
                    hint_text.as_ref()
                })
                .single_line_mode(true)
                .xalign(1.0)
                .hexpand(true)
                .css_classes(["minga-act-shortcut", "monospace"])
                .build();
            content.append(&shortcut_lbl);
        }

        self.wrap_action_button(menu, row, &content, true, compact)
    }

    fn build_list_row(&self, menu: &GuiActMenu, row: &ActMenuRow) -> gtk::Widget {
        let content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .hexpand(true)
            .build();

        let key_lbl = gtk::Label::builder()
            .label(checked_text(&row.key).as_ref())
            .single_line_mode(true)
            .xalign(0.0)
            .valign(gtk::Align::Baseline)
            .width_request(metrics::act_menu::ROW_KEY_WIDTH_PX as i32)
            .css_classes(["minga-act-key", "monospace"])
            .build();
        content.append(&key_lbl);

        let wording = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::HAIRLINE as i32)
            .hexpand(true)
            .valign(gtk::Align::Center)
            .build();
        let label_lbl = gtk::Label::builder()
            .label(checked_text(&row.label).as_ref())
            .xalign(0.0)
            .hexpand(true)
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .lines(2)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-act-row-label"])
            .build();
        wording.append(&label_lbl);

        let detail_text = checked_text(&row.detail);
        if !detail_text.is_empty() {
            let detail_lbl = gtk::Label::builder()
                .label(detail_text.as_ref())
                .xalign(0.0)
                .hexpand(true)
                .wrap(true)
                .wrap_mode(pango::WrapMode::WordChar)
                .lines(3)
                .ellipsize(pango::EllipsizeMode::End)
                .css_classes(["minga-act-detail"])
                .build();
            wording.append(&detail_lbl);
        }
        content.append(&wording);

        let hint_text = checked_text(&row.hint);
        if !hint_text.is_empty() {
            let shortcut_lbl = gtk::Label::builder()
                .label(hint_text.as_ref())
                .single_line_mode(true)
                .xalign(1.0)
                .valign(gtk::Align::Baseline)
                .css_classes(["minga-act-shortcut", "monospace"])
                .build();
            content.append(&shortcut_lbl);
        }

        self.wrap_action_button(menu, row, &content, false, false)
    }

    fn wrap_action_button(
        &self,
        menu: &GuiActMenu,
        row: &ActMenuRow,
        content: &gtk::Box,
        decision: bool,
        compact: bool,
    ) -> gtk::Widget {
        let enabled = row_enabled(menu.offer_id, row.id);
        let selected = menu.selected != 0 && row.id == menu.selected;
        let base_class = if decision {
            "minga-act-decision"
        } else {
            "minga-act-row"
        };
        let mut classes = vec!["flat", base_class];
        if decision && compact {
            classes.push("minga-act-decision-compact");
        }
        if selected {
            classes.push("minga-act-selected");
        }

        let btn = gtk::Button::builder()
            .child(content)
            .can_focus(false)
            .focus_on_click(false)
            .sensitive(enabled)
            .hexpand(true)
            .css_classes(classes)
            .build();
        if enabled {
            btn.set_cursor_from_name(Some("pointer"));
        }
        btn.set_accessible_role(gtk::AccessibleRole::MenuItem);
        let label_text = checked_text(&row.label);
        let desc_text = row_accessible_description(row);
        btn.update_property(&[
            gtk::accessible::Property::Label(label_text.as_ref()),
            gtk::accessible::Property::Description(&desc_text),
        ]);
        btn.update_state(&[gtk::accessible::State::Selected(Some(selected))]);

        let offer_id = menu.offer_id;
        let action_id = row.id;
        let bound_keys = menu.bound_keys != 0;
        let sink = self.sink.clone();
        let state = Rc::clone(&self.state);
        let host = self.host.clone();
        btn.connect_clicked(move |_| {
            if !row_enabled(offer_id, action_id) {
                return;
            }
            if bound_keys {
                let s = state.borrow();
                let target_visible =
                    s.offer_id == offer_id && s.title_fully_visible && host.is_mapped();
                sink.action(GuiAction::ActMenuAction(ActMenuAction::PointerBound {
                    offer_id,
                    action_id,
                    target_visible,
                }));
            } else {
                sink.action(GuiAction::ActMenuAction(ActMenuAction::Pointer {
                    offer_id,
                    action_id,
                }));
            }
        });
        btn.upcast()
    }
}

impl Surface for Rc<ActMenu> {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::ActMenu
    }

    fn widget(&self) -> gtk::Widget {
        self.host.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        let open = model.chrome.is_open(SurfaceKind::ActMenu);
        let Some(menu) = model.chrome.act_menu().filter(|m| open && m.visible != 0) else {
            let mut s = self.state.borrow_mut();
            let was_open = s.offer_id != 0 || self.host.is_visible();
            s.last_menu = None;
            s.offer_id = 0;
            s.bound_keys = false;
            s.title_fully_visible = false;
            s.title_label = None;
            s.scrolled = None;
            s.list_box = None;
            s.row_widgets.clear();
            s.pending_scroll_selected = None;
            drop(s);
            if was_open {
                self.host.set_visible(false);
                self.host.set_anchor(None);
                clear_box(&self.panel_box);
            }
            return;
        };

        let anchor = Anchor::from_wire(menu.anchor_row, menu.anchor_column);
        let provider = self.state.borrow().anchor_provider.clone();
        let next_ctx = provider.map(|p| p());
        let (changed, rect) = {
            let mut s = self.state.borrow_mut();
            if let Some(ctx) = next_ctx {
                s.anchor_ctx = ctx;
            }
            let changed = s.last_menu.as_ref() != Some(menu);
            if changed {
                s.last_menu = Some(menu.clone());
            }
            s.offer_id = menu.offer_id;
            s.bound_keys = menu.bound_keys != 0;
            s.anchor = anchor;
            let rect = resolve_anchor_rect(anchor, &s.anchor_ctx);
            (changed, rect)
        };

        if changed {
            self.rebuild(menu);
        } else if let Some((w, h)) = self.host.allocated_size() {
            self.sync_title_fit(w, h);
        }

        self.host.set_anchor(rect);
        if !self.host.is_visible() {
            self.host.set_visible(true);
        }
        self.host.queue_allocate();
    }
}

fn title_fits_height(label: &gtk::Label, text: &str, width_px: i32, max_height_px: i32) -> bool {
    if max_height_px <= 0 || width_px <= 0 {
        return false;
    }
    let layout = label.create_pango_layout(Some(text));
    layout.set_wrap(pango::WrapMode::WordChar);
    layout.set_width(width_px.saturating_mul(pango::SCALE));
    let (_, height) = layout.pixel_size();
    height <= max_height_px
}

fn build_rule() -> gtk::Box {
    let rule = gtk::Box::builder()
        .height_request(metrics::spacing::PIXEL as i32)
        .hexpand(true)
        .valign(gtk::Align::Center)
        .can_target(false)
        .focusable(false)
        .css_classes(["minga-act-rule"])
        .build();
    rule.set_accessible_role(gtk::AccessibleRole::Presentation);
    rule
}

fn clear_box(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn anchor_decodes_centered_caret_and_grid() {
        assert_eq!(Anchor::from_wire(0xFFFF, 0xFFFF), Anchor::Centered);
        assert_eq!(Anchor::from_wire(0xFFFE, 0xFFFE), Anchor::Caret);
        assert_eq!(
            Anchor::from_wire(4, 17),
            Anchor::Grid { row: 4, column: 17 }
        );
    }

    #[test]
    fn placement_centers_and_clamps_inside_window_inset() {
        let centered = place_panel(800, 600, 220, None);
        assert_eq!(
            centered,
            PlacementRect {
                x: (800 - 420) / 2,
                y: (600 - 220) / 2,
                width: 420,
                height: 220,
            }
        );

        let narrow = place_panel(320, 400, 120, None);
        assert_eq!(narrow.width, 320 - 16);
        assert_eq!(narrow.x, 8);
    }

    #[test]
    fn placement_places_below_anchor_or_flips_above_near_bottom_edge_and_clamps_edges() {
        // Room below anchor -> places at bottom + 4 px gap.
        let below = place_panel(800, 600, 150, Some((100.0, 80.0, 9.0, 18.0)));
        assert_eq!(below.x, 100);
        assert_eq!(below.y, 80 + 18 + 4);

        // Near bottom edge -> flips above anchor (top - 4 - height).
        let flipped = place_panel(800, 600, 150, Some((100.0, 500.0, 9.0, 18.0)));
        assert_eq!(flipped.y, 500 - 4 - 150);

        // Near right edge -> clamped inside 800 - 420 - 8 = 372.
        let right_clamped = place_panel(800, 600, 120, Some((750.0, 80.0, 9.0, 18.0)));
        assert_eq!(right_clamped.x, 800 - 420 - 8);

        // Near top-left corner where neither below nor above fits cleanly -> clamped to 8 px inset.
        let top_clamped = place_panel(800, 200, 180, Some((2.0, 20.0, 9.0, 18.0)));
        assert_eq!(top_clamped.x, 8);
        assert_eq!(top_clamped.y, 8);
        assert_eq!(top_clamped.height, 180);

        // Taller than window -> clamped to window height - 2 * 8 px inset.
        let tall = place_panel(800, 300, 900, Some((100.0, 40.0, 9.0, 18.0)));
        assert_eq!(tall.height, 300 - 16);
        assert_eq!(tall.y, 8);
    }

    #[test]
    fn row_enabled_rejects_sentinel_ids() {
        assert!(!row_enabled(0, 1));
        assert!(!row_enabled(7, 0));
        assert!(!row_enabled(7, u16::MAX));
        assert!(row_enabled(7, 1));
        assert!(row_enabled(7, 42));
    }

    #[test]
    fn role_class_maps_neutral_minga_and_failure() {
        assert_eq!(role_class(0), "minga-act-role-neutral");
        assert_eq!(role_class(1), "minga-act-role-minga");
        assert_eq!(role_class(2), "minga-act-role-failure");
        assert_eq!(role_class(9), "minga-act-role-neutral");
    }
}
