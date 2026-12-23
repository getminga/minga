//! Shared native GTK4 popover card surface (`gui_popover_card`, `0xBC`) for hover, signature help, float popups, and extension panels.

use std::cell::{Cell, RefCell};
use std::rc::Rc;

use gtk::prelude::*;
use gtk4 as gtk;
use minga_frontend_core::PopoverCardChrome;
use minga_wire::generated::enums::{
    PopoverBlockKind, PopoverCardSurface, PopoverExtentKind, PopoverPlacement, PopoverSize,
    PopoverTone,
};
use minga_wire::generated::messages::{GuiPopoverCard, PopoverAction, PopoverBlock, PopoverSpan};
use minga_wire::outbound::GuiAction;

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

/// Optional editor geometry hook so anchored popover cards follow `(anchor_row, anchor_col)`.
#[derive(Clone, Copy, Debug, Default)]
pub struct AnchorMetrics {
    pub cell_width: f64,
    pub cell_height: f64,
    pub origin_x: f64,
    pub origin_y: f64,
}

type AnchorProvider = Rc<dyn Fn() -> AnchorMetrics>;

/// Singleton popover card surface bound to one `PopoverCardSurface` (`Hover`, `SignatureHelp`, or `FloatPopup`).
pub struct PopoverCardSurfaceView {
    kind: SurfaceKind,
    surface: PopoverCardSurface,
    root: gtk::Box,
    card_slot: gtk::Box,
    sink: IntentSink,
    current_card: RefCell<Option<GuiPopoverCard>>,
    anchor_provider: RefCell<Option<AnchorProvider>>,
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
            anchor_provider: RefCell::new(None),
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
        clear_children(&self.card_slot);
        match chrome.filter(|c| c.visible()) {
            None => {
                *self.current_card.borrow_mut() = None;
                self.root.set_visible(false);
            }
            Some(held) => {
                let card = &held.card;
                *self.current_card.borrow_mut() = Some(card.clone());
                let widget = build_card_widget(card, &self.sink, self.available_height.get());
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
        let held = model.chrome.popover_card(self.surface, 0);
        if held.map(|c| &c.card) != self.current_card.borrow().as_ref() {
            self.apply_card(held);
        }
    }
}

/// Multi-instance extension panel surface rendering all visible `ExtensionPanel` popover cards (and keeping a fallback if only a legacy overlay is open).
pub struct ExtensionPanelCardsView {
    root: gtk::Box,
    dock_bottom: gtk::Box,
    dock_right: gtk::Box,
    floating: gtk::Box,
    fallback: Fallback,
    sink: IntentSink,
    current_cards: RefCell<Vec<GuiPopoverCard>>,
    available_height: Cell<i32>,
}

impl ExtensionPanelCardsView {
    pub fn new(sink: IntentSink) -> Self {
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(6)
            .visible(false)
            .build();
        root.add_css_class("minga-extension-panels");
        let floating = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(6)
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Center)
            .build();
        let dock_right = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(6)
            .halign(gtk::Align::End)
            .valign(gtk::Align::Fill)
            .build();
        let dock_bottom = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(6)
            .halign(gtk::Align::Fill)
            .valign(gtk::Align::End)
            .build();
        let fallback = Fallback::card(SurfaceKind::Extension);
        root.append(&floating);
        root.append(&dock_right);
        root.append(&dock_bottom);
        root.append(&fallback.widget());

        Self {
            root,
            dock_bottom,
            dock_right,
            floating,
            fallback,
            sink,
            current_cards: RefCell::new(Vec::new()),
            available_height: Cell::new(0),
        }
    }

    pub fn set_available_height(&self, height: i32) {
        self.available_height.set(height.max(0));
    }

