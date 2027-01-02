//! Shared native GTK4 popover card surface (`gui_popover_card`, `0xBC`) for hover, signature help, float popups, and extension panels.

use std::cell::{Cell, RefCell};
use std::fmt::Write;
use std::rc::Rc;

use gtk::glib;
use gtk::prelude::*;
use gtk4 as gtk;
use minga_frontend_core::PopoverCardChrome;
use minga_model::design_tokens::ColorRole;
use minga_wire::generated::enums::{
    PopoverBlockKind, PopoverCardSurface, PopoverExtentKind, PopoverPlacement, PopoverSize,
    PopoverTone,
};
use minga_wire::generated::messages::{
    GuiPopoverCard, PopoverAction, PopoverBlock, PopoverPayloadAction,
};
use minga_wire::outbound::GuiAction;

use crate::style::RoleColors;

use super::fallback::Fallback;
use super::{IntentSink, Presented, Surface, SurfaceKind};

// Surface flags (`docs/protocol_schema.toml`, `gui_popover_card`).
const FLAG_SELECTABLE_TEXT: u8 = 0x01;
#[allow(dead_code)]
const FLAG_PROTECT_CARET: u8 = 0x02;
const FLAG_DISMISS_ON_OUTSIDE_CLICK: u8 = 0x04;
const FLAG_OCCLUDE_POINTER: u8 = 0x08;
const FLAG_NO_SHADOW: u8 = 0x10;

// Block flags (`docs/protocol_schema.toml`, `popover_block`).
const BLOCK_SELECTED: u8 = 0x01;
const BLOCK_EXPANDABLE: u8 = 0x02;
const BLOCK_EXPANDED: u8 = 0x04;
const BLOCK_COMPACT_HIDE: u8 = 0x08;

// Span flags (`docs/protocol_schema.toml`, `popover_span`).
const SPAN_BOLD: u8 = 0x01;
const SPAN_ITALIC: u8 = 0x02;
const SPAN_MONOSPACE: u8 = 0x04;
const SPAN_UNDERLINE: u8 = 0x08;
const SPAN_SELECTED_LINK: u8 = 0x10;

/// Returns the CSS tone class suffix for a [`PopoverTone`].
pub fn tone_class(tone: PopoverTone) -> &'static str {
    match tone {
        PopoverTone::None => "minga-tone-none",
        PopoverTone::Accent => "minga-tone-accent",
        PopoverTone::Muted => "minga-tone-muted",
        PopoverTone::Error => "minga-tone-error",
        PopoverTone::Warning => "minga-tone-warning",
        PopoverTone::Info => "minga-tone-info",
        PopoverTone::Hint => "minga-tone-hint",
        PopoverTone::Done => "minga-tone-done",
        PopoverTone::Minga => "minga-tone-minga",
        PopoverTone::SyntaxKeyword => "minga-tone-syntax-keyword",
        PopoverTone::SyntaxFunction => "minga-tone-syntax-function",
        PopoverTone::SyntaxType => "minga-tone-syntax-type",
        PopoverTone::SyntaxString => "minga-tone-syntax-string",
        PopoverTone::SyntaxNumber => "minga-tone-syntax-number",
        PopoverTone::SyntaxComment => "minga-tone-syntax-comment",
        PopoverTone::SyntaxOperator => "minga-tone-syntax-operator",
        PopoverTone::SyntaxConstant => "minga-tone-syntax-constant",
        PopoverTone::SyntaxVariable => "minga-tone-syntax-variable",
        PopoverTone::SyntaxPunctuation => "minga-tone-syntax-punctuation",
        PopoverTone::SyntaxAttribute => "minga-tone-syntax-attribute",
        PopoverTone::SyntaxModule => "minga-tone-syntax-module",
    }
}

/// Maps a [`PopoverTone`] to the matching theme [`ColorRole`], matching `style::css` `.minga-tone-*`.
fn tone_role(tone: PopoverTone) -> Option<ColorRole> {
    match tone {
        PopoverTone::None => None,
        PopoverTone::Accent => Some(ColorRole::Focus),
        PopoverTone::Muted => Some(ColorRole::TextMuted),
        PopoverTone::Error => Some(ColorRole::Failure),
        PopoverTone::Warning => Some(ColorRole::Warning),
        PopoverTone::Info | PopoverTone::Hint => Some(ColorRole::Info),
        PopoverTone::Done => Some(ColorRole::Done),
        PopoverTone::Minga | PopoverTone::SyntaxKeyword => Some(ColorRole::Minga),
        PopoverTone::SyntaxFunction => Some(ColorRole::Info),
        PopoverTone::SyntaxType => Some(ColorRole::Warning),
        PopoverTone::SyntaxString => Some(ColorRole::Done),
        PopoverTone::SyntaxNumber | PopoverTone::SyntaxConstant => Some(ColorRole::NeedsYou),
        PopoverTone::SyntaxComment | PopoverTone::SyntaxPunctuation => Some(ColorRole::TextMuted),
        PopoverTone::SyntaxOperator | PopoverTone::SyntaxVariable => Some(ColorRole::Text),
        PopoverTone::SyntaxAttribute => Some(ColorRole::Waiting),
        PopoverTone::SyntaxModule => Some(ColorRole::Group),
    }
}

fn roles_from_model(model: Presented<'_>) -> RoleColors {
    let theme = model.committed.theme();
    if theme.colors().is_empty() {
        RoleColors::default()
    } else {
        let fallback = RoleColors::default();
        RoleColors::from_fn(|role| {
            theme
                .color(role.slot())
                .map(crate::editor::theme::rgb24)
                .unwrap_or_else(|| fallback.get(role))
        })
    }
}

struct BlockRenderCtx<'a> {
    surface_id: u8,
    offer: u64,
    selectable: bool,
    selected_links: &'a [u64],
    roles: &'a RoleColors,
    sink: &'a IntentSink,
}

