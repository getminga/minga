//! The editor's completion window. The BEAM owns candidate order and selection; GTK shows the committed window without taking editor focus.

use std::cell::{Cell, RefCell};
use std::fmt::Write;
use std::rc::Rc;
use std::sync::Arc;

use gtk::prelude::*;
use gtk::{gdk, glib, pango};
use gtk4 as gtk;
use minga_frontend_core::CompletionChrome;
use minga_wire::generated::{enums::CompletionKind, messages::CompletionItem};
use minga_wire::hand::rich_lines::{Line, SegmentStyle};
use minga_wire::outbound::{GuiAction, SemanticActivation};

use super::super::IntentSink;
use super::super::popover_card::AnchorMetrics;
use crate::editor::columns::checked_text;
use crate::style::metrics::spacing;

const POPUP_WIDTH: i32 = 340;
const DOC_HEIGHT: i32 = 160;
const CARET_GAP: i32 = 2;

type AnchorProvider = Box<dyn Fn() -> AnchorMetrics>;

pub(super) struct EditorCompletion {
    root: gtk::Box,
    rows: gtk::Box,
    scroll: gtk::ScrolledWindow,
    docs: gtk::Label,
    doc_pane: gtk::Box,
    current: RefCell<Option<Arc<CompletionChrome>>>,
    row_offer: RefCell<Option<Rc<()>>>,
    selected: Rc<Cell<Option<usize>>>,
    anchor_provider: RefCell<Option<AnchorProvider>>,
    sink: IntentSink,
}

impl EditorCompletion {
    pub(super) fn new(sink: IntentSink) -> Self {
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .css_classes(["minga-completion-popup"])
            .accessible_role(gtk::AccessibleRole::Group)
            .visible(false)
            .build();
        root.update_property(&[gtk::accessible::Property::Label("Completion choices")]);
        let rows = gtk::Box::new(gtk::Orientation::Vertical, 0);
        let scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_height(true)
            .focusable(false)
            .vexpand(true)
            .child(&rows)
            .build();
        let selected = Rc::new(Cell::new(None));
        scroll.vadjustment().connect_changed({
            let rows = rows.downgrade();
            let selected = Rc::clone(&selected);
            move |adjustment| {
                if let Some(rows) = rows.upgrade() {
                    reveal_selected(&rows, selected.get(), adjustment);
                }
            }
        });
        root.append(&scroll);

        let docs = gtk::Label::builder()
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .xalign(0.0)
            .margin_start(spacing::LG as i32)
            .margin_end(spacing::LG as i32)
            .margin_top(spacing::MD as i32)
            .margin_bottom(spacing::MD as i32)
            .build();
        let doc_scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_height(true)
            .max_content_height(DOC_HEIGHT)
            .focusable(false)
            .child(&docs)
            .build();
        let doc_pane = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .visible(false)
            .build();
        doc_pane.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        doc_pane.append(&doc_scroll);
        root.append(&doc_pane);

        Self {
            root,
            rows,
            scroll,
            docs,
            doc_pane,
            current: RefCell::new(None),
            row_offer: RefCell::new(None),
            selected,
            anchor_provider: RefCell::new(None),
            sink,
        }
    }

    pub(super) fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    pub(super) fn set_anchor_provider(&self, provider: impl Fn() -> AnchorMetrics + 'static) {
        *self.anchor_provider.borrow_mut() = Some(Box::new(provider));
    }

    pub(super) fn position(&self, width: i32, height: i32) -> Option<gdk::Rectangle> {
        let current = self.current.borrow();
        let completion = &current.as_ref()?.completion;
        if width <= 0 || height <= 0 {
            return None;
        }
        let metrics = self
            .anchor_provider
            .borrow()
            .as_ref()
            .map_or_else(AnchorMetrics::default, |provider| provider());
        let (anchor_x, anchor_y, caret_height) = if let Some(caret) = metrics.caret {
            (caret.x(), caret.y(), caret.height())
        } else {
            let pitch = metrics.cell_height.max(1.0);
            (
                (metrics.origin_x + f64::from(completion.cursor_col) * metrics.cell_width) as i32,
                (metrics.origin_y + f64::from(completion.cursor_row) * pitch) as i32,
                pitch.ceil() as i32,
            )
        };
        let above = (anchor_y - CARET_GAP).clamp(0, height);
        let below = (anchor_y + caret_height + CARET_GAP).clamp(0, height);
        let popup_width = width.min(POPUP_WIDTH);
        let (_, natural_height, _, _) = self.root.measure(gtk::Orientation::Vertical, popup_width);
        let y_space = height - below;
        let (y, popup_height) = if natural_height <= y_space || y_space >= above {
            (below, natural_height.min(y_space))
        } else {
            let popup_height = natural_height.min(above);
            (above - popup_height, popup_height)
        };
        Some(gdk::Rectangle::new(
            anchor_x.clamp(0, width - popup_width),
            y,
            popup_width,
            popup_height,
        ))
    }

