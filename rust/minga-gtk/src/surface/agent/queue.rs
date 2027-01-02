//! Conversation queue (`gui_agent_queue`, 0xAE; `#5583` Dashed Outbox Strips; `AgentQueueView.swift`, `docs/design/anatomy.md` "Conversation queue").
//!
//! Mounted inside `AgentChatSurface::queue_slot()` directly above the question card and composer, aligned to the shared `16 px` horizontal rail with no heavy outer container box.

use std::cell::{Cell, RefCell};
use std::f64::consts::TAU;
use std::rc::Rc;

use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk::{cairo, glib, pango};
use gtk4 as gtk;
use minga_model::design_tokens::{ColorRole, SpineState};
use minga_wire::generated::enums::AgentQueueAction as WireQueueAction;
use minga_wire::generated::messages::{AgentQueueHint, AgentQueueRow, EmptyList, GuiAgentQueue};
use minga_wire::outbound::{AgentQueueAction, GuiAction, QueueRow};

use super::image_preview;
use super::inline_code;
use super::pane_label::clear_box;
use crate::assets::{AssetCache, MessageImageSurface};
use crate::editor::columns::checked_text;
use crate::style::{RoleColors, metrics};
use crate::surface::IntentSink;

/// Maximum height of the scrollable expanded queue list (`min(260, spareHeight * 0.55)`).
pub const MAX_QUEUE_SCROLL_HEIGHT_PX: i32 = 260;

/// Visual mode of [`DashedFrame`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FrameKind {
    /// Collapsed outbox capsule with `1 px` dashed `[4, 3]` border.
    CollapsedCapsule,
    /// Stepped `5 px` bottom-rounded dashed peek layer beneath the collapsed capsule.
    PeekEdge,
    /// Expanded pending draft card (`12 px` corners, `1 px` solid accent when selected, `1 px` dashed `[4, 3]` otherwise).
    PendingCard { selected: bool },
    /// Expanded empty-state card (`12 px` corners, `1 px` dashed `[4, 3]` border).
    EmptyCard,
    /// Slim strikethrough removed row strip (`12 px` corners, `1 px` solid muted border).
    RemovedStrip,
}

mod frame_imp {
    use super::*;

    pub struct DashedFrame {
        pub(super) kind: Cell<FrameKind>,
        pub(super) roles: RefCell<RoleColors>,
    }

    impl Default for DashedFrame {
        fn default() -> Self {
            Self {
                kind: Cell::new(FrameKind::CollapsedCapsule),
                roles: RefCell::new(RoleColors::default()),
            }
        }
    }

    #[glib::object_subclass]
    impl ObjectSubclass for DashedFrame {
        const NAME: &'static str = "MingaAgentQueueFrame";
        type Type = super::DashedFrame;
        type ParentType = gtk::Widget;

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-agent-queue-frame");
        }
    }

    impl ObjectImpl for DashedFrame {
        fn constructed(&self) {
            self.parent_constructed();
            self.obj().set_layout_manager(Some(gtk::BinLayout::new()));
            self.obj().set_hexpand(true);
        }

        fn dispose(&self) {
            while let Some(child) = self.obj().first_child() {
                child.unparent();
            }
        }
    }

    impl WidgetImpl for DashedFrame {
        fn snapshot(&self, snapshot: &gtk::Snapshot) {
            let obj = self.obj();
            let w = f64::from(obj.width());
            let h = f64::from(obj.height());
            if w > 1.0 && h > 1.0 {
                let roles = self.roles.borrow();
                let surface = roles.get(ColorRole::Surface);
                let focus = roles.get(ColorRole::Focus);
                let border = roles.get(ColorRole::Border);
                let text = roles.get(ColorRole::Text);
                let is_backdrop = obj.state_flags().contains(gtk::StateFlags::BACKDROP);
                let dim = if is_backdrop { 0.7 } else { 1.0 };

                let bounds = gtk::graphene::Rect::new(0.0, 0.0, w as f32, h as f32);
                let cr = snapshot.append_cairo(&bounds);

                match self.kind.get() {
                    FrameKind::CollapsedCapsule => {
                        let r = (h / 2.0).min(w / 2.0);
                        rounded_rect(&cr, 0.5, 0.5, w - 1.0, h - 1.0, r);
                        set_rgb(&cr, surface, 1.0);
                        let _ = cr.fill_preserve();
                        set_rgb(&cr, text, 0.03 * dim);
                        let _ = cr.fill_preserve();
                        set_rgb(&cr, border, 0.55 * dim);
                        cr.set_line_width(1.0);
                        cr.set_dash(&[4.0, 3.0], 0.0);
                        let _ = cr.stroke();
                    }
                    FrameKind::PeekEdge => {
                        let peek_h = (h - 0.5).max(1.0);
                        let r = f64::from(metrics::radius::MD + metrics::radius::SM)
                            .min(w / 2.0)
                            .min(peek_h);
                        peek_shape_path(&cr, 0.5, 0.0, w - 1.0, peek_h, r);
                        set_rgb(&cr, surface, 1.0);
                        let _ = cr.fill_preserve();
                        set_rgb(&cr, text, 0.03 * dim);
                        let _ = cr.fill_preserve();
                        cr.new_path();
                        peek_border_path(&cr, 0.5, 0.0, w - 1.0, peek_h, r);
                        set_rgb(&cr, border, 0.55 * dim);
                        cr.set_line_width(1.0);
                        cr.set_dash(&[4.0, 3.0], 0.0);
                        let _ = cr.stroke();
                    }
                    FrameKind::PendingCard { selected } => {
                        let r = f64::from(metrics::radius::XL).min(w / 2.0).min(h / 2.0);
                        rounded_rect(&cr, 0.5, 0.5, w - 1.0, h - 1.0, r);
                        if selected {
                            set_rgb(&cr, surface, 1.0);
                            let _ = cr.fill_preserve();
                            set_rgb(&cr, focus, 0.10 * dim);
                            let _ = cr.fill_preserve();
                            set_rgb(&cr, focus, dim);
                            cr.set_line_width(1.0);
                            cr.set_dash(&[], 0.0);
                            let _ = cr.stroke();
                        } else {
                            set_rgb(&cr, surface, 1.0);
                            let _ = cr.fill_preserve();
                            set_rgb(&cr, text, 0.03 * dim);
                            let _ = cr.fill_preserve();
                            set_rgb(&cr, border, 0.55 * dim);
                            cr.set_line_width(1.0);
                            cr.set_dash(&[4.0, 3.0], 0.0);
                            let _ = cr.stroke();
                        }
                    }
                    FrameKind::EmptyCard => {
                        let r = f64::from(metrics::radius::XL).min(w / 2.0).min(h / 2.0);
                        rounded_rect(&cr, 0.5, 0.5, w - 1.0, h - 1.0, r);
                        set_rgb(&cr, surface, 1.0);
                        let _ = cr.fill_preserve();
                        set_rgb(&cr, border, 0.55 * dim);
                        cr.set_line_width(1.0);
                        cr.set_dash(&[4.0, 3.0], 0.0);
                        let _ = cr.stroke();
                    }
                    FrameKind::RemovedStrip => {
                        let r = f64::from(metrics::radius::XL).min(w / 2.0).min(h / 2.0);
                        rounded_rect(&cr, 0.5, 0.5, w - 1.0, h - 1.0, r);
                        set_rgb(&cr, text, 0.03 * dim);
                        let _ = cr.fill_preserve();
                        set_rgb(&cr, border, 0.35 * dim);
                        cr.set_line_width(1.0);
                        cr.set_dash(&[], 0.0);
                        let _ = cr.stroke();
                    }
                }
            }
            self.parent_snapshot(snapshot);
        }

        fn state_flags_changed(&self, previous: &gtk::StateFlags) {
            self.parent_state_flags_changed(previous);
            let obj = self.obj();
            if previous.contains(gtk::StateFlags::BACKDROP)
                != obj.state_flags().contains(gtk::StateFlags::BACKDROP)
            {
                obj.queue_draw();
            }
        }
    }
}