    fn rebuild(&self, cards: Vec<GuiPopoverCard>, show_fallback: bool) {
        clear_children(&self.floating);
        clear_children(&self.dock_right);
        clear_children(&self.dock_bottom);

        let mut has_floating = false;
        let mut has_right = false;
        let mut has_bottom = false;
        for card in &cards {
            let widget = build_card_widget(card, &self.sink, self.available_height.get());
            match card.placement {
                PopoverPlacement::DockBottom => {
                    self.dock_bottom.append(&widget);
                    has_bottom = true;
                }
                PopoverPlacement::DockRight => {
                    self.dock_right.append(&widget);
                    has_right = true;
                }
                _ => {
                    self.floating.append(&widget);
                    has_floating = true;
                }
            }
        }
        self.floating.set_visible(has_floating);
        self.dock_right.set_visible(has_right);
        self.dock_bottom.set_visible(has_bottom);
        self.fallback.set_open(show_fallback);
        self.root
            .set_visible(has_floating || has_right || has_bottom || show_fallback);
        *self.current_cards.borrow_mut() = cards;
    }
}

impl Surface for ExtensionPanelCardsView {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::Extension
    }

    fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        let cards: Vec<GuiPopoverCard> = model
            .chrome
            .popover_cards_for(PopoverCardSurface::ExtensionPanel)
            .filter(|c| c.visible())
            .map(|c| c.card.clone())
            .collect();
        let show_fallback = cards.is_empty() && model.chrome.is_open(SurfaceKind::Extension);
        if cards != *self.current_cards.borrow()
            || self.fallback.widget().is_visible() != show_fallback
        {
            self.rebuild(cards, show_fallback);
        }
    }
}

/// Builds a native GTK widget tree for one visible [`GuiPopoverCard`].
pub fn build_card_widget(
    card: &GuiPopoverCard,
    sink: &IntentSink,
    available_height: i32,
) -> gtk::Box {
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
    if card.flags & FLAG_NO_SHADOW != 0 {
        container.add_css_class("minga-popover-no-shadow");
    }
    if card.focused != 0 {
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
            label.add_css_class("minga-popover-title");
            titles.append(&label);
        }
        if !subtitle_text.is_empty() {
            let label = gtk::Label::new(Some(&subtitle_text));
            label.set_halign(gtk::Align::Start);
            label.set_wrap(true);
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

    if !card.blocks.is_empty() {
        let selectable = card.flags & FLAG_SELECTABLE_TEXT != 0;
        let selected_links = collect_selected_link_ids(&card.blocks);
        let body = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(4)
            .build();
        body.add_css_class("minga-popover-body");

        for block in &card.blocks {
            let widget = build_block_widget(
                block,
                card.surface_id.to_wire(),
                card.offer,
                selectable,
                &selected_links,
                sink,
            );
            body.append(&widget);
        }

        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_width(true)
            .propagate_natural_height(true)
            .max_content_width(size_max_width(card.size_hint))
            .child(&body)
            .build();
        if let Some(max_h) =
            resolved_max_height(card.extent_kind, card.extent_value, available_height)
        {
            scroller.set_max_content_height(max_h);
        }
        container.append(&scroller);
    }

    if !card.actions.is_empty() {
        let footer = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(8)
            .halign(gtk::Align::End)
            .build();
        footer.add_css_class("minga-popover-footer");
        for action in &card.actions {
            footer.append(&build_action_button(
                action,
                card.surface_id.to_wire(),
                card.offer,
                sink,
            ));
        }
        container.append(&footer);
    }

    if !title_text.is_empty() {
        container.update_property(&[gtk::accessible::Property::Label(&title_text)]);
    } else if card.surface_id == PopoverCardSurface::Hover {
        container.update_property(&[gtk::accessible::Property::Label("Hover details")]);
    }
    container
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
    surface_id: u8,
    offer: u64,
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

    let button = gtk::Button::builder()
        .child(&content)
        .focus_on_click(false)
        .can_focus(false)
        .css_classes(["minga-popover-action", tone_class(action.tone)])
        .build();
    button.set_cursor_from_name(Some("pointer"));
    let accessible = display_bytes(&action.accessibility_label);
    let a11y_label = if accessible.is_empty() {
        label_text
    } else {
        accessible
    };
    button.update_property(&[gtk::accessible::Property::Label(&a11y_label)]);
    let sink = sink.clone();
    let action_id = action.action_id.clone();
    button.connect_clicked(move |_| {
        sink.action(GuiAction::SurfaceAction {
            surface_id,
            offer,
            action_id: action_id.clone(),
            row_id: 0,
        });
    });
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

fn build_block_widget(
    block: &PopoverBlock,
    surface_id: u8,
    offer: u64,
    selectable: bool,
    selected_links: &[u64],
    sink: &IntentSink,
) -> gtk::Widget {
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
            row.append(&inline_content(
                block,
                surface_id,
                offer,
                selectable,
                true,
                selected_links,
                sink,
            ));
        }
        PopoverBlockKind::Heading => {
            let level = block.level.clamp(1, 6);
            row.add_css_class(&format!("minga-popover-heading-{level}"));
            row.append(&inline_content(
                block,
                surface_id,
                offer,
                selectable,
                false,
                selected_links,
                sink,
            ));
        }
        PopoverBlockKind::Blockquote => {
            row.add_css_class("minga-popover-blockquote");
            row.append(&inline_content(
                block,
                surface_id,
                offer,
                selectable,
                false,
                selected_links,
                sink,
            ));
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
            let content = inline_content(
                block,
                surface_id,
                offer,
                selectable,
                false,
                selected_links,
                sink,
            );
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
            let val = inline_content(
                block,
                surface_id,
                offer,
                selectable,
                false,
                selected_links,
                sink,
            );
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
                label.set_selectable(selectable);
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
            row.append(&inline_content(
                block,
                surface_id,
                offer,
                selectable,
                false,
                selected_links,
                sink,
            ));
        }
    }

    row.upcast()
}