/// Optional editor geometry hook so anchored popover cards follow `(anchor_row, anchor_col)`.
#[derive(Clone, Copy, Debug, Default)]
pub struct AnchorMetrics {
    pub cell_width: f64,
    pub cell_height: f64,
    pub origin_x: f64,
    pub origin_y: f64,
    /// The active editor's painted caret, in overlay coordinates, when the popup follows it.
    pub caret: Option<gtk::gdk::Rectangle>,
}

type AnchorProvider = Rc<dyn Fn() -> AnchorMetrics>;

const POPOVER_LINK_PREFIX: &str = "minga-popover://link/";

#[derive(Clone, Copy, Debug)]
enum PendingScroll {
    Offset(u16),
    PreserveY(f64),
}

/// Singleton popover card surface bound to one `PopoverCardSurface` (`Hover`, `SignatureHelp`, or `FloatPopup`).
pub struct PopoverCardSurfaceView {
    kind: SurfaceKind,
    surface: PopoverCardSurface,
    root: gtk::Box,
    card_slot: gtk::Box,
    sink: IntentSink,
    current_card: RefCell<Option<GuiPopoverCard>>,
    current_roles: RefCell<RoleColors>,
    body_scroller: RefCell<Option<gtk::ScrolledWindow>>,
    body_box: RefCell<Option<gtk::Box>>,
    pending_scroll: Rc<Cell<Option<PendingScroll>>>,
    anchor_provider: RefCell<Option<AnchorProvider>>,
    available_width: Cell<i32>,
    available_height: Cell<i32>,
}

impl PopoverCardSurfaceView {
    /// Creates a singleton popover card surface for `kind`.
    pub fn new(kind: SurfaceKind, sink: IntentSink) -> Self {
        let surface = match kind {
            SurfaceKind::Hover => PopoverCardSurface::Hover,
            SurfaceKind::SignatureHelp => PopoverCardSurface::SignatureHelp,
            SurfaceKind::FloatPopup => PopoverCardSurface::FloatPopup,
            _ => {
                unreachable!("singleton popover card requires Hover, SignatureHelp, or FloatPopup")
            }
        };
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .visible(false)
            .build();
        root.add_css_class("minga-popover-host");
        let card_slot = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .build();
        root.append(&card_slot);

        Self {
            kind,
            surface,
            root,
            card_slot,
            sink,
            current_card: RefCell::new(None),
            current_roles: RefCell::new(RoleColors::default()),
            body_scroller: RefCell::new(None),
            body_box: RefCell::new(None),
            pending_scroll: Rc::new(Cell::new(None)),
            anchor_provider: RefCell::new(None),
            available_width: Cell::new(0),
            available_height: Cell::new(0),
        }
    }

    /// Sets the anchor metrics provider for anchored placements.
    pub fn set_anchor_provider(&self, provider: impl Fn() -> AnchorMetrics + 'static) {
        *self.anchor_provider.borrow_mut() = Some(Rc::new(provider));
    }

    /// Updates the available height used by `percent` / `lines` extents.
    pub fn set_available_height(&self, height: i32) {
        self.available_height.set(height.max(0));
    }

    /// Current committed card, if visible.
    pub fn current(&self) -> Option<GuiPopoverCard> {
        self.current_card.borrow().clone()
    }

    /// Computes a clamped overlay rectangle for an anchored popover card inside `(width, height)`.
    pub fn position_in_overlay(
        &self,
        overlay_width: i32,
        overlay_height: i32,
    ) -> Option<gtk::gdk::Rectangle> {
        let card = self.current_card.borrow();
        let card = card.as_ref()?;
        match card.placement {
            PopoverPlacement::AnchoredAbove | PopoverPlacement::AnchoredBelow => {
                let metrics = self
                    .anchor_provider
                    .borrow()
                    .as_ref()
                    .map(|p| p())
                    .unwrap_or_default();
                let (_min_w, nat_w, _, _) = self.root.measure(gtk::Orientation::Horizontal, -1);
                let max_w = size_max_width(card.size_hint).min(overlay_width.max(120));
                let card_w = nat_w.clamp(120, max_w);
                let (_min_h, nat_h, _, _) = self.root.measure(gtk::Orientation::Vertical, card_w);
                let card_h = nat_h.clamp(24, overlay_height.max(24));
                let anchor_x = (metrics.origin_x
                    + f64::from(card.anchor_col) * metrics.cell_width.max(1.0))
                    as i32;
                let anchor_y = (metrics.origin_y
                    + f64::from(card.anchor_row) * metrics.cell_height.max(1.0))
                    as i32;
                let line_h = metrics.cell_height.max(16.0) as i32;
                let x = anchor_x.clamp(0, (overlay_width - card_w).max(0));
                let y = match card.placement {
                    PopoverPlacement::AnchoredAbove => {
                        let above = anchor_y - card_h - 4;
                        if above >= 0 {
                            above
                        } else {
                            (anchor_y + line_h + 4).clamp(0, (overlay_height - card_h).max(0))
                        }
                    }
                    _ => {
                        let below = anchor_y + line_h + 4;
                        if below + card_h <= overlay_height {
                            below
                        } else {
                            (anchor_y - card_h - 4).clamp(0, (overlay_height - card_h).max(0))
                        }
                    }
                };
                Some(gtk::gdk::Rectangle::new(x, y, card_w, card_h))
            }
            _ => None,
        }
    }