glib::wrapper! {
    pub struct DashedFrame(ObjectSubclass<frame_imp::DashedFrame>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl DashedFrame {
    pub fn new(kind: FrameKind, roles: &RoleColors) -> DashedFrame {
        let obj: DashedFrame = glib::Object::new();
        let imp = obj.imp();
        imp.kind.set(kind);
        *imp.roles.borrow_mut() = roles.clone();
        obj
    }

    pub fn set_child(&self, child: &impl IsA<gtk::Widget>) {
        while let Some(prev) = self.first_child() {
            prev.unparent();
        }
        child.set_parent(self);
    }

    pub fn set_roles(&self, roles: &RoleColors) {
        let imp = self.imp();
        if *imp.roles.borrow() != *roles {
            *imp.roles.borrow_mut() = roles.clone();
            self.queue_draw();
        }
    }
}

fn set_rgb(cr: &cairo::Context, rgb: crate::style::Rgb, alpha: f64) {
    cr.set_source_rgba(
        f64::from(rgb.0) / 255.0,
        f64::from(rgb.1) / 255.0,
        f64::from(rgb.2) / 255.0,
        alpha,
    );
}

fn rounded_rect(cr: &cairo::Context, x: f64, y: f64, w: f64, h: f64, r: f64) {
    let r = r.min(w / 2.0).min(h / 2.0).max(0.0);
    cr.new_sub_path();
    cr.arc(x + w - r, y + r, r, -std::f64::consts::FRAC_PI_2, 0.0);
    cr.arc(x + w - r, y + h - r, r, 0.0, std::f64::consts::FRAC_PI_2);
    cr.arc(
        x + r,
        y + h - r,
        r,
        std::f64::consts::FRAC_PI_2,
        std::f64::consts::PI,
    );
    cr.arc(
        x + r,
        y + r,
        r,
        std::f64::consts::PI,
        1.5 * std::f64::consts::PI,
    );
    cr.close_path();
}

fn peek_shape_path(cr: &cairo::Context, x: f64, y: f64, w: f64, h: f64, r: f64) {
    cr.new_sub_path();
    cr.move_to(x, y);
    cr.line_to(x, y + h - r);
    cr.arc_negative(
        x + r,
        y + h - r,
        r,
        std::f64::consts::PI,
        std::f64::consts::FRAC_PI_2,
    );
    cr.line_to(x + w - r, y + h);
    cr.arc_negative(x + w - r, y + h - r, r, std::f64::consts::FRAC_PI_2, 0.0);
    cr.line_to(x + w, y);
    cr.close_path();
}

fn peek_border_path(cr: &cairo::Context, x: f64, y: f64, w: f64, h: f64, r: f64) {
    cr.new_sub_path();
    cr.move_to(x, y);
    cr.line_to(x, y + h - r);
    cr.arc_negative(
        x + r,
        y + h - r,
        r,
        std::f64::consts::PI,
        std::f64::consts::FRAC_PI_2,
    );
    cr.line_to(x + w - r, y + h);
    cr.arc_negative(x + w - r, y + h - r, r, std::f64::consts::FRAC_PI_2, 0.0);
    cr.line_to(x + w, y);
}

/// Pure helper: joins non-empty lines into a single line for the collapsed outbox preview (`AgentQueueView.singleLinePreview`).
pub fn single_line_preview(preview: &str) -> String {
    preview
        .lines()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join(" ")
}

/// Pure helper: whether an unfocused queue collapses into a single dashed outbox strip (`AgentQueueView.isCollapsed`).
pub fn is_collapsed(queue: &GuiAgentQueue) -> bool {
    queue.focused == 0
        && !queue.pending.is_empty()
        && queue.removed.is_empty()
        && queue.empty.title.is_empty()
}

/// Returns true when the queue should render as the slim single-line empty capsule instead of the large dashed empty card (when `pending` and `removed` are empty and `empty.title` is non-empty).
#[must_use]
pub fn is_empty_capsule(queue: &GuiAgentQueue) -> bool {
    queue.pending.is_empty() && queue.removed.is_empty() && !queue.empty.title.is_empty()
}

/// Pure helper: builds the [`AgentQueueAction`] for a header hint (`AgentQueueState.request(for:)`).
pub fn request_for_hint(
    queue: &GuiAgentQueue,
    action: WireQueueAction,
) -> Option<AgentQueueAction> {
    let workspace_id = queue.workspace_id;
    let record_id = queue.record_id.clone();
    let selected_row = if queue.selected_id != 0 {
        queue.pending.iter().find(|r| r.id == queue.selected_id)
    } else {
        None
    };
    let to_queue_row = |r: &AgentQueueRow| QueueRow {
        id: r.id,
        revision: r.revision,
    };

    match action {
        WireQueueAction::Close => Some(AgentQueueAction::Close {
            workspace_id,
            record_id,
        }),
        WireQueueAction::Composer => Some(AgentQueueAction::Composer {
            workspace_id,
            record_id,
        }),
        WireQueueAction::Select => Some(AgentQueueAction::Select {
            workspace_id,
            record_id,
            row: to_queue_row(selected_row?),
        }),
        WireQueueAction::Remove => Some(AgentQueueAction::Remove {
            workspace_id,
            record_id,
            row: to_queue_row(selected_row?),
        }),
        WireQueueAction::Edit => Some(AgentQueueAction::Edit {
            workspace_id,
            record_id,
            row: to_queue_row(selected_row?),
        }),
        WireQueueAction::SendNow => Some(AgentQueueAction::SendNow {
            workspace_id,
            record_id,
            row: to_queue_row(selected_row?),
        }),
        WireQueueAction::PasteAfter => {
            let source = queue.removed.first()?;
            if selected_row.is_none() && !queue.pending.is_empty() {
                return None;
            }
            Some(AgentQueueAction::PasteAfter {
                workspace_id,
                record_id,
                beside: selected_row.map(to_queue_row),
                removed: to_queue_row(source),
            })
        }
        WireQueueAction::PasteBefore => {
            let source = queue.removed.first()?;
            if selected_row.is_none() && !queue.pending.is_empty() {
                return None;
            }
            Some(AgentQueueAction::PasteBefore {
                workspace_id,
                record_id,
                beside: selected_row.map(to_queue_row),
                removed: to_queue_row(source),
            })
        }
        WireQueueAction::Unknown => None,
    }
}

/// Pure helper: builds the [`AgentQueueAction`] for a row's own button (`AgentQueueState.request(for:row:)`).
pub fn request_for_row(
    queue: &GuiAgentQueue,
    action: WireQueueAction,
    row: &AgentQueueRow,
) -> Option<AgentQueueAction> {
    let workspace_id = queue.workspace_id;
    let record_id = queue.record_id.clone();
    let qrow = QueueRow {
        id: row.id,
        revision: row.revision,
    };
    match action {
        WireQueueAction::Select => Some(AgentQueueAction::Select {
            workspace_id,
            record_id,
            row: qrow,
        }),
        WireQueueAction::SendNow => (row.send_now != 0).then_some(AgentQueueAction::SendNow {
            workspace_id,
            record_id,
            row: qrow,
        }),
        WireQueueAction::Edit => Some(AgentQueueAction::Edit {
            workspace_id,
            record_id,
            row: qrow,
        }),
        WireQueueAction::Remove => Some(AgentQueueAction::Remove {
            workspace_id,
            record_id,
            row: qrow,
        }),
        WireQueueAction::PasteAfter
        | WireQueueAction::PasteBefore
        | WireQueueAction::Close
        | WireQueueAction::Composer
        | WireQueueAction::Unknown => None,
    }
}

/// Native GTK4 conversation queue mounted inside `AgentChatSurface::queue_slot()`.
pub struct AgentQueueView {
    root: gtk::Box,
    content: gtk::Box,
    preview_popover: Rc<image_preview::ImagePreviewPopover>,
    sink: IntentSink,
    roles: RefCell<RoleColors>,
    frames: RefCell<Vec<DashedFrame>>,
    last_queue: RefCell<Option<GuiAgentQueue>>,
    last_selected_id: Cell<Option<u64>>,
    row_widgets: RefCell<Vec<(u64, gtk::Widget)>>,
    scroller: RefCell<Option<gtk::ScrolledWindow>>,
    asset_cache: RefCell<Option<AssetCache>>,
}

impl AgentQueueView {
    pub fn new(sink: IntentSink) -> AgentQueueView {
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .vexpand(false)
            .margin_bottom(metrics::spacing::XS as i32)
            .css_classes(["minga-agent-queue"])
            .build();
        root.update_property(&[gtk::accessible::Property::Label("Queued")]);
        let content = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .vexpand(false)
            .build();
        root.append(&content);
        let preview_popover = image_preview::ImagePreviewPopover::new(&root);

        AgentQueueView {
            root,
            content,
            preview_popover,
            sink,
            roles: RefCell::new(RoleColors::default()),
            frames: RefCell::new(Vec::new()),
            last_queue: RefCell::new(None),
            last_selected_id: Cell::new(None),
            row_widgets: RefCell::new(Vec::new()),
            scroller: RefCell::new(None),
            asset_cache: RefCell::new(None),
        }
    }

    pub fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    pub fn preview_popover(&self) -> &Rc<image_preview::ImagePreviewPopover> {
        &self.preview_popover
    }

    /// Connects the shared asset cache so queued messages render inline image capsules and thumbnails.
    pub fn set_asset_cache(&self, cache: AssetCache) {
        self.preview_popover.bind_cache(cache.clone());
        *self.asset_cache.borrow_mut() = Some(cache);
        self.refresh_assets();
    }

    /// Rebuilds the currently displayed queue when image attachments or decoded thumbnails change.
    pub fn refresh_assets(&self) {
        let last = self.last_queue.borrow_mut().take();
        if let Some(queue) = last {
            self.present(&queue);
        }
    }

    pub fn set_theme(&self, roles: &RoleColors) {
        if *self.roles.borrow() == *roles {
            return;
        }
        *self.roles.borrow_mut() = roles.clone();
        // Rebuild the visible queue so inline-code Pango backgrounds pick up the new SurfaceBar RGB.
        let last = self.last_queue.borrow_mut().take();
        if let Some(queue) = last {
            self.present(&queue);
        }
    }

    pub fn clear(&self) {
        self.preview_popover.dismiss();
        if self.last_queue.borrow().is_none() {
            return;
        }
        *self.last_queue.borrow_mut() = None;
        self.last_selected_id.set(None);
        self.frames.borrow_mut().clear();
        self.row_widgets.borrow_mut().clear();
        *self.scroller.borrow_mut() = None;
        clear_box(&self.content);
    }

    pub fn present(&self, queue: &GuiAgentQueue) {
        if queue.visible == 0 {
            self.clear();
            return;
        }
        if self.last_queue.borrow().as_ref() == Some(queue) {
            return;
        }
        *self.last_queue.borrow_mut() = Some(queue.clone());

        let title_str = checked_text(&queue.title);
        let acc_title = if title_str.is_empty() {
            "Queued"
        } else {
            title_str.as_ref()
        };
        self.root
            .update_property(&[gtk::accessible::Property::Label(acc_title)]);

        self.frames.borrow_mut().clear();
        self.row_widgets.borrow_mut().clear();
        *self.scroller.borrow_mut() = None;
        clear_box(&self.content);

        if is_collapsed(queue)
            && let Some(first) = queue.pending.first()
        {
            self.last_selected_id.set(None);
            self.content
                .append(&self.build_collapsed_outbox(queue, first));
        } else if is_empty_capsule(queue) {
            self.last_selected_id.set(None);
            self.content
                .append(&self.build_empty_capsule(queue, &queue.empty));
        } else {
            self.content.append(&self.build_expanded_queue(queue));
            let selected =
                (queue.focused != 0 && queue.selected_id != 0).then_some(queue.selected_id);
            if selected != self.last_selected_id.get() {
                self.last_selected_id.set(selected);
                if let Some(id) = selected {
                    self.scroll_to_row(id);
                }
            }
        }
    }

    fn make_frame(&self, kind: FrameKind) -> DashedFrame {
        let frame = DashedFrame::new(kind, &self.roles.borrow());
        self.frames.borrow_mut().push(frame.clone());
        frame
    }

    fn build_collapsed_outbox(&self, queue: &GuiAgentQueue, first: &AgentQueueRow) -> gtk::Box {
        let wrapper = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .css_classes(["minga-agent-queue-collapsed"])
            .build();

        let extra_count = queue.pending.len().saturating_sub(1);
        let raw_preview = checked_text(&first.preview);
        let preview_text = single_line_preview(&raw_preview);

        let row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .css_classes(["minga-agent-queue-capsule-inner"])
            .build();

        // Main clickable strip (clock + preview + attachment pill + +N queued pill)
        let expand_content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .hexpand(true)
            .build();
        expand_content.append(&build_queue_icon(QueueIcon::Clock, 12, &["minga-muted"]));
        let inline_widget = self.asset_cache.borrow().as_ref().and_then(|cache| {
            let images = cache.message_images(MessageImageSurface::Queue, first.id);
            (!images.is_empty()).then(|| {
                image_preview::build_inline_message_widget(
                    raw_preview.as_ref(),
                    &images,
                    MessageImageSurface::Queue,
                    first.id,
                    true,
                    &["minga-text-emphasis", "minga-agent-queue-preview-secondary"],
                    cache,
                    &self.preview_popover,
                    &self.sink,
                )
            })
        });
        if let Some(inline_widget) = inline_widget {
            expand_content.append(&inline_widget);
        } else {
            let preview_lbl = gtk::Label::builder()
                .label(&preview_text)
                .xalign(0.0)
                .hexpand(true)
                .single_line_mode(true)
                .ellipsize(pango::EllipsizeMode::End)
                .css_classes(["minga-text-emphasis", "minga-agent-queue-preview-secondary"])
                .build();
            inline_code::apply_inline_code(&preview_lbl, &preview_text, &self.roles.borrow());
            expand_content.append(&preview_lbl);
        }

        if first.attachment_count > 0 {
            let pill = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .valign(gtk::Align::Center)
                .css_classes(["minga-agent-queue-pill"])
                .build();
            pill.append(&build_queue_icon(
                QueueIcon::Paperclip,
                11,
                &["minga-muted"],
            ));
            let count_lbl = gtk::Label::builder()
                .label(format!("{}", first.attachment_count))
                .single_line_mode(true)
                .css_classes(["minga-text-small", "minga-muted"])
                .build();
            pill.append(&count_lbl);
            expand_content.append(&pill);
        }

        if extra_count > 0 {
            let more_lbl = gtk::Label::builder()
                .label(format!("+{extra_count} queued"))
                .single_line_mode(true)
                .valign(gtk::Align::Center)
                .css_classes(["minga-text-small", "minga-agent-queue-pill-more"])
                .build();
            expand_content.append(&more_lbl);
        }

        let expand_btn = gtk::Button::builder()
            .child(&expand_content)
            .hexpand(true)
            .focus_on_click(false)
            .can_focus(false)
            .css_classes(["minga-agent-queue-strip-btn"])
            .build();
        expand_btn.set_cursor_from_name(Some("pointer"));
        let acc_label = if extra_count > 0 {
            format!("Queued: {preview_text}, plus {extra_count} more")
        } else {
            format!("Queued: {preview_text}")
        };
        expand_btn.update_property(&[gtk::accessible::Property::Label(&acc_label)]);
        expand_btn.set_tooltip_text(Some("Expands the queued drafts"));
        if let Some(action) = request_for_row(queue, WireQueueAction::Select, first) {
            let sink = self.sink.clone();
            expand_btn.connect_clicked(move |_| {
                sink.action(GuiAction::AgentQueueAction(action.clone()));
            });
        }
        row.append(&expand_btn);

        // Trailing 24x24 circular actions
        let actions = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .valign(gtk::Align::Center)
            .build();
        if first.send_now != 0 {
            actions.append(&self.build_send_pill_button(queue, first, "Send now"));
        }
        actions.append(&self.build_circle_action_button(
            queue,
            first,
            WireQueueAction::Edit,
            QueueIcon::Pencil,
            "Edit in the composer",
            false,
        ));
        actions.append(&self.build_circle_action_button(
            queue,
            first,
            WireQueueAction::Remove,
            QueueIcon::Xmark,
            "Remove, not sent",
            false,
        ));
        row.append(&actions);

        let capsule = self.make_frame(FrameKind::CollapsedCapsule);
        capsule.set_child(&row);
        wrapper.append(&capsule);

        if extra_count > 0 {
            let peek_frame = self.make_frame(FrameKind::PeekEdge);
            peek_frame.set_height_request(7);
            peek_frame.set_margin_start((metrics::spacing::XL + metrics::spacing::HAIRLINE) as i32);
            peek_frame.set_margin_end((metrics::spacing::XL + metrics::spacing::HAIRLINE) as i32);
            peek_frame.add_css_class("minga-agent-queue-peek");
            peek_frame.set_cursor_from_name(Some("pointer"));
            if let Some(action) = request_for_row(queue, WireQueueAction::Select, first) {
                let sink = self.sink.clone();
                let click = gtk::GestureClick::new();
                click.connect_released(move |gesture, _, _, _| {
                    gesture.set_state(gtk::EventSequenceState::Claimed);
                    sink.action(GuiAction::AgentQueueAction(action.clone()));
                });
                peek_frame.add_controller(click);
            }
            wrapper.append(&peek_frame);
        }

        wrapper
    }

    fn build_expanded_queue(&self, queue: &GuiAgentQueue) -> gtk::Box {
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .css_classes(["minga-agent-queue-expanded"])
            .build();

        root.append(&self.build_header(queue));

        let list = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .build();

        if !queue.empty.title.is_empty() {
            list.append(&self.build_empty_card(queue, &queue.empty));
        }

        for row in &queue.pending {
            let card = self.build_pending_card(queue, row);
            self.row_widgets.borrow_mut().push((row.id, card.clone()));
            list.append(&card);
        }

        let removed_note = checked_text(&queue.removed_note);
        if !removed_note.is_empty() {
            let note_lbl = gtk::Label::builder()
                .label(removed_note.as_ref())
                .xalign(0.0)
                .wrap(true)
                .wrap_mode(pango::WrapMode::WordChar)
                .margin_start(metrics::spacing::XS as i32)
                .margin_end(metrics::spacing::XS as i32)
                .margin_top(metrics::spacing::HAIRLINE as i32)
                .css_classes(["minga-text-small", "minga-agent-queue-removed-note"])
                .build();
            list.append(&note_lbl);
        }

        for row in &queue.removed {
            list.append(&self.build_removed_strip(row));
        }

        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_height(true)
            .max_content_height(MAX_QUEUE_SCROLL_HEIGHT_PX)
            .hexpand(true)
            .child(&list)
            .build();
        *self.scroller.borrow_mut() = Some(scroller.clone());
        root.append(&scroller);

        root
    }

    fn build_header(&self, queue: &GuiAgentQueue) -> gtk::Box {
        let header = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .margin_start(metrics::spacing::XS as i32)
            .margin_end(metrics::spacing::XS as i32)
            .hexpand(true)
            .css_classes(["minga-agent-queue-header"])
            .build();

        let title_group = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .valign(gtk::Align::Center)
            .build();
        title_group.append(&build_queue_icon(QueueIcon::Clock, 11, &["minga-muted"]));
        let title_text = checked_text(&queue.title);
        let title_lbl = gtk::Label::builder()
            .label(title_text.as_ref())
            .single_line_mode(true)
            .css_classes(["minga-text-small", "minga-semibold", "minga-muted"])
            .build();
        title_group.append(&title_lbl);

        let summary_text = checked_text(&queue.summary);
        let summary_lbl = gtk::Label::builder()
            .label(summary_text.as_ref())
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .margin_start(metrics::spacing::SM as i32)
            .css_classes(["minga-text-small", "minga-muted"])
            .build();
        title_group.append(&summary_lbl);
        header.append(&title_group);

        let spacer = gtk::Box::builder().hexpand(true).build();
        header.append(&spacer);

        if !queue.hints.is_empty() {
            let hints_flow = gtk::FlowBox::builder()
                .selection_mode(gtk::SelectionMode::None)
                .homogeneous(false)
                .column_spacing(metrics::spacing::MD)
                .row_spacing(metrics::spacing::XS)
                .halign(gtk::Align::End)
                .valign(gtk::Align::Center)
                .max_children_per_line(8)
                .build();
            for hint in &queue.hints {
                let btn = self.build_hint_button(queue, hint);
                hints_flow.insert(&btn, -1);
            }
            header.append(&hints_flow);
        }

        header
    }

    fn build_hint_button(&self, queue: &GuiAgentQueue, hint: &AgentQueueHint) -> gtk::Button {
        let key_text = checked_text(&hint.key);
        let label_text = checked_text(&hint.label);
        let request = request_for_hint(queue, hint.action);

        let inner = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .valign(gtk::Align::Center)
            .build();
        let key_lbl = gtk::Label::builder()
            .label(key_text.as_ref())
            .single_line_mode(true)
            .css_classes([
                "minga-text-small",
                "monospace",
                "minga-agent-queue-hint-key",
            ])
            .build();
        let txt_lbl = gtk::Label::builder()
            .label(label_text.as_ref())
            .single_line_mode(true)
            .css_classes(["minga-text-small", "minga-agent-queue-hint-label"])
            .build();
        inner.append(&key_lbl);
        inner.append(&txt_lbl);

        let btn = gtk::Button::builder()
            .child(&inner)
            .focus_on_click(false)
            .can_focus(false)
            .sensitive(request.is_some())
            .css_classes(["minga-agent-queue-hint-btn"])
            .build();
        btn.update_property(&[gtk::accessible::Property::Label(&format!(
            "{label_text}, {key_text}"
        ))]);
        if let Some(req) = request {
            btn.set_cursor_from_name(Some("pointer"));
            let sink = self.sink.clone();
            btn.connect_clicked(move |_| {
                sink.action(GuiAction::AgentQueueAction(req.clone()));
            });
        }
        btn
    }

    fn build_pending_card(&self, queue: &GuiAgentQueue, row: &AgentQueueRow) -> gtk::Widget {
        let selected = queue.focused != 0 && queue.selected_id == row.id;

        let card_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .css_classes(if selected {
                vec![
                    "minga-agent-queue-card-inner",
                    "minga-agent-queue-card-selected",
                ]
            } else {
                vec!["minga-agent-queue-card-inner"]
            })
            .build();

        let body_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .valign(gtk::Align::Start)
            .build();

        let clock = build_queue_icon(
            QueueIcon::Clock,
            12,
            if selected {
                &["minga-agent-queue-accent-ink"]
            } else {
                &["minga-muted"]
            },
        );
        clock.set_valign(gtk::Align::Start);
        clock.set_margin_top(2);
        body_row.append(&clock);

        let ordinal = checked_text(&row.label);
        if !ordinal.is_empty() {
            let ord_lbl = gtk::Label::builder()
                .label(ordinal.as_ref())
                .single_line_mode(true)
                .valign(gtk::Align::Start)
                .css_classes(["minga-text-small", "monospace", "minga-muted"])
                .build();
            body_row.append(&ord_lbl);
        }

        let content_col = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::XS as i32)
            .hexpand(true)
            .build();

        let preview = checked_text(&row.preview);
        let is_code_like = preview.contains('\n') || preview.starts_with("  ");
        let preview_classes = match (is_code_like, selected) {
            (true, true) => vec![
                "minga-text-emphasis",
                "monospace",
                "minga-agent-queue-code-preview",
            ],
            (true, false) => vec![
                "minga-text-emphasis",
                "monospace",
                "minga-agent-queue-code-preview",
                "minga-agent-queue-preview-secondary",
            ],
            (false, true) => vec!["minga-text-emphasis", "minga-agent-queue-preview"],
            (false, false) => vec!["minga-text-emphasis", "minga-agent-queue-preview-secondary"],
        };
        let inline_widget = self.asset_cache.borrow().as_ref().and_then(|cache| {
            let images = cache.message_images(MessageImageSurface::Queue, row.id);
            (!images.is_empty()).then(|| {
                image_preview::build_inline_message_widget(
                    preview.as_ref(),
                    &images,
                    MessageImageSurface::Queue,
                    row.id,
                    false,
                    &preview_classes,
                    cache,
                    &self.preview_popover,
                    &self.sink,
                )
            })
        });
        if let Some(inline_widget) = inline_widget {
            content_col.append(&inline_widget);
        } else {
            let preview_lbl = gtk::Label::builder()
                .label(preview.as_ref())
                .xalign(0.0)
                .hexpand(true)
                .wrap(true)
                .wrap_mode(pango::WrapMode::WordChar)
                .css_classes(preview_classes)
                .build();
            if !is_code_like {
                inline_code::apply_inline_code(
                    &preview_lbl,
                    preview.as_ref(),
                    &self.roles.borrow(),
                );
            }
            content_col.append(&preview_lbl);
        }

        if row.more_lines > 0 {
            let more_row = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .build();
            more_row.append(&build_queue_icon(
                QueueIcon::ChevronDown,
                10,
                &["minga-agent-queue-accent-ink"],
            ));
            let noun = if row.more_lines == 1 { "line" } else { "lines" };
            let more_lbl = gtk::Label::builder()
                .label(format!("+{} more {noun}", row.more_lines))
                .xalign(0.0)
                .css_classes(["minga-text-body", "minga-agent-queue-accent-ink"])
                .build();
            more_row.append(&more_lbl);
            content_col.append(&more_row);
        }

        if !row.attachments.is_empty() {
            let chips_flow = gtk::FlowBox::builder()
                .selection_mode(gtk::SelectionMode::None)
                .homogeneous(false)
                .column_spacing(metrics::spacing::XS)
                .row_spacing(metrics::spacing::XS)
                .halign(gtk::Align::Start)
                .hexpand(false)
                .build();
            let mut chip_names = Vec::with_capacity(row.attachments.len());
            for att in &row.attachments {
                let name = checked_text(&att.label);
                chip_names.push(name.to_string());
                let chip = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(metrics::spacing::XS as i32)
                    .halign(gtk::Align::Start)
                    .hexpand(false)
                    .css_classes(["minga-agent-queue-attachment-chip"])
                    .build();
                chip.append(&build_queue_icon(
                    QueueIcon::Paperclip,
                    11,
                    &["minga-text-ink"],
                ));
                let chip_lbl = gtk::Label::builder()
                    .label(name.as_ref())
                    .single_line_mode(true)
                    .ellipsize(pango::EllipsizeMode::Middle)
                    .css_classes(["minga-text-small"])
                    .build();
                chip.append(&chip_lbl);
                chips_flow.insert(&chip, -1);
                if let Some(child) = chip.parent() {
                    child.set_halign(gtk::Align::Start);
                    child.set_hexpand(false);
                }
            }
            chips_flow.update_property(&[gtk::accessible::Property::Label(&format!(
                "Attachments: {}",
                chip_names.join(", ")
            ))]);
            content_col.append(&chips_flow);
        }

        body_row.append(&content_col);

        let select_btn = gtk::Button::builder()
            .child(&body_row)
            .hexpand(true)
            .focus_on_click(false)
            .can_focus(false)
            .css_classes(["minga-agent-queue-strip-btn"])
            .build();
        select_btn.set_cursor_from_name(Some("pointer"));
        let sel_acc = if selected {
            format!("Selected, {ordinal} {preview}")
        } else {
            format!("{ordinal} {preview}")
        };
        select_btn.update_property(&[gtk::accessible::Property::Label(&sel_acc)]);
        if let Some(action) = request_for_row(queue, WireQueueAction::Select, row) {
            let sink = self.sink.clone();
            select_btn.connect_clicked(move |_| {
                sink.action(GuiAction::AgentQueueAction(action.clone()));
            });
        }
        card_row.append(&select_btn);

        // Trailing controls
        let actions = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .valign(gtk::Align::Start)
            .build();
        if row.send_now != 0 {
            if selected {
                actions.append(&self.build_send_pill_button(queue, row, "Send now"));
            } else {
                actions.append(&self.build_circle_action_button(
                    queue,
                    row,
                    WireQueueAction::SendNow,
                    QueueIcon::ArrowUp,
                    "Send now: interrupts the current turn and sends immediately",
                    true,
                ));
            }
        }
        actions.append(&self.build_circle_action_button(
            queue,
            row,
            WireQueueAction::Edit,
            QueueIcon::Pencil,
            "Edit in the composer",
            false,
        ));
        actions.append(&self.build_circle_action_button(
            queue,
            row,
            WireQueueAction::Remove,
            QueueIcon::Xmark,
            "Remove, not sent",
            false,
        ));
        card_row.append(&actions);

        let frame = self.make_frame(FrameKind::PendingCard { selected });
        frame.set_child(&card_row);
        frame.upcast()
    }

    fn build_send_pill_button(
        &self,
        queue: &GuiAgentQueue,
        row: &AgentQueueRow,
        label: &str,
    ) -> gtk::Button {
        let content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .valign(gtk::Align::Center)
            .build();
        content.append(&build_queue_icon(
            QueueIcon::ArrowUp,
            11,
            &["minga-agent-queue-accent-ink"],
        ));
        let lbl = gtk::Label::builder()
            .label(label)
            .single_line_mode(true)
            .css_classes([
                "minga-text-small",
                "minga-semibold",
                "minga-agent-queue-accent-ink",
            ])
            .build();
        content.append(&lbl);

        let btn = gtk::Button::builder()
            .child(&content)
            .focus_on_click(false)
            .can_focus(false)
            .css_classes(["minga-agent-queue-send-pill"])
            .build();
        let help = "Send now: interrupts the current turn and sends immediately";
        btn.set_tooltip_text(Some(help));
        btn.update_property(&[gtk::accessible::Property::Label(help)]);
        if let Some(action) = request_for_row(queue, WireQueueAction::SendNow, row) {
            btn.set_cursor_from_name(Some("pointer"));
            let sink = self.sink.clone();
            btn.connect_clicked(move |_| {
                sink.action(GuiAction::AgentQueueAction(action.clone()));
            });
        } else {
            btn.set_sensitive(false);
        }
        btn
    }

    fn build_circle_action_button(
        &self,
        queue: &GuiAgentQueue,
        row: &AgentQueueRow,
        action_kind: WireQueueAction,
        icon: QueueIcon,
        help: &str,
        primary: bool,
    ) -> gtk::Button {
        let icon_widget = build_queue_icon(
            icon,
            12,
            if primary {
                &["minga-agent-queue-accent-ink"]
            } else {
                &["minga-agent-queue-circle-ink"]
            },
        );
        let btn = gtk::Button::builder()
            .child(&icon_widget)
            .focus_on_click(false)
            .can_focus(false)
            .css_classes(if primary {
                vec![
                    "minga-agent-queue-circle-btn",
                    "minga-agent-queue-circle-primary",
                ]
            } else {
                vec!["minga-agent-queue-circle-btn"]
            })
            .build();
        btn.set_tooltip_text(Some(help));
        btn.update_property(&[gtk::accessible::Property::Label(help)]);
        if let Some(action) = request_for_row(queue, action_kind, row) {
            btn.set_cursor_from_name(Some("pointer"));
            let sink = self.sink.clone();
            btn.connect_clicked(move |_| {
                sink.action(GuiAction::AgentQueueAction(action.clone()));
            });
        } else {
            btn.set_sensitive(false);
        }
        btn
    }

    fn build_removed_strip(&self, row: &AgentQueueRow) -> gtk::Widget {
        let strip = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .css_classes(["minga-agent-queue-removed-inner"])
            .build();

        let ordinal = checked_text(&row.label);
        if !ordinal.is_empty() {
            let ord_lbl = gtk::Label::builder()
                .label(ordinal.as_ref())
                .single_line_mode(true)
                .css_classes(["minga-text-small", "monospace", "minga-muted"])
                .build();
            strip.append(&ord_lbl);
        }

        let preview = checked_text(&row.preview);
        let escaped = glib::markup_escape_text(preview.as_ref());
        let preview_lbl = gtk::Label::builder()
            .xalign(0.0)
            .hexpand(true)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes([
                "minga-text-body",
                "minga-muted",
                "minga-agent-queue-removed-text",
            ])
            .build();
        preview_lbl.set_markup(&format!("<span strikethrough=\"true\">{escaped}</span>"));
        strip.update_property(&[gtk::accessible::Property::Label(&format!(
            "Removed: {ordinal} {preview}"
        ))]);
        strip.append(&preview_lbl);

        let frame = self.make_frame(FrameKind::RemovedStrip);
        frame.set_child(&strip);
        frame.upcast()
    }

    fn build_empty_capsule(&self, queue: &GuiAgentQueue, empty: &EmptyList) -> gtk::Box {
        let wrapper = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .css_classes(["minga-agent-queue-collapsed"])
            .build();

        let row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .css_classes(["minga-agent-queue-capsule-inner"])
            .build();

        row.append(&build_queue_icon(QueueIcon::Clock, 12, &["minga-muted"]));

        let title_raw = checked_text(&empty.title);
        let title_trimmed = title_raw.trim();
        let title_lbl = gtk::Label::builder()
            .label(title_trimmed)
            .xalign(0.0)
            .hexpand(true)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-text-body", "minga-muted"])
            .build();
        row.append(&title_lbl);

        if !queue.hints.is_empty() {
            let hints_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::MD as i32)
                .halign(gtk::Align::End)
                .valign(gtk::Align::Center)
                .build();
            for hint in &queue.hints {
                hints_box.append(&self.build_hint_button(queue, hint));
            }
            row.append(&hints_box);
        }

        let frame = self.make_frame(FrameKind::CollapsedCapsule);
        frame.add_css_class("minga-agent-queue-empty-capsule");
        frame.set_child(&row);
        wrapper.append(&frame);
        wrapper
    }

    fn build_empty_card(&self, queue: &GuiAgentQueue, empty: &EmptyList) -> gtk::Widget {
        let box_root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::XXL as i32)
            .hexpand(true)
            .css_classes(["minga-agent-queue-empty-inner"])
            .build();

        let header = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::XS as i32)
            .hexpand(true)
            .build();

        let title_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .build();
        let glyph = checked_text(&empty.glyph);
        if !glyph.is_empty() {
            let glyph_lbl = gtk::Label::builder()
                .label(glyph.as_ref())
                .css_classes(["minga-text-emphasis", "minga-semibold"])
                .build();
            if let Some(state) = SpineState::ALL
                .into_iter()
                .find(|s| s.token().glyph == glyph.as_ref())
            {
                glyph_lbl.add_css_class(&format!("minga-role-{}", state.token().role.id()));
            }
            title_row.append(&glyph_lbl);
        }
        let title_text = checked_text(&empty.title);
        let title_lbl = gtk::Label::builder()
            .label(title_text.as_ref())
            .xalign(0.0)
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .css_classes(["minga-text-emphasis", "minga-semibold"])
            .build();
        title_row.append(&title_lbl);
        header.append(&title_row);

        let why_text = checked_text(&empty.why);
        if !why_text.is_empty() {
            let why_lbl = gtk::Label::builder()
                .label(why_text.as_ref())
                .xalign(0.0)
                .wrap(true)
                .wrap_mode(pango::WrapMode::WordChar)
                .css_classes(["minga-text-body", "minga-agent-queue-removed-note"])
                .build();
            header.append(&why_lbl);
        }
        box_root.append(&header);

        if !empty.actions.is_empty() {
            let actions_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(0)
                .hexpand(true)
                .build();
            for (idx, action) in empty.actions.iter().enumerate() {
                let selected = idx == usize::from(empty.selected);
                let key_text = checked_text(&action.key);
                let label_text = checked_text(&action.label);

                let row_inner = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(metrics::spacing::LG as i32)
                    .valign(gtk::Align::Center)
                    .hexpand(true)
                    .build();
                let key_lbl = gtk::Label::builder()
                    .label(key_text.as_ref())
                    .xalign(0.0)
                    .single_line_mode(true)
                    .css_classes([
                        "minga-text-small",
                        "monospace",
                        "minga-agent-queue-accent-ink",
                    ])
                    .build();
                let lbl = gtk::Label::builder()
                    .label(label_text.as_ref())
                    .xalign(0.0)
                    .hexpand(true)
                    .single_line_mode(true)
                    .ellipsize(pango::EllipsizeMode::End)
                    .css_classes(["minga-text-body"])
                    .build();
                row_inner.append(&key_lbl);
                row_inner.append(&lbl);

                let btn = gtk::Button::builder()
                    .child(&row_inner)
                    .focus_on_click(false)
                    .can_focus(false)
                    .css_classes(if selected {
                        vec![
                            "minga-agent-queue-empty-action",
                            "minga-agent-queue-empty-action-selected",
                        ]
                    } else {
                        vec!["minga-agent-queue-empty-action"]
                    })
                    .build();
                let acc = if key_text.is_empty() {
                    label_text.to_string()
                } else {
                    format!("{label_text}, {key_text}")
                };
                btn.update_property(&[gtk::accessible::Property::Label(&acc)]);
                if action.id == b"queue_return_to_composer" {
                    btn.set_cursor_from_name(Some("pointer"));
                    let sink = self.sink.clone();
                    let workspace_id = queue.workspace_id;
                    let record_id = queue.record_id.clone();
                    btn.connect_clicked(move |_| {
                        sink.action(GuiAction::AgentQueueAction(AgentQueueAction::Composer {
                            workspace_id,
                            record_id: record_id.clone(),
                        }));
                    });
                } else {
                    btn.set_sensitive(false);
                }
                actions_box.append(&btn);
            }
            box_root.append(&actions_box);
        }

        let frame = self.make_frame(FrameKind::EmptyCard);
        frame.set_child(&box_root);
        frame.upcast()
    }

    fn scroll_to_row(&self, row_id: u64) {
        let Some(scroller) = self.scroller.borrow().clone() else {
            return;
        };
        let Some(target) = self
            .row_widgets
            .borrow()
            .iter()
            .find(|(id, _)| *id == row_id)
            .map(|(_, w)| w.clone())
        else {
            return;
        };
        glib::idle_add_local_once(move || {
            let Some(child) = scroller.child() else {
                return;
            };
            let origin = gtk::graphene::Point::new(0.0, 0.0);
            let Some(pt) = target.compute_point(&child, &origin) else {
                return;
            };
            let vadj = scroller.vadjustment();
            let top = f64::from(pt.y());
            let bottom = top + f64::from(target.height());
            let page_top = vadj.value();
            let page_bottom = page_top + vadj.page_size();
            if top < page_top {
                vadj.set_value(top);
            } else if bottom > page_bottom && vadj.page_size() > 0.0 {
                vadj.set_value((bottom - vadj.page_size()).max(0.0));
            }
        });
    }
}