fn inline_content(
    block: &PopoverBlock,
    surface_id: u8,
    offer: u64,
    selectable: bool,
    force_mono: bool,
    selected_links: &[u64],
    sink: &IntentSink,
) -> gtk::Widget {
    if block.spans.is_empty() {
        let label = gtk::Label::new(Some(&display_bytes(&block.text)));
        label.set_halign(gtk::Align::Start);
        label.set_wrap(true);
        label.set_selectable(selectable);
        if force_mono {
            label.add_css_class("monospace");
        }
        return label.upcast();
    }

    let line = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(0)
        .build();
    line.add_css_class("minga-popover-spans");
    for span in &block.spans {
        line.append(&build_span_widget(
            span,
            surface_id,
            offer,
            selectable,
            force_mono,
            selected_links.contains(&span.link_id) && span.link_id > 0,
            sink,
        ));
    }
    line.upcast()
}

fn build_span_widget(
    span: &PopoverSpan,
    surface_id: u8,
    offer: u64,
    selectable: bool,
    force_mono: bool,
    is_selected_link: bool,
    sink: &IntentSink,
) -> gtk::Widget {
    let text = display_bytes(&span.text);
    if span.link_id > 0 {
        let button = gtk::Button::builder()
            .label(&text)
            .focus_on_click(false)
            .can_focus(false)
            .css_classes(["minga-popover-link", tone_class(span.tone)])
            .build();
        if is_selected_link || span.flags & SPAN_SELECTED_LINK != 0 {
            button.add_css_class("minga-popover-link-selected");
        }
        if span.flags & SPAN_BOLD != 0 {
            button.add_css_class("minga-bold");
        }
        if span.flags & SPAN_ITALIC != 0 {
            button.add_css_class("minga-italic");
        }
        if force_mono || span.flags & SPAN_MONOSPACE != 0 {
            button.add_css_class("monospace");
        }
        button.set_cursor_from_name(Some("pointer"));
        let sink = sink.clone();
        let link_id = span.link_id;
        button.connect_clicked(move |_| {
            sink.action(GuiAction::SurfaceAction {
                surface_id,
                offer,
                action_id: b"link".to_vec(),
                row_id: link_id,
            });
        });
        return button.upcast();
    }

    let label = gtk::Label::new(Some(&text));
    label.set_halign(gtk::Align::Start);
    label.set_selectable(selectable);
    label.add_css_class(tone_class(span.tone));
    if span.flags & SPAN_BOLD != 0 {
        label.add_css_class("minga-bold");
    }
    if span.flags & SPAN_ITALIC != 0 {
        label.add_css_class("minga-italic");
    }
    if force_mono || span.flags & SPAN_MONOSPACE != 0 {
        label.add_css_class("monospace");
    }
    if span.flags & SPAN_UNDERLINE != 0 {
        label.add_css_class("minga-underline");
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