    fn apply_card(&self, chrome: Option<&PopoverCardChrome>) {
        let prev_card = self.current_card.borrow().clone();
        let prev_y = self
            .body_scroller
            .borrow()
            .as_ref()
            .map(|scroller| scroller.vadjustment().value());
        clear_children(&self.card_slot);
        match chrome.filter(|c| c.visible()) {
            None => {
                *self.current_card.borrow_mut() = None;
                *self.body_scroller.borrow_mut() = None;
                *self.body_box.borrow_mut() = None;
                self.pending_scroll.set(None);
                self.root.set_visible(false);
            }
            Some(held) => {
                let card = &held.card;
                *self.current_card.borrow_mut() = Some(card.clone());
                let (widget, scroller, body) = build_card_parts(
                    card,
                    &self.sink,
                    &self.current_roles.borrow(),
                    self.available_width.get(),
                    self.available_height.get(),
                );
                let desired_scroll = match prev_card.as_ref() {
                    Some(prev)
                        if prev.offer == card.offer && prev.scroll_offset == card.scroll_offset =>
                    {
                        prev_y
                            .filter(|&y| y > 0.0)
                            .map(PendingScroll::PreserveY)
                            .or_else(|| {
                                (card.scroll_offset > 0)
                                    .then_some(PendingScroll::Offset(card.scroll_offset))
                            })
                    }
                    _ if card.scroll_offset > 0 => Some(PendingScroll::Offset(card.scroll_offset)),
                    _ => None,
                };
                self.pending_scroll.set(desired_scroll);
                if let (Some(scroller_ref), Some(body_ref)) = (scroller.as_ref(), body.as_ref()) {
                    let vadj = scroller_ref.vadjustment();
                    let scroller_w = scroller_ref.downgrade();
                    let body_w = body_ref.downgrade();
                    let pending = Rc::clone(&self.pending_scroll);
                    vadj.connect_upper_notify(move |_| {
                        if let (Some(s), Some(b)) = (scroller_w.upgrade(), body_w.upgrade()) {
                            apply_pending_scroll(&s, &b, &pending);
                        }
                    });
                    let scroller_w = scroller_ref.downgrade();
                    let body_w = body_ref.downgrade();
                    let pending = Rc::clone(&self.pending_scroll);
                    vadj.connect_page_size_notify(move |_| {
                        if let (Some(s), Some(b)) = (scroller_w.upgrade(), body_w.upgrade()) {
                            apply_pending_scroll(&s, &b, &pending);
                        }
                    });
                    apply_pending_scroll(scroller_ref, body_ref, &self.pending_scroll);
                }
                *self.body_scroller.borrow_mut() = scroller;
                *self.body_box.borrow_mut() = body;
                self.card_slot.append(&widget);
                match card.placement {
                    PopoverPlacement::Floating => {
                        self.root.set_halign(gtk::Align::Center);
                        self.root.set_valign(gtk::Align::Center);
                    }
                    PopoverPlacement::DockBottom => {
                        self.root.set_halign(gtk::Align::Fill);
                        self.root.set_valign(gtk::Align::End);
                    }
                    PopoverPlacement::DockRight => {
                        self.root.set_halign(gtk::Align::End);
                        self.root.set_valign(gtk::Align::Fill);
                    }
                    PopoverPlacement::AnchoredAbove | PopoverPlacement::AnchoredBelow => {
                        self.root.set_halign(gtk::Align::Start);
                        self.root.set_valign(gtk::Align::Start);
                    }
                }
                self.root.set_visible(true);
            }
        }
    }
}

impl Surface for PopoverCardSurfaceView {
    fn kind(&self) -> SurfaceKind {
        self.kind
    }

    fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        let roles = roles_from_model(model);
        let theme_changed = *self.current_roles.borrow() != roles;
        let held = model.chrome.popover_card(self.surface, 0);
        let prev = self.current_card.borrow().clone();
        match (prev.as_ref(), held.filter(|c| c.visible())) {
            (None, None) => {
                if theme_changed {
                    *self.current_roles.borrow_mut() = roles;
                }
            }
            (Some(old), Some(new)) if !theme_changed && same_card_except_scroll(old, &new.card) => {
                if old.scroll_offset != new.card.scroll_offset {
                    *self.current_card.borrow_mut() = Some(new.card.clone());
                    self.pending_scroll
                        .set(Some(PendingScroll::Offset(new.card.scroll_offset)));
                    if let (Some(scroller), Some(body)) = (
                        self.body_scroller.borrow().as_ref(),
                        self.body_box.borrow().as_ref(),
                    ) {
                        apply_pending_scroll(scroller, body, &self.pending_scroll);
                    }
                }
            }
            _ => {
                *self.current_roles.borrow_mut() = roles;
                self.apply_card(held);
            }
        }
    }
}

/// Multi-instance extension panel surface rendering all visible `ExtensionPanel` popover cards (and keeping a fallback if only a legacy overlay is open).
pub struct ExtensionPanelCardsView {
    dock_bottom: gtk::Box,
    dock_right: gtk::Box,
    floating: gtk::Box,
    fallback: Fallback,
    sink: IntentSink,
    current_cards: RefCell<Vec<MountedExtensionCard>>,
    current_roles: RefCell<RoleColors>,
    available_width: Cell<i32>,
    available_height: Cell<i32>,
}

struct MountedExtensionCard {
    card: GuiPopoverCard,
    widget: gtk::Box,
    body_scroller: Option<gtk::ScrolledWindow>,
}

impl MountedExtensionCard {
    fn focused_widget(&self) -> Option<gtk::Widget> {
        self.widget
            .root()?
            .focus()
            .filter(|focus| focus.is_ancestor(&self.widget))
    }

    fn footer_buttons(&self) -> impl Iterator<Item = gtk::Widget> {
        let footer = std::iter::successors(self.widget.first_child(), gtk::Widget::next_sibling)
            .find(|child| child.has_css_class("minga-popover-footer"));
        std::iter::successors(
            footer.and_then(|footer| footer.first_child()),
            gtk::Widget::next_sibling,
        )
    }

    fn restore_footer_focus(&self, index: Option<usize>) {
        let button = index.and_then(|index| self.footer_buttons().nth(index));
        if let Some(button) = button
            .filter(gtk::Widget::is_sensitive)
            .or_else(|| self.footer_buttons().find(gtk::Widget::is_sensitive))
        {
            button.grab_focus();
        }
    }
}