    pub(super) fn present(&self, next: Option<Arc<CompletionChrome>>) {
        let next = next.filter(|next| !next.completion.items.is_empty());
        let mut current = self.current.borrow_mut();
        match (current.as_ref(), next.as_ref()) {
            (Some(old), Some(next)) if Arc::ptr_eq(old, next) => return,
            (None, None) => return,
            _ => {}
        }
        let Some(next) = next else {
            self.clear_rows();
            self.doc_pane.set_visible(false);
            self.root.set_visible(false);
            *current = None;
            return;
        };
        let completion = &next.completion;
        let rebuild = current.as_ref().is_none_or(|old| {
            let old = &old.completion;
            old.generation != completion.generation
                || old.cursor_row != completion.cursor_row
                || old.cursor_col != completion.cursor_col
                || old.items != completion.items
        });
        if rebuild {
            self.clear_rows();
            let offer = Rc::new(());
            for item in &completion.items {
                let row = candidate_row(item);
                let token = Rc::downgrade(&offer);
                let sink = self.sink.clone();
                let generation = completion.generation;
                let id = item.id.clone();
                row.connect_clicked(move |_| {
                    // A queued release or accessibility action cannot activate a removed row.
                    if token.upgrade().is_some() {
                        sink.action(GuiAction::SemanticItemActivate {
                            activation: SemanticActivation::CompletionAccept,
                            generation,
                            item_id: id.clone(),
                        });
                    }
                });
                self.rows.append(&row);
            }
            *self.row_offer.borrow_mut() = Some(offer);
        }
        let selected = if completion.selected_item_id.is_empty() {
            let index = usize::from(completion.selected_offset);
            (index < completion.items.len()).then_some(index)
        } else {
            completion
                .items
                .iter()
                .position(|item| item.id == completion.selected_item_id)
        };
        let previous = self.selected.replace(selected);
        if previous != selected {
            set_selected(&self.rows, previous, false);
            set_selected(&self.rows, selected, true);
            reveal_selected(&self.rows, selected, &self.scroll.vadjustment());
        }
        if rebuild && selected.is_some() {
            self.reveal_after_layout();
        }
        if current
            .as_ref()
            .is_none_or(|old| old.documentation != next.documentation)
        {
            if next.documentation.is_empty() {
                self.doc_pane.set_visible(false);
            } else {
                self.docs
                    .set_markup(&documentation_markup(&next.documentation));
                self.doc_pane.set_visible(true);
            }
        }
        *current = Some(next);
        self.root.set_visible(true);
        self.root.queue_resize();
    }

    fn reveal_after_layout(&self) {
        let rows = self.rows.downgrade();
        let scroll = self.scroll.downgrade();
        let selected = Rc::clone(&self.selected);
        let allocated = Cell::new(false);
        self.root.add_tick_callback(move |_, _| {
            // Allocation follows the first tick. Equal-height replacements need
            // this retry even when the scroll adjustment never changes bounds.
            if !allocated.replace(true) {
                return glib::ControlFlow::Continue;
            }
            if let (Some(rows), Some(scroll)) = (rows.upgrade(), scroll.upgrade()) {
                reveal_selected(&rows, selected.get(), &scroll.vadjustment());
            }
            glib::ControlFlow::Break
        });
    }

    fn clear_rows(&self) {
        self.row_offer.borrow_mut().take();
        self.selected.set(None);
        while let Some(row) = self.rows.first_child() {
            self.rows.remove(&row);
        }
    }
}

fn row_at(rows: &gtk::Box, index: Option<usize>) -> Option<gtk::Widget> {
    let mut row = rows.first_child()?;
    for _ in 0..index? {
        row = row.next_sibling()?;
    }
    Some(row)
}