#[derive(Clone, Copy)]
pub(crate) enum QueueIcon {
    Clock,
    Paperclip,
    ArrowUp,
    Pencil,
    Xmark,
    ChevronDown,
}

pub(crate) fn build_queue_icon(icon: QueueIcon, box_px: i32, classes: &[&str]) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(box_px)
        .content_height(box_px)
        .valign(gtk::Align::Center)
        .halign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .build();
    for class in classes {
        area.add_css_class(class);
    }
    area.set_draw_func(move |widget, cr, width, height| {
        let rgba = widget.color();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let _ = cr.save();
        cr.scale(f64::from(width) / 16.0, f64::from(height) / 16.0);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        match icon {
            QueueIcon::Clock => {
                cr.set_line_width(1.45);
                cr.arc(8.0, 8.0, 5.8, 0.0, TAU);
                let _ = cr.stroke();
                cr.move_to(8.0, 4.6);
                cr.line_to(8.0, 8.2);
                cr.line_to(10.6, 9.8);
                let _ = cr.stroke();
            }
            QueueIcon::Paperclip => {
                cr.set_line_width(1.3);
                cr.move_to(9.6, 6.6);
                cr.line_to(6.0, 10.2);
                cr.arc_negative(
                    7.061,
                    11.261,
                    1.5,
                    std::f64::consts::FRAC_PI_4 * 5.0,
                    std::f64::consts::FRAC_PI_4,
                );
                cr.line_to(12.621, 7.821);
                cr.arc_negative(
                    10.359,
                    5.559,
                    3.2,
                    std::f64::consts::FRAC_PI_4,
                    std::f64::consts::FRAC_PI_4 * 5.0,
                );
                cr.line_to(3.7, 7.7);
                let _ = cr.stroke();
            }
            QueueIcon::ArrowUp => {
                cr.set_line_width(1.7);
                cr.move_to(8.0, 13.0);
                cr.line_to(8.0, 3.0);
                cr.move_to(4.0, 7.0);
                cr.line_to(8.0, 3.0);
                cr.line_to(12.0, 7.0);
                let _ = cr.stroke();
            }
            QueueIcon::Pencil => {
                cr.set_line_width(1.4);
                cr.move_to(3.0, 13.0);
                cr.line_to(3.7, 10.0);
                cr.line_to(11.2, 2.5);
                cr.line_to(13.5, 4.8);
                cr.line_to(6.0, 12.3);
                cr.close_path();
                let _ = cr.stroke();
            }
            QueueIcon::Xmark => {
                cr.set_line_width(1.65);
                cr.move_to(4.0, 4.0);
                cr.line_to(12.0, 12.0);
                cr.move_to(12.0, 4.0);
                cr.line_to(4.0, 12.0);
                let _ = cr.stroke();
            }
            QueueIcon::ChevronDown => {
                cr.set_line_width(1.6);
                cr.move_to(3.5, 5.5);
                cr.line_to(8.0, 10.5);
                cr.line_to(12.5, 5.5);
                let _ = cr.stroke();
            }
        }
        let _ = cr.restore();
    });
    area
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(id: u64, revision: u64, send_now: u8) -> AgentQueueRow {
        AgentQueueRow {
            id,
            revision,
            label: format!("#{id}").into_bytes(),
            preview: b"hello".to_vec(),
            send_now,
            ..AgentQueueRow::default()
        }
    }

    #[test]
    fn single_line_preview_joins_trimmed_non_empty_lines() {
        assert_eq!(
            single_line_preview("  first line \n\n  second line  \nthird"),
            "first line second line third"
        );
        assert_eq!(single_line_preview("   \n  "), "");
    }

    #[test]
    fn collapsed_only_when_unfocused_pending_no_removed_and_no_empty() {
        let mut q = GuiAgentQueue {
            visible: 1,
            focused: 0,
            pending: vec![row(1, 10, 1)],
            ..GuiAgentQueue::default()
        };
        assert!(is_collapsed(&q));

        q.focused = 1;
        assert!(!is_collapsed(&q));

        q.focused = 0;
        q.removed.push(row(2, 11, 0));
        assert!(!is_collapsed(&q));

        q.removed.clear();
        q.empty.title = b"Nothing queued".to_vec();
        assert!(!is_collapsed(&q));
    }

    #[test]
    fn empty_capsule_when_empty_title_without_pending_or_removed() {
        let mut q = GuiAgentQueue {
            visible: 1,
            focused: 1,
            empty: EmptyList {
                title: b"Nothing queued".to_vec(),
                ..EmptyList::default()
            },
            ..GuiAgentQueue::default()
        };
        assert!(is_empty_capsule(&q));

        q.removed.push(row(2, 11, 0));
        assert!(!is_empty_capsule(&q));

        q.removed.clear();
        q.pending.push(row(1, 10, 1));
        assert!(!is_empty_capsule(&q));
    }

    #[test]
    fn hint_and_row_requests_match_macos_contract() {
        let r1 = row(1, 10, 1);
        let r2 = row(2, 20, 0);
        let r_rem = row(9, 90, 0);
        let queue = GuiAgentQueue {
            visible: 1,
            focused: 1,
            workspace_id: 7,
            record_id: b"conv-1".to_vec(),
            selected_id: 1,
            pending: vec![r1.clone(), r2.clone()],
            removed: vec![r_rem.clone()],
            ..GuiAgentQueue::default()
        };

        assert_eq!(
            request_for_hint(&queue, WireQueueAction::SendNow),
            Some(AgentQueueAction::SendNow {
                workspace_id: 7,
                record_id: b"conv-1".to_vec(),
                row: QueueRow {
                    id: 1,
                    revision: 10
                },
            })
        );
        assert_eq!(
            request_for_hint(&queue, WireQueueAction::PasteAfter),
            Some(AgentQueueAction::PasteAfter {
                workspace_id: 7,
                record_id: b"conv-1".to_vec(),
                beside: Some(QueueRow {
                    id: 1,
                    revision: 10
                }),
                removed: QueueRow {
                    id: 9,
                    revision: 90
                },
            })
        );

        // SendNow on row 2 (send_now == 0) is disallowed, while Edit/Remove still target row 2.
        assert_eq!(request_for_row(&queue, WireQueueAction::SendNow, &r2), None);
        assert_eq!(
            request_for_row(&queue, WireQueueAction::Edit, &r2),
            Some(AgentQueueAction::Edit {
                workspace_id: 7,
                record_id: b"conv-1".to_vec(),
                row: QueueRow {
                    id: 2,
                    revision: 20
                },
            })
        );
    }
}