impl ExtensionPanelCardsView {
    pub fn new(sink: IntentSink) -> Self {
        let floating = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(6)
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Center)
            .visible(false)
            .build();
        floating.add_css_class("minga-extension-panels");
        let dock_right = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(6)
            .halign(gtk::Align::End)
            .valign(gtk::Align::Fill)
            .vexpand(true)
            .visible(false)
            .build();
        dock_right.add_css_class("minga-extension-panels");
        let dock_bottom = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(6)
            .halign(gtk::Align::Fill)
            .valign(gtk::Align::End)
            .hexpand(true)
            .visible(false)
            .build();
        dock_bottom.add_css_class("minga-extension-panels");
        let fallback = Fallback::card(SurfaceKind::Extension);
        let fallback_widget = fallback.widget();
        fallback_widget.set_halign(gtk::Align::End);
        fallback_widget.set_valign(gtk::Align::Fill);

        Self {
            dock_bottom,
            dock_right,
            floating,
            fallback,
            sink,
            current_cards: RefCell::new(Vec::new()),
            current_roles: RefCell::new(RoleColors::default()),
            available_width: Cell::new(0),
            available_height: Cell::new(0),
        }
    }

    /// Mounts the grid first in the editor column so it can be sized beside the
    /// right dock without narrowing the coordinate space of the other overlays.
    pub(super) fn mount_editor_grid(&self, overlay: &gtk::Overlay, editor: &gtk::Widget) {
        overlay.add_overlay(editor);
        overlay.set_measure_overlay(editor, true);
        let editor = editor.downgrade();
        let right = self.dock_right.downgrade();
        overlay.connect_get_child_position(move |overlay, child| {
            if *child != editor.upgrade()? {
                return None;
            }
            let right = right.upgrade()?;
            Some(gtk::gdk::Rectangle::new(
                0,
                0,
                (overlay.width() - right_dock_width(&right)).max(0),
                overlay.height(),
            ))
        });
    }

    /// Mounts the cards without changing how the rest of the editor column is measured.
    pub fn mount_on_overlay(&self, overlay: &gtk::Overlay) {
        overlay.add_overlay(&self.dock_bottom);
        overlay.add_overlay(&self.dock_right);
        overlay.set_clip_overlay(&self.dock_right, true);
        overlay.add_overlay(&self.floating);
        overlay.add_overlay(&self.fallback.widget());

        let bottom = self.dock_bottom.downgrade();
        let right = self.dock_right.downgrade();
        overlay.connect_get_child_position(move |overlay, child| {
            let right = right.upgrade()?;
            if child != right.upcast_ref::<gtk::Widget>() {
                return None;
            }

            // The bottom dock spans the column. End the right dock above it so
            // the wider footer remains visible and its controls are still clickable.
            let width = overlay.width();
            let bottom_height = bottom.upgrade().map_or(0, |bottom| {
                bottom.measure(gtk::Orientation::Vertical, width).1
            });
            let right_width = right_dock_width(&right);
            Some(gtk::gdk::Rectangle::new(
                (width - right_width).max(0),
                0,
                right_width,
                (overlay.height() - bottom_height).max(0),
            ))
        });
    }

    pub(super) fn right_dock_width(&self) -> i32 {
        right_dock_width(&self.dock_right)
    }

    /// Returns the separate overlay widgets managed by this surface.
    pub fn overlay_widgets(&self) -> [gtk::Widget; 4] {
        [
            self.dock_bottom.clone().upcast(),
            self.dock_right.clone().upcast(),
            self.floating.clone().upcast(),
            self.fallback.widget(),
        ]
    }

    pub fn set_available_height(&self, height: i32) {
        self.available_height.set(height.max(0));
    }

    pub fn set_available_size(&self, width: i32, height: i32) {
        let width = width.max(0);
        self.available_height.set(height.max(0));
        if self.available_width.replace(width) != width {
            for mounted in self.current_cards.borrow().iter() {
                if mounted.card.placement == PopoverPlacement::DockRight {
                    let request = resolved_right_width(&mounted.card, width);
                    mounted.widget.set_width_request(request);
                    if let Some(scroller) = &mounted.body_scroller {
                        scroller.set_max_content_width(request);
                    }
                }
            }
        }
    }

    pub fn focus_stops(&self) -> Vec<(gtk::Widget, gtk::Widget)> {
        let current = self.current_cards.borrow();
        self.overlay_widgets()
            .iter()
            .flat_map(|dock| {
                current
                    .iter()
                    .filter(move |mounted| mounted.widget.parent().as_ref() == Some(dock))
            })
            .filter_map(|mounted| {
                let first = mounted.footer_buttons().find(gtk::Widget::is_sensitive)?;
                Some((mounted.widget.clone().upcast(), first))
            })
            .collect()
    }

    /// The current local card root, rather than an individual button within it.
    pub fn keyboard_focus(&self) -> Option<(u64, gtk::Widget)> {
        self.current_cards
            .borrow()
            .iter()
            .find(|mounted| mounted.card.offer != 0 && mounted.focused_widget().is_some())
            .map(|mounted| (mounted.card.offer, mounted.widget.clone().upcast()))
    }

    fn rebuild(&self, cards: Vec<GuiPopoverCard>, show_fallback: bool, theme_changed: bool) {
        let mut previous = self.current_cards.take();
        let focused_card = previous.iter().find_map(|mounted| {
            let focused = mounted.focused_widget()?;
            let index = mounted
                .footer_buttons()
                .position(|button| button == focused);
            Some((mounted.card.card_id, index))
        });

        let mut has_floating = false;
        let mut has_right = false;
        let mut has_bottom = false;
        let roles = self.current_roles.borrow();
        let mut dock_tails: [Option<gtk::Box>; 3] = Default::default();
        let mut mounted_cards = Vec::with_capacity(cards.len());
        for card in cards {
            let (dock, tail) = match card.placement {
                PopoverPlacement::DockBottom => {
                    has_bottom = true;
                    (&self.dock_bottom, &mut dock_tails[0])
                }
                PopoverPlacement::DockRight => {
                    has_right = true;
                    (&self.dock_right, &mut dock_tails[1])
                }
                _ => {
                    has_floating = true;
                    (&self.floating, &mut dock_tails[2])
                }
            };
            let mounted = if !theme_changed
                && let Some(index) = previous.iter().position(|mounted| mounted.card == card)
            {
                previous.remove(index)
            } else {
                let (widget, body_scroller, _) = build_card_parts(
                    &card,
                    &self.sink,
                    &roles,
                    self.available_width.get(),
                    self.available_height.get(),
                );
                dock.append(&widget);
                MountedExtensionCard {
                    card,
                    widget,
                    body_scroller,
                }
            };
            dock.reorder_child_after(&mounted.widget, tail.as_ref());
            *tail = Some(mounted.widget.clone());
            mounted_cards.push(mounted);
        }
        for mounted in previous {
            if let Some(parent) = mounted.widget.parent().and_downcast::<gtk::Box>() {
                parent.remove(&mounted.widget);
            }
        }
        drop(roles);
        self.floating.set_visible(has_floating);
        self.dock_right.set_visible(has_right);
        self.dock_bottom.set_visible(has_bottom);
        self.fallback.set_open(show_fallback);
        if let Some((card_id, control_index)) = focused_card
            && let Some(mounted) = mounted_cards
                .iter()
                .find(|mounted| mounted.card.card_id == card_id)
            && mounted.focused_widget().is_none()
        {
            mounted.restore_footer_focus(control_index);
        }
        *self.current_cards.borrow_mut() = mounted_cards;
    }
}