fn set_selected(rows: &gtk::Box, index: Option<usize>, selected: bool) {
    if let Some(row) = row_at(rows, index) {
        if selected {
            row.add_css_class("minga-completion-selected");
        } else {
            row.remove_css_class("minga-completion-selected");
        }
        row.update_state(&[gtk::accessible::State::Selected(Some(selected))]);
    }
}

fn reveal_selected(rows: &gtk::Box, index: Option<usize>, adjustment: &gtk::Adjustment) {
    if let Some(bounds) = row_at(rows, index).and_then(|row| row.compute_bounds(rows)) {
        adjustment.clamp_page(
            f64::from(bounds.y()),
            f64::from(bounds.y() + bounds.height()),
        );
    }
}

fn candidate_row(item: &CompletionItem) -> gtk::Button {
    let (symbol, kind) = match item.kind {
        CompletionKind::Function => ("ƒ", "Function"),
        CompletionKind::Method => ("m", "Method"),
        CompletionKind::Variable => ("v", "Variable"),
        CompletionKind::Field => ("f", "Field"),
        CompletionKind::Module => ("M", "Module"),
        CompletionKind::Keyword => ("k", "Keyword"),
        CompletionKind::Snippet => ("s", "Snippet"),
        CompletionKind::Constant => ("c", "Constant"),
        CompletionKind::Struct => ("S", "Struct"),
        CompletionKind::Enum => ("E", "Enum"),
        CompletionKind::Unknown => ("·", "Completion"),
    };
    let content = gtk::Box::new(gtk::Orientation::Horizontal, spacing::SM as i32);
    content.append(
        &gtk::Label::builder()
            .label(symbol)
            .width_chars(2)
            .css_classes(["monospace", "minga-completion-tag"])
            .build(),
    );
    let name = checked_text(&item.label);
    let label = gtk::Label::builder()
        .label(name.as_ref())
        .css_classes(["monospace"])
        .ellipsize(pango::EllipsizeMode::End)
        .hexpand(true)
        .xalign(0.0)
        .build();
    if !item.match_ranges.is_empty() {
        let attrs = pango::AttrList::new();
        for (index, (byte, scalar)) in name.char_indices().enumerate() {
            if item.match_ranges.iter().any(|range| {
                let start = usize::from(range.start);
                (start..start + usize::from(range.length)).contains(&index)
            }) {
                let mut attr = pango::AttrInt::new_weight(pango::Weight::Bold);
                attr.set_start_index(byte as u32);
                attr.set_end_index((byte + scalar.len_utf8()) as u32);
                attrs.insert(attr);
            }
        }
        label.set_attributes(Some(&attrs));
    }
    content.append(&label);
    let detail = checked_text(&item.detail);
    if !detail.is_empty() {
        content.append(
            &gtk::Label::builder()
                .label(detail.as_ref())
                .css_classes(["minga-completion-detail"])
                .ellipsize(pango::EllipsizeMode::End)
                .max_width_chars(22)
                .build(),
        );
    }
    let button = gtk::Button::builder()
        .child(&content)
        .css_classes(["minga-completion-row"])
        .focus_on_click(false)
        .focusable(false)
        .build();
    button.set_cursor_from_name(Some("pointer"));
    button.update_property(&[
        gtk::accessible::Property::Label(&name),
        gtk::accessible::Property::Description(&format!("{kind} {detail}")),
    ]);
    button
}

fn documentation_markup(lines: &[Line]) -> String {
    let mut markup = String::new();
    for (index, line) in lines.iter().enumerate() {
        if index > 0 {
            markup.push('\n');
        }
        for segment in &line.segments {
            let text = glib::markup_escape_text(&checked_text(&segment.text));
            match segment.style {
                SegmentStyle::Bold
                | SegmentStyle::Header1
                | SegmentStyle::Header2
                | SegmentStyle::Header3 => {
                    let _ = write!(markup, "<b>{text}</b>");
                }
                SegmentStyle::Italic | SegmentStyle::Blockquote => {
                    let _ = write!(markup, "<i>{text}</i>");
                }
                SegmentStyle::BoldItalic => {
                    let _ = write!(markup, "<b><i>{text}</i></b>");
                }
                SegmentStyle::Code
                | SegmentStyle::CodeBlock
                | SegmentStyle::CodeContent
                | SegmentStyle::Syntax { .. } => {
                    let _ = write!(markup, "<tt>{text}</tt>");
                }
                SegmentStyle::Link { .. } => {
                    let _ = write!(markup, "<u>{text}</u>");
                }
                _ => markup.push_str(&text),
            }
        }
    }
    markup
}