impl Surface for ExtensionPanelCardsView {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::Extension
    }

    fn widget(&self) -> gtk::Widget {
        self.dock_right.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        let roles = roles_from_model(model);
        let theme_changed = *self.current_roles.borrow() != roles;
        let cards: Vec<GuiPopoverCard> = model
            .chrome
            .popover_cards_for(PopoverCardSurface::ExtensionPanel)
            .filter(|c| c.visible())
            .map(|c| c.card.clone())
            .collect();
        let show_fallback = cards.is_empty() && model.chrome.is_open(SurfaceKind::Extension);
        // This bit is an input result, not a style. It must not rebuild the
        // responder whose Escape the frame settles.
        for mounted in self.current_cards.borrow_mut().iter_mut() {
            if let Some(card) = cards
                .iter()
                .find(|card| card.card_id == mounted.card.card_id)
            {
                mounted.card.focused = card.focused;
            }
        }
        if theme_changed
            || !cards.iter().eq(self
                .current_cards
                .borrow()
                .iter()
                .map(|mounted| &mounted.card))
            || self.fallback.widget().is_visible() != show_fallback
        {
            *self.current_roles.borrow_mut() = roles;
            self.rebuild(cards, show_fallback, theme_changed);
        }
    }
}

/// Builds a native GTK widget tree for one visible [`GuiPopoverCard`].
pub fn build_card_widget(
    card: &GuiPopoverCard,
    sink: &IntentSink,
    available_height: i32,
) -> gtk::Box {
    build_card_parts(card, sink, &RoleColors::default(), 0, available_height).0
}

fn build_card_parts(
    card: &GuiPopoverCard,
    sink: &IntentSink,
    roles: &RoleColors,
    available_width: i32,
    available_height: i32,
) -> (gtk::Box, Option<gtk::ScrolledWindow>, Option<gtk::Box>) {
    let container = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(6)
        .build();
    container.add_css_class("minga-popover-card");
    container.add_css_class(match card.surface_id {
        PopoverCardSurface::Hover => "minga-popover-hover",
        PopoverCardSurface::SignatureHelp => "minga-popover-signature",
        PopoverCardSurface::FloatPopup => "minga-popover-float",
        PopoverCardSurface::ExtensionPanel => "minga-popover-extension-panel",
    });
    container.add_css_class(match card.size_hint {
        PopoverSize::Compact => "minga-popover-compact",
        PopoverSize::Medium => "minga-popover-medium",
        PopoverSize::Large => "minga-popover-large",
    });
    let right_width = match card.placement {
        PopoverPlacement::DockBottom => {
            container.set_hexpand(true);
            container.set_halign(gtk::Align::Fill);
            None
        }
        PopoverPlacement::DockRight => {
            container.set_vexpand(true);
            let width = resolved_right_width(card, available_width);
            container.set_width_request(width);
            Some(width)
        }
        _ => None,
    };
    if card.flags & FLAG_NO_SHADOW != 0 {
        container.add_css_class("minga-popover-no-shadow");
    }
    if card.surface_id != PopoverCardSurface::ExtensionPanel && card.focused != 0 {
        container.add_css_class("minga-popover-focused");
    }
    if card.flags & FLAG_OCCLUDE_POINTER != 0 {
        container.set_can_target(true);
    }

    let title_text = display_bytes(&card.title);
    let subtitle_text = display_bytes(&card.subtitle);
    let badge_text = display_bytes(&card.badge);
    let has_close_action = card.actions.iter().any(|a| a.action_id == b"close");
    let show_dismiss = card.flags & FLAG_DISMISS_ON_OUTSIDE_CLICK != 0 && !has_close_action;

    if !title_text.is_empty() || !subtitle_text.is_empty() || !badge_text.is_empty() || show_dismiss
    {
        let header = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(8)
            .build();
        header.add_css_class("minga-popover-header");

        let titles = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(2)
            .hexpand(true)
            .build();
        if !title_text.is_empty() {
            let label = gtk::Label::new(Some(&title_text));
            label.set_halign(gtk::Align::Start);
            label.set_wrap(true);
            label.set_wrap_mode(gtk::pango::WrapMode::WordChar);
            label.add_css_class("minga-popover-title");
            titles.append(&label);
        }
        if !subtitle_text.is_empty() {
            let label = gtk::Label::new(Some(&subtitle_text));
            label.set_halign(gtk::Align::Start);
            label.set_wrap(true);
            label.set_wrap_mode(gtk::pango::WrapMode::WordChar);
            label.add_css_class("minga-popover-subtitle");
            titles.append(&label);
        }
        header.append(&titles);

        if !badge_text.is_empty() {
            let badge = gtk::Label::new(Some(&badge_text));
            badge.set_valign(gtk::Align::Center);
            badge.add_css_class("minga-popover-badge");
            header.append(&badge);
        }

        if show_dismiss {
            let close = super::popups::close_button("Close popup");
            let sink = sink.clone();
            let surface_id = card.surface_id.to_wire();
            let offer = card.offer;
            close.connect_clicked(move |_| {
                sink.action(GuiAction::SurfaceAction {
                    surface_id,
                    offer,
                    action_id: b"close".to_vec(),
                    row_id: 0,
                });
            });
            header.append(&close);
        }

        container.append(&header);
    }

    let (body_scroller, body_box) = if !card.blocks.is_empty() {
        let selectable = card.flags & FLAG_SELECTABLE_TEXT != 0;
        let selected_links = collect_selected_link_ids(&card.blocks);
        let body = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(4)
            .build();
        body.add_css_class("minga-popover-body");

        let ctx = BlockRenderCtx {
            surface_id: card.surface_id.to_wire(),
            offer: card.offer,
            selectable,
            selected_links: &selected_links,
            roles,
            sink,
        };
        for block in &card.blocks {
            let widget = build_block_widget(block, &ctx);
            body.append(&widget);
        }

        let max_w = right_width.unwrap_or_else(|| {
            if card.placement == PopoverPlacement::DockBottom && available_width > 0 {
                available_width
            } else {
                size_max_width(card.size_hint)
            }
        });
        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_width(true)
            .propagate_natural_height(true)
            .max_content_width(max_w)
            .child(&body)
            .build();
        let max_h = match card.placement {
            PopoverPlacement::DockRight if available_height > 0 => Some(available_height),
            PopoverPlacement::DockRight => None,
            _ => resolved_max_height(card.extent_kind, card.extent_value, available_height),
        };
        if let Some(max_h) = max_h {
            scroller.set_max_content_height(max_h);
        }
        container.append(&scroller);
        (Some(scroller), Some(body))
    } else {
        (None, None)
    };

    if !card.actions.is_empty() {
        let footer = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(8)
            .halign(gtk::Align::End)
            .build();
        footer.add_css_class("minga-popover-footer");
        for (index, action) in card.actions.iter().enumerate() {
            let declaration = card
                .payload_actions
                .iter()
                .find(|entry| usize::from(entry.action_index) == index);
            footer.append(&build_action_button(action, declaration, card, sink));
        }
        container.append(&footer);
    }

    if !title_text.is_empty() {
        container.update_property(&[gtk::accessible::Property::Label(&title_text)]);
    } else if card.surface_id == PopoverCardSurface::Hover {
        container.update_property(&[gtk::accessible::Property::Label("Hover details")]);
    }
    (container, body_scroller, body_box)
}

fn same_card_except_scroll(a: &GuiPopoverCard, b: &GuiPopoverCard) -> bool {
    let mut b_norm = b.clone();
    b_norm.scroll_offset = a.scroll_offset;
    a == &b_norm
}

fn apply_pending_scroll(
    scroller: &gtk::ScrolledWindow,
    body: &gtk::Box,
    pending: &Cell<Option<PendingScroll>>,
) {
    let Some(target) = pending.get() else {
        return;
    };
    let vadj = scroller.vadjustment();
    let lower = vadj.lower();
    let max_y = (vadj.upper() - vadj.page_size()).max(lower);
    match target {
        PendingScroll::Offset(0) => {
            pending.set(None);
            vadj.set_value(lower);
        }
        PendingScroll::Offset(idx) if max_y > lower => {
            let y = block_y_offset(body, idx).clamp(lower, max_y);
            pending.set(None);
            vadj.set_value(y);
        }
        PendingScroll::PreserveY(y) if max_y > lower => {
            pending.set(None);
            vadj.set_value(y.clamp(lower, max_y));
        }
        _ => {}
    }
}

fn block_y_offset(body: &gtk::Box, idx: u16) -> f64 {
    let mut current = body.first_child();
    let mut last = current.clone();
    let mut seen = 0u16;
    while let Some(child) = current {
        if seen == idx {
            return child
                .compute_bounds(body)
                .map(|bounds| f64::from(bounds.y()))
                .filter(|&y| y > 0.0 || idx == 0)
                .unwrap_or_else(|| f64::from(idx) * 20.0);
        }
        last = Some(child.clone());
        current = child.next_sibling();
        seen = seen.saturating_add(1);
    }
    last.and_then(|child| child.compute_bounds(body))
        .map(|bounds| f64::from(bounds.y()))
        .unwrap_or_else(|| f64::from(idx) * 20.0)
}

// The native requisition can exceed a card's nominal extent (e.g. a wide footer).
// Never read the dock's last allocation: that could already be constrained by the rails.
fn right_dock_width(dock: &gtk::Box) -> i32 {
    if dock.is_visible() {
        dock.measure(gtk::Orientation::Horizontal, -1).1
    } else {
        0
    }
}

fn resolved_right_width(card: &GuiPopoverCard, available_width: i32) -> i32 {
    match card.extent_kind {
        PopoverExtentKind::Percent if card.extent_value > 0 && available_width > 0 => {
            ((i64::from(available_width) * i64::from(card.extent_value)) / 100)
                .max(160)
                .min(i64::from(available_width)) as i32
        }
        _ => size_max_width(card.size_hint),
    }
}

fn size_max_width(size: PopoverSize) -> i32 {
    match size {
        PopoverSize::Compact => 360,
        PopoverSize::Medium => 480,
        PopoverSize::Large => 600,
    }
}

fn resolved_max_height(kind: PopoverExtentKind, value: u16, available_height: i32) -> Option<i32> {
    if value == 0 {
        return None;
    }
    match kind {
        PopoverExtentKind::Auto => None,
        PopoverExtentKind::Percent if available_height > 0 => Some(
            ((available_height as i64 * i64::from(value)) / 100)
                .clamp(48, i64::from(available_height)) as i32,
        ),
        PopoverExtentKind::Lines => Some((i32::from(value) * 18).clamp(48, 800)),
        _ => None,
    }
}

fn build_action_button(
    action: &PopoverAction,
    declaration: Option<&PopoverPayloadAction>,
    card: &GuiPopoverCard,
    sink: &IntentSink,
) -> gtk::Button {
    let content = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(4)
        .build();
    let label_text = display_bytes(&action.label);
    let label = gtk::Label::new(Some(&label_text));
    label.add_css_class("minga-popover-action-label");
    content.append(&label);

    let key_text = display_bytes(&action.key);
    if !key_text.is_empty() {
        let key = gtk::Label::new(Some(&key_text));
        key.add_css_class("minga-popover-action-key");
        key.add_css_class("monospace");
        content.append(&key);
    }

    let enabled = !action.action_id.is_empty();
    let button = gtk::Button::builder()
        .child(&content)
        .focus_on_click(false)
        .can_focus(card.surface_id == PopoverCardSurface::ExtensionPanel)
        .sensitive(enabled)
        .css_classes(["minga-popover-action", tone_class(action.tone)])
        .build();
    let accessible = display_bytes(&action.accessibility_label);
    let a11y_label = if accessible.is_empty() {
        label_text
    } else {
        accessible
    };
    button.update_property(&[gtk::accessible::Property::Label(&a11y_label)]);
    if enabled {
        button.set_cursor_from_name(Some("pointer"));
        let sink = sink.clone();
        let surface_id = card.surface_id.to_wire();
        let offer = card.offer;
        let action_id = action.action_id.clone();
        let captured = match declaration {
            Some(entry) => GuiAction::SurfaceActionPayload {
                surface_id,
                offer,
                action_id,
                row_id: entry.row_id,
                aux_id: entry.aux_id,
                payload: entry.payload.clone(),
            },
            None => GuiAction::SurfaceAction {
                surface_id,
                offer,
                action_id,
                row_id: 0,
            },
        };
        button.connect_clicked(move |_| {
            sink.action(captured.clone());
        });
    }
    button
}

fn collect_selected_link_ids(blocks: &[PopoverBlock]) -> Vec<u64> {
    let mut ids = Vec::new();
    for block in blocks {
        for span in &block.spans {
            if span.link_id > 0
                && span.flags & SPAN_SELECTED_LINK != 0
                && !ids.contains(&span.link_id)
            {
                ids.push(span.link_id);
            }
        }
    }
    ids
}

fn build_block_widget(block: &PopoverBlock, ctx: &BlockRenderCtx<'_>) -> gtk::Widget {
    let row = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(2)
        .build();
    row.add_css_class("minga-popover-block");
    row.add_css_class(tone_class(block.tone));
    if block.flags & BLOCK_SELECTED != 0 {
        row.add_css_class("minga-popover-block-selected");
    }
    if block.flags & BLOCK_COMPACT_HIDE != 0 {
        row.add_css_class("minga-popover-block-compact-hide");
    }

    match block.kind {
        PopoverBlockKind::Rule => {
            let sep = gtk::Separator::new(gtk::Orientation::Horizontal);
            sep.add_css_class("minga-popover-rule");
            row.append(&sep);
        }
        PopoverBlockKind::CodeHeader => {
            let lang = gtk::Label::new(Some(&display_bytes(&block.label)));
            lang.set_halign(gtk::Align::Start);
            lang.add_css_class("minga-popover-code-header");
            lang.add_css_class("monospace");
            row.append(&lang);
        }
        PopoverBlockKind::Code => {
            row.add_css_class("minga-popover-code");
            row.append(&inline_content(block, true, ctx));
        }
        PopoverBlockKind::Heading => {
            let level = block.level.clamp(1, 6);
            row.add_css_class(&format!("minga-popover-heading-{level}"));
            row.append(&inline_content(block, false, ctx));
        }
        PopoverBlockKind::Blockquote => {
            row.add_css_class("minga-popover-blockquote");
            row.append(&inline_content(block, false, ctx));
        }
        PopoverBlockKind::ListItem => {
            let item = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(6)
                .build();
            let marker = display_bytes(&block.label);
            let bullet = gtk::Label::new(Some(if marker.is_empty() { "•" } else { &marker }));
            bullet.set_valign(gtk::Align::Start);
            item.append(&bullet);
            let content = inline_content(block, false, ctx);
            content.set_hexpand(true);
            item.append(&content);
            row.append(&item);
        }
        PopoverBlockKind::KeyValue => {
            let pair = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(8)
                .build();
            pair.add_css_class("minga-popover-key-value");
            let key = gtk::Label::new(Some(&display_bytes(&block.label)));
            key.set_halign(gtk::Align::Start);
            key.add_css_class("minga-muted");
            pair.append(&key);
            let val = inline_content(block, false, ctx);
            val.set_hexpand(true);
            val.set_halign(gtk::Align::End);
            pair.append(&val);
            row.append(&pair);
        }
        PopoverBlockKind::TableHeader | PopoverBlockKind::TableRow => {
            let tr = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(8)
                .homogeneous(true)
                .build();
            tr.add_css_class(if block.kind == PopoverBlockKind::TableHeader {
                "minga-popover-table-header"
            } else {
                "minga-popover-table-row"
            });
            for cell in &block.cells {
                let label = gtk::Label::new(Some(&display_bytes(&cell.text)));
                label.set_halign(gtk::Align::Start);
                label.set_selectable(ctx.selectable);
                tr.append(&label);
            }
            row.append(&tr);
        }
        PopoverBlockKind::Progress => {
            let header = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(8)
                .build();
            let caption = gtk::Label::new(Some(&display_bytes(&block.label)));
            caption.set_halign(gtk::Align::Start);
            caption.set_hexpand(true);
            header.append(&caption);
            let value_label = gtk::Label::new(Some(&display_bytes(&block.text)));
            value_label.add_css_class("minga-muted");
            header.append(&value_label);
            row.append(&header);

            let bar = gtk::ProgressBar::new();
            bar.add_css_class("minga-popover-progress");
            let fraction = f64::from(block.value.min(10_000)) / 10_000.0;
            bar.set_fraction(fraction);
            row.append(&bar);
        }
        PopoverBlockKind::TreeRow => {
            let tree = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(4)
                .margin_start(i32::from(block.level) * 16)
                .build();
            tree.add_css_class("minga-popover-tree-row");
            if block.flags & BLOCK_EXPANDABLE != 0 {
                let chevron = if block.flags & BLOCK_EXPANDED != 0 {
                    "▾"
                } else {
                    "▸"
                };
                tree.append(&gtk::Label::new(Some(chevron)));
            }
            let text = if !block.label.is_empty() {
                display_bytes(&block.label)
            } else {
                display_bytes(&block.text)
            };
            let label = gtk::Label::new(Some(&text));
            label.set_halign(gtk::Align::Start);
            tree.append(&label);
            row.append(&tree);
        }
        PopoverBlockKind::Empty => {
            row.add_css_class("minga-popover-empty");
            let heading = display_bytes(&block.label);
            if !heading.is_empty() {
                let label = gtk::Label::new(Some(&heading));
                label.add_css_class("minga-bold");
                row.append(&label);
            }
            let body = display_bytes(&block.text);
            if !body.is_empty() {
                let label = gtk::Label::new(Some(&body));
                label.add_css_class("minga-muted");
                row.append(&label);
            }
        }
        PopoverBlockKind::Paragraph => {
            row.append(&inline_content(block, false, ctx));
        }
    }

    row.upcast()
}

fn inline_content(block: &PopoverBlock, force_mono: bool, ctx: &BlockRenderCtx<'_>) -> gtk::Widget {
    if block.spans.is_empty() {
        let label = gtk::Label::new(Some(&display_bytes(&block.text)));
        label.set_xalign(0.0);
        label.set_halign(gtk::Align::Start);
        label.set_wrap(true);
        label.set_wrap_mode(gtk::pango::WrapMode::WordChar);
        label.set_selectable(ctx.selectable);
        if force_mono {
            label.add_css_class("monospace");
        }
        return label.upcast();
    }

    let mut markup = String::new();
    let mut has_links = false;
    for span in &block.spans {
        let text = display_bytes(&span.text);
        if text.is_empty() {
            continue;
        }
        let is_selected = span.link_id > 0
            && (ctx.selected_links.contains(&span.link_id) || span.flags & SPAN_SELECTED_LINK != 0);
        let escaped = glib::markup_escape_text(&text);
        let mut open = String::from("<span");
        if span.flags & SPAN_BOLD != 0 || is_selected {
            open.push_str(" weight=\"bold\"");
        }
        if span.flags & SPAN_ITALIC != 0 {
            open.push_str(" style=\"italic\"");
        }
        if force_mono || span.flags & SPAN_MONOSPACE != 0 {
            open.push_str(" font_family=\"monospace\"");
        }
        if is_selected {
            open.push_str(" underline=\"double\"");
        } else if span.flags & SPAN_UNDERLINE != 0 || span.link_id > 0 {
            open.push_str(" underline=\"single\"");
        }
        if let Some(role) = tone_role(span.tone) {
            let _ = write!(open, " foreground=\"{}\"", ctx.roles.get(role).to_hex());
        }
        open.push('>');
        let chunk = format!("{open}{escaped}</span>");
        if span.link_id > 0 {
            has_links = true;
            let _ = write!(
                markup,
                "<a href=\"{POPOVER_LINK_PREFIX}{}\">{chunk}</a>",
                span.link_id
            );
        } else {
            markup.push_str(&chunk);
        }
    }

    if markup.is_empty() {
        let label = gtk::Label::new(Some(&display_bytes(&block.text)));
        label.set_xalign(0.0);
        label.set_halign(gtk::Align::Start);
        label.set_wrap(true);
        label.set_wrap_mode(gtk::pango::WrapMode::WordChar);
        label.set_selectable(ctx.selectable);
        if force_mono {
            label.add_css_class("monospace");
        }
        return label.upcast();
    }

    let label = gtk::Label::builder()
        .xalign(0.0)
        .halign(gtk::Align::Start)
        .wrap(true)
        .wrap_mode(gtk::pango::WrapMode::WordChar)
        .selectable(ctx.selectable)
        .build();
    label.add_css_class("minga-popover-spans");
    if force_mono {
        label.add_css_class("monospace");
    }
    label.set_markup(&markup);

    if has_links {
        let sink = ctx.sink.clone();
        let surface_id = ctx.surface_id;
        let offer = ctx.offer;
        label.connect_activate_link(move |_, uri| {
            if let Some(link_id) = uri
                .strip_prefix(POPOVER_LINK_PREFIX)
                .and_then(|s| s.parse::<u64>().ok())
                .filter(|&id| id > 0)
            {
                sink.action(GuiAction::SurfaceAction {
                    surface_id,
                    offer,
                    action_id: b"link".to_vec(),
                    row_id: link_id,
                });
            }
            glib::Propagation::Stop
        });
    }

    label.upcast()
}

fn display_bytes(bytes: &[u8]) -> String {
    String::from_utf8_lossy(bytes).into_owned()
}

fn clear_children(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}
