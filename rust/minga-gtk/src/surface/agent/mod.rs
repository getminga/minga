//! The agent surfaces: the conversation, transcript, and outbox queue (`SurfaceKind::AgentChat` /
//! `AgentQueue`), Agent Help (`SurfaceKind::AgentHelp`), and Subagent Peek (`SurfaceKind::SubagentPeek`).

pub mod activity_rail;
pub mod drop;
pub mod help;
pub mod image_preview;
pub mod inline_code;
pub mod markdown;
pub mod pane_label;
pub mod queue;
pub mod subagent_peek;
pub mod tool_card;
pub mod transcript;

use std::cell::{Cell, RefCell};
use std::path::{Path, PathBuf};
use std::rc::Rc;

use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk::{gdk, gio, glib, graphene};
use gtk4 as gtk;
use minga_model::conversation::{Chat, HeldTranscript};
use minga_model::design_tokens::ColorRole;
use minga_wire::generated::messages::{GuiAgentChatPaneTarget, GuiInlineObjectPreview, Rect};
use minga_wire::hand::gui_drop_result::GuiDropResult;
use minga_wire::hand::gui_split_separators::GuiSplitSeparators;
use minga_wire::outbound::{DropTarget, GuiAction};

use crate::assets::AssetCache;
use crate::editor::columns::checked_text;
use crate::editor::{CellMetrics, EditorTheme, EditorView, FontSpec, GridSize, Preedit};
use crate::style::{RoleColors, metrics};
use crate::surface::agent_approval_card::AgentApprovalCard;
use crate::surface::agent_completion::CompletionPopup;
use crate::surface::agent_composer::{AgentComposer, is_composer_visible};
use crate::surface::agent_question_card::AgentQuestionCard;
use crate::surface::drawers::{ListBanner, conversation_banner};
use crate::surface::editor::fit as fit_editor_grid;
use crate::surface::fallback::Placeholder;
use crate::surface::{IntentSink, Presented, Surface, SurfaceKind};

use drop::{
    ConversationDropOverlay, ConversationDropPreview, DroppedCandidate, conversation_drop_formats,
    preferred_raw_image_mime, read_stream_capped, suggested_name_from_uri,
    validate_raw_image_bytes,
};
use help::AgentHelpSurface;
use pane_label::{LifecycleBanner, PaneLabel};
use queue::AgentQueueView;
use subagent_peek::SubagentPeekSurface;
pub use transcript::ApprovalCardHook;
use transcript::{ReadingColumn, TranscriptView};

/// Surface registry ID for `agent_chat_content` (`MingaEditor.Layout.SurfaceRegistry`).
pub const SURFACE_ID_AGENT_CHAT_CONTENT: u16 = 4;

/// The top-level overlay surfaces this module owns (`AgentQueue` mounts inside `AgentChatSurface::queue_slot()`).
/// Ordered bottom-to-top for `gtk::Overlay`: `AgentHelp` sits above `SubagentPeek` and `AgentChat`.
pub const KINDS: [SurfaceKind; 3] = [
    SurfaceKind::AgentChat,
    SurfaceKind::SubagentPeek,
    SurfaceKind::AgentHelp,
];

/// Computed pixel rectangles for the conversation pane label and body.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ChatLayout {
    pub label: Option<(i32, i32, i32, i32)>,
    pub body: (i32, i32, i32, i32),
    pub is_split: bool,
}

/// Converts a BEAM `SurfacePlacement` rect (in editor cells/rows) into pixel allocations,
/// matching `EditorSurface::place_panes` and macOS `ConversationPaneGeometry.frame`.
pub fn compute_layout(
    placement: Option<Rect>,
    has_label_row: bool,
    metrics: CellMetrics,
    grid: GridSize,
    avail_w: i32,
    avail_h: i32,
) -> ChatLayout {
    compute_layout_with_separators(
        placement,
        has_label_row,
        metrics,
        grid,
        avail_w,
        avail_h,
        None,
    )
}

/// Variant of [`compute_layout`] that also applies horizontal split-separator half-row adjustments.
pub fn compute_layout_with_separators(
    placement: Option<Rect>,
    has_label_row: bool,
    metrics: CellMetrics,
    grid: GridSize,
    avail_w: i32,
    avail_h: i32,
    separators: Option<&GuiSplitSeparators>,
) -> ChatLayout {
    let avail_w = avail_w.max(1);
    let avail_h = avail_h.max(1);
    let header_cap = metrics::pane_header::HEIGHT_PX as i32;

    match placement {
        Some(r) if r.width > 0 && r.height > 0 => {
            let x = (f64::from(r.col) * metrics.cell_w).round() as i32;
            let end_col = u32::from(r.col) + u32::from(r.width);
            let end_row = u32::from(r.row) + u32::from(r.height);
            let has_top_sep = separators.is_some_and(|seps| {
                seps.horizontals.iter().any(|h| {
                    u32::from(h.row) + 1 == u32::from(r.row)
                        && h.col <= r.col
                        && u32::from(h.col) + u32::from(h.width) >= end_col
                })
            });
            let y = if has_top_sep {
                ((f64::from(r.row) - 0.5) * metrics.pitch).round() as i32
            } else {
                (f64::from(r.row) * metrics.pitch).round() as i32
            };
            let right = if end_col >= u32::from(grid.cols) {
                avail_w
            } else {
                (f64::from(end_col) * metrics.cell_w).round() as i32
            };
            let has_bottom_sep = separators.is_some_and(|seps| {
                seps.horizontals.iter().any(|h| {
                    u32::from(h.row) == end_row
                        && h.col <= r.col
                        && u32::from(h.col) + u32::from(h.width) >= end_col
                })
            });
            let bottom = if has_bottom_sep {
                ((f64::from(end_row) + 0.5) * metrics.pitch).round() as i32
            } else if end_row >= u32::from(grid.rows) {
                avail_h
            } else {
                (f64::from(end_row) * metrics.pitch).round() as i32
            };
            let w = (right.min(avail_w) - x).max(1);
            let h = (bottom.min(avail_h) - y).max(1);
            let is_split = r.col > 0;

            if has_label_row {
                let label_h = header_cap.min(h);
                ChatLayout {
                    label: Some((x, y, w, label_h)),
                    body: (x, y + label_h, w, (h - label_h).max(1)),
                    is_split,
                }
            } else {
                ChatLayout {
                    label: None,
                    body: (x, y, w, h),
                    is_split,
                }
            }
        }
        _ => {
            if has_label_row {
                let label_h = header_cap.min(avail_h);
                ChatLayout {
                    label: Some((0, 0, avail_w, label_h)),
                    body: (0, label_h, avail_w, (avail_h - label_h).max(1)),
                    is_split: false,
                }
            } else {
                ChatLayout {
                    label: None,
                    body: (0, 0, avail_w, avail_h),
                    is_split: false,
                }
            }
        }
    }
}

mod frame_imp {
    use super::*;

    #[derive(Default)]
    pub struct AgentChatFrame {
        pub(super) pane_label: RefCell<Option<gtk::Widget>>,
        pub(super) body_box: RefCell<Option<gtk::Widget>>,
        pub(super) placement: RefCell<Option<Rect>>,
        pub(super) split_separators: RefCell<Option<GuiSplitSeparators>>,
        pub(super) pane_metrics: RefCell<Option<(CellMetrics, Option<GridSize>)>>,
        pub(super) has_label_row: Cell<bool>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for AgentChatFrame {
        const NAME: &'static str = "MingaAgentChatFrame";
        type Type = super::AgentChatFrame;
        type ParentType = gtk::Widget;

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-agent-chat-frame");
        }
    }

    impl ObjectImpl for AgentChatFrame {
        fn dispose(&self) {
            while let Some(child) = self.obj().first_child() {
                child.unparent();
            }
        }
    }

    impl WidgetImpl for AgentChatFrame {
        fn request_mode(&self) -> gtk::SizeRequestMode {
            gtk::SizeRequestMode::ConstantSize
        }

        fn measure(&self, _orientation: gtk::Orientation, _for_size: i32) -> (i32, i32, i32, i32) {
            (0, 0, -1, -1)
        }

        fn contains(&self, x: f64, y: f64) -> bool {
            let point = graphene::Point::new(x as f32, y as f32);
            if let Some(label) = self.pane_label.borrow().as_ref()
                && label.is_visible()
                && label
                    .compute_bounds(&*self.obj())
                    .is_some_and(|bounds| bounds.contains_point(&point))
            {
                return true;
            }
            let Some(body) = self.body_box.borrow().clone() else {
                return false;
            };
            if !body.is_visible() {
                return false;
            }
            body.compute_bounds(&*self.obj())
                .is_some_and(|bounds| bounds.contains_point(&point))
        }

        fn size_allocate(&self, width: i32, height: i32, _baseline: i32) {
            let obj = self.obj();
            let (metrics, grid_opt) = match *self.pane_metrics.borrow() {
                Some((m, g)) => (m, g),
                None => (
                    CellMetrics::measure(&obj.pango_context(), &FontSpec::default()),
                    None,
                ),
            };
            let grid = grid_opt
                .unwrap_or_else(|| fit_editor_grid(f64::from(width), f64::from(height), &metrics));

            let layout = compute_layout_with_separators(
                self.placement.borrow().clone(),
                self.has_label_row.get(),
                metrics,
                grid,
                width,
                height,
                self.split_separators.borrow().as_ref(),
            );

            if let Some(label_widget) = self.pane_label.borrow().as_ref() {
                if label_widget.has_css_class("minga-agent-split-pane") {
                    label_widget.remove_css_class("minga-agent-split-pane");
                }
                if let Some((lx, ly, lw, lh)) = layout.label {
                    let _ = label_widget.measure(gtk::Orientation::Horizontal, -1);
                    let _ = label_widget.measure(gtk::Orientation::Vertical, lw);
                    label_widget.size_allocate(&gtk::Allocation::new(lx, ly, lw, lh), -1);
                } else {
                    label_widget.size_allocate(&gtk::Allocation::new(0, 0, 0, 0), -1);
                }
            }

            if let Some(body) = self.body_box.borrow().as_ref() {
                let (bx, by, bw, bh) = layout.body;
                if layout.is_split && !body.has_css_class("minga-agent-split-pane") {
                    body.add_css_class("minga-agent-split-pane");
                } else if !layout.is_split && body.has_css_class("minga-agent-split-pane") {
                    body.remove_css_class("minga-agent-split-pane");
                }
                let _ = body.measure(gtk::Orientation::Horizontal, -1);
                let _ = body.measure(gtk::Orientation::Vertical, bw);
                body.size_allocate(&gtk::Allocation::new(bx, by, bw, bh), -1);
            }
        }
    }
}

glib::wrapper! {
    pub struct AgentChatFrame(ObjectSubclass<frame_imp::AgentChatFrame>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl AgentChatFrame {
    pub fn new(pane_label: &gtk::Widget, body_box: &gtk::Widget) -> AgentChatFrame {
        let obj: AgentChatFrame = glib::Object::new();
        pane_label.set_parent(&obj);
        body_box.set_parent(&obj);
        let imp = obj.imp();
        *imp.pane_label.borrow_mut() = Some(pane_label.clone());
        *imp.body_box.borrow_mut() = Some(body_box.clone());
        obj
    }

    pub fn set_placement(
        &self,
        placement: Option<Rect>,
        has_label_row: bool,
        split_separators: Option<&GuiSplitSeparators>,
    ) {
        let imp = self.imp();
        let next_seps = split_separators.cloned();
        let changed = *imp.placement.borrow() != placement
            || imp.has_label_row.get() != has_label_row
            || *imp.split_separators.borrow() != next_seps;
        *imp.placement.borrow_mut() = placement;
        *imp.split_separators.borrow_mut() = next_seps;
        imp.has_label_row.set(has_label_row);
        if changed {
            self.queue_allocate();
        }
    }

    pub fn pane_width_px(&self, placement: Option<&Rect>) -> i32 {
        let Some(r) = placement else {
            return self.width();
        };
        if r.width == 0 {
            return self.width();
        }
        let imp = self.imp();
        let cell_w = imp.pane_metrics.borrow().map_or_else(
            || CellMetrics::measure(&self.pango_context(), &FontSpec::default()).cell_w,
            |(m, _)| m.cell_w,
        );
        (f64::from(r.width) * cell_w).round() as i32
    }

    pub fn set_pane_metrics(&self, metrics: CellMetrics, grid: Option<GridSize>) {
        let imp = self.imp();
        let changed = *imp.pane_metrics.borrow() != Some((metrics, grid));
        *imp.pane_metrics.borrow_mut() = Some((metrics, grid));
        if changed {
            self.queue_allocate();
        }
    }
}

/// Whether the current turn is active (`AgentStatus.hasActiveTurn`: thinking `1`, tool_executing `2`, approval_waiting `5`).
pub fn has_active_turn(status: u8) -> bool {
    matches!(status, 1 | 2 | 5)
}

/// Native GTK4 Agent Conversation surface (`SurfaceKind::AgentChat`).
pub struct AgentChatSurface {
    frame: AgentChatFrame,
    pane_label: PaneLabel,
    conversation_overlay: gtk::Overlay,
    body_box: gtk::Box,
    drop_overlay: Rc<ConversationDropOverlay>,
    lifecycle: LifecycleBanner,
    transcript: Rc<TranscriptView>,
    queue_slot: gtk::Box,
    queue: Rc<AgentQueueView>,
    question_slot: gtk::Box,
    question: AgentQuestionCard,
    composer_slot: gtk::Box,
    composer: Rc<AgentComposer>,
    footer_banner: ListBanner,
    completion: CompletionPopup,
    sink: IntentSink,
    last_chat: RefCell<Chat>,
    drop_context: Rc<RefCell<ConversationDropContext>>,
    asset_cache: RefCell<AssetCache>,
    queue_cache_listener: RefCell<Option<(AssetCache, u64)>>,
}

/// Release-time identity of the active conversation, captured when a drop is released and checked when asynchronous GTK drop reads finish so late results never attach to a different conversation.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ConversationDropContext {
    open: bool,
    epoch_seq: u64,
    transcript_epoch: Option<u32>,
    pane_window_id: Option<u16>,
    session_started_at_unix_ms: u64,
    sticky_session_id: Option<Vec<u8>>,
}

impl ConversationDropContext {
    fn update(
        &mut self,
        chat: &Chat,
        transcript: &HeldTranscript,
        pane_target: Option<&GuiAgentChatPaneTarget>,
    ) {
        self.update_fields(
            chat.visible && chat.lifecycle.is_none(),
            transcript.seeded().then_some(transcript.epoch()),
            pane_target.map(|t| t.window_id),
            chat.session_started_at_unix_ms,
            chat_session_id(chat),
        );
    }

    fn update_fields(
        &mut self,
        now_open: bool,
        transcript_epoch: Option<u32>,
        pane_window_id: Option<u16>,
        session_started_at_unix_ms: u64,
        session_id: Option<Vec<u8>>,
    ) {
        if !now_open {
            if self.open {
                self.epoch_seq = self.epoch_seq.wrapping_add(1);
            }
            self.open = false;
            self.transcript_epoch = None;
            self.pane_window_id = None;
            self.session_started_at_unix_ms = 0;
            self.sticky_session_id = None;
            return;
        }
        let session_switched = matches!(
            (&self.sticky_session_id, &session_id),
            (Some(prev), Some(next)) if prev != next
        );
        let switched = self.open
            && (self.transcript_epoch != transcript_epoch
                || self.pane_window_id != pane_window_id
                || self.session_started_at_unix_ms != session_started_at_unix_ms
                || session_switched);
        if switched {
            self.epoch_seq = self.epoch_seq.wrapping_add(1);
            self.sticky_session_id = None;
        }
        self.open = true;
        self.transcript_epoch = transcript_epoch;
        self.pane_window_id = pane_window_id;
        self.session_started_at_unix_ms = session_started_at_unix_ms;
        if let Some(sid) = session_id {
            self.sticky_session_id = Some(sid);
        }
    }

    fn reset_connection(&mut self) {
        self.epoch_seq = self.epoch_seq.wrapping_add(1);
        self.sticky_session_id = None;
    }

    /// Returns true when the current conversation still matches the conversation captured at drop release.
    pub fn matches_release(&self, release: &Self) -> bool {
        release.open
            && self.open
            && self.epoch_seq == release.epoch_seq
            && self.transcript_epoch == release.transcript_epoch
            && self.pane_window_id == release.pane_window_id
            && self.session_started_at_unix_ms == release.session_started_at_unix_ms
            && match (&release.sticky_session_id, &self.sticky_session_id) {
                (Some(a), Some(b)) => a == b,
                (None, Some(_)) => true,
                (Some(_), None) => false,
                (None, None) => true,
            }
    }
}

fn chat_session_id(chat: &Chat) -> Option<Vec<u8>> {
    chat.stop_target
        .as_ref()
        .map(|t| &t.session_id)
        .or_else(|| chat.queue_target.as_ref().map(|t| &t.session_id))
        .or_else(|| chat.continue_target.as_ref().map(|t| &t.session_id))
        .filter(|id| !id.is_empty())
        .cloned()
}

#[derive(Default)]
struct ActiveDrag {
    drop: Option<glib::WeakRef<gdk::Drop>>,
    preview: Option<ConversationDropPreview>,
}

impl AgentChatSurface {
    pub fn new(sink: IntentSink) -> AgentChatSurface {
        let pane_label = PaneLabel::new(sink.clone());
        let body_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .vexpand(true)
            .css_classes(["minga-agent-chat"])
            .build();
        body_box.update_property(&[gtk::accessible::Property::Label("Agent conversation")]);

        let drop_overlay = Rc::new(ConversationDropOverlay::new());
        let lifecycle = LifecycleBanner::new(sink.clone());
        let transcript = TranscriptView::new(sink.clone());
        transcript.set_approval_details_hook(Rc::new(
            |_msg_id, card, details, actions_enabled, sink| {
                let view = AgentApprovalCard::new(sink.clone());
                view.set_card_with_details(card, details, actions_enabled);
                view.widget()
            },
        ));

        // Named mount slots for Wave 4C (`queue_slot`), Wave 4A-3 (`question_slot`),
        // and Wave 4A-2 (`composer_slot`). Hidden until populated.
        let queue_slot = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .visible(false)
            .build();
        let queue = Rc::new(AgentQueueView::new(sink.clone()));
        queue_slot.append(&queue.widget());
        let question_slot = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .vexpand(false)
            .margin_bottom(metrics::spacing::XS as i32)
            .visible(false)
            .build();
        let question = AgentQuestionCard::new(sink.clone());
        question_slot.append(&question.widget());
        let composer_slot = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .visible(false)
            .build();

        let composer = Rc::new(AgentComposer::new(sink.clone()));
        let composer_weak = Rc::downgrade(&composer);
        transcript.set_scratch_move_focus_return(Rc::new(move || {
            if let Some(composer) = composer_weak.upgrade() {
                composer.editor_view().grab_focus();
            }
        }));
        let completion = CompletionPopup::new(sink.clone());
        composer_slot.append(&composer.widget());

        let max_w = metrics::conversation::READING_MAX_WIDTH_PX as i32;
        let inset = metrics::spacing::XL as i32;

        let lifecycle_column = ReadingColumn::new(max_w, inset);
        lifecycle_column.set_child(&lifecycle.widget());
        let queue_column = ReadingColumn::new(max_w, inset);
        queue_column.set_child(&queue_slot);
        let question_column = ReadingColumn::new(max_w, inset);
        question_column.set_child(&question_slot);
        let composer_column = ReadingColumn::new(max_w, inset);
        composer_column.set_child(&composer_slot);
        let footer_banner = ListBanner::new(sink.clone(), true);
        footer_banner
            .button
            .add_css_class("minga-agent-peek-footer");
        let footer_column = ReadingColumn::new(max_w, inset);
        footer_column.set_child(&footer_banner.button);

        // Keep lifecycle, transcript, queue, and question slots inside an Overlay above
        // `composer_slot` so the completion popup and drag caption float directly over the
        // composer's top edge without shifting layout.
        let upper_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .vexpand(true)
            .build();
        upper_box.append(&lifecycle_column);
        upper_box.append(&transcript.widget());
        upper_box.append(&queue_column);
        upper_box.append(&question_column);

        let upper_overlay = gtk::Overlay::builder().hexpand(true).vexpand(true).build();
        upper_overlay.set_child(Some(&upper_box));

        let completion_column = ReadingColumn::new(max_w, inset);
        completion_column.set_child(&completion.widget());
        completion_column.set_valign(gtk::Align::End);
        completion_column.set_halign(gtk::Align::Fill);
        completion_column.set_margin_bottom(metrics::spacing::SM as i32);
        upper_overlay.add_overlay(&completion_column);
        upper_overlay.add_overlay(drop_overlay.caption_widget());

        body_box.append(&upper_overlay);
        body_box.append(&composer_column);
        body_box.append(&footer_column);

        // Wrap ONLY the conversation body in an overlay so drag outlines and `:drop(active)`
        // never leak onto editor panes beside or behind the conversation.
        let conversation_overlay = gtk::Overlay::builder()
            .hexpand(true)
            .vexpand(true)
            .css_classes(["minga-agent-chat-overlay"])
            .build();
        conversation_overlay.set_child(Some(&body_box));
        conversation_overlay.add_overlay(drop_overlay.outline_widget());

        let drop_context = Rc::new(RefCell::new(ConversationDropContext::default()));
        install_conversation_drop_target(
            &conversation_overlay,
            &drop_overlay,
            &composer,
            &drop_context,
            sink.clone(),
        );

        let frame =
            AgentChatFrame::new(&pane_label.widget(), &conversation_overlay.clone().upcast());
        frame.set_visible(false);
        frame.set_can_target(false);

        let surface = AgentChatSurface {
            frame,
            pane_label,
            conversation_overlay,
            body_box,
            drop_overlay,
            lifecycle,
            transcript,
            queue_slot,
            queue,
            question_slot,
            question,
            composer_slot,
            composer,
            footer_banner,
            completion,
            sink,
            last_chat: RefCell::new(Chat::default()),
            drop_context,
            asset_cache: RefCell::new(AssetCache::new()),
            queue_cache_listener: RefCell::new(None),
        };
        let default_cache = surface.asset_cache.borrow().clone();
        surface.set_asset_cache(default_cache);
        surface
    }

    pub fn widget(&self) -> gtk::Widget {
        self.frame.clone().upcast()
    }

    pub fn is_open(&self) -> bool {
        self.frame.is_visible()
    }

    pub fn queue_slot(&self) -> &gtk::Box {
        &self.queue_slot
    }

    pub fn queue(&self) -> &AgentQueueView {
        &self.queue
    }

    pub fn question_slot(&self) -> &gtk::Box {
        &self.question_slot
    }

    pub fn question_card(&self) -> &AgentQuestionCard {
        &self.question
    }

    pub fn composer_slot(&self) -> &gtk::Box {
        &self.composer_slot
    }

    pub fn set_approval_hook(&self, hook: ApprovalCardHook) {
        self.transcript.set_approval_hook(hook);
    }

    /// Overrides the clock used for elapsed session and running-tool timers in tests and captures.
    pub fn set_reference_now_unix_ms(&self, now_ms: Option<u64>) {
        self.pane_label.set_reference_now_unix_ms(now_ms);
        self.transcript.set_reference_now_unix_ms(now_ms);
    }

    pub fn set_pane_metrics(&self, metrics: CellMetrics, grid: Option<GridSize>) {
        self.frame.set_pane_metrics(metrics, grid);
    }

    pub fn transcript_view(&self) -> &Rc<TranscriptView> {
        &self.transcript
    }

    pub fn pane_label(&self) -> &PaneLabel {
        &self.pane_label
    }

    pub fn lifecycle_banner(&self) -> &LifecycleBanner {
        &self.lifecycle
    }

    pub fn body_box(&self) -> &gtk::Box {
        &self.body_box
    }

    pub fn composer(&self) -> &AgentComposer {
        &self.composer
    }

    pub fn completion(&self) -> &CompletionPopup {
        &self.completion
    }

    pub fn drop_overlay(&self) -> &ConversationDropOverlay {
        &self.drop_overlay
    }

    /// Connects the shared asset cache to the composer, transcript, and queue.
    pub fn set_asset_cache(&self, cache: AssetCache) {
        *self.asset_cache.borrow_mut() = cache.clone();
        self.composer.set_asset_cache(cache.clone());
        self.transcript.set_asset_cache(cache.clone());
        self.queue.set_asset_cache(cache.clone());
        let queue_weak = Rc::downgrade(&self.queue);
        let listener_id = cache.connect_changed(move |_| {
            if let Some(queue) = queue_weak.upgrade() {
                queue.refresh_assets();
            }
        });
        if let Some((old_cache, old_id)) = self
            .queue_cache_listener
            .borrow_mut()
            .replace((cache, listener_id))
        {
            old_cache.disconnect_changed(old_id);
        }
    }

    /// Drives the conversation drag preview for file paths (used by tests and visual captures).
    pub fn preview_drop_paths(
        &self,
        paths: &[&Path],
        over_composer_point: Option<(f64, f64)>,
    ) -> ConversationDropPreview {
        let preview = ConversationDropPreview::from_paths(paths);
        self.apply_drag_preview(preview.clone(), over_composer_point);
        preview
    }

    /// Drives the conversation drag preview for raw image data (used by tests and visual captures).
    pub fn preview_drop_raw_image(
        &self,
        suggested_name: Option<&str>,
        over_composer_point: Option<(f64, f64)>,
    ) -> ConversationDropPreview {
        let preview = ConversationDropPreview::raw_image(suggested_name.map(str::to_string));
        self.apply_drag_preview(preview.clone(), over_composer_point);
        preview
    }

    fn apply_drag_preview(
        &self,
        preview: ConversationDropPreview,
        over_composer_point: Option<(f64, f64)>,
    ) {
        let attaches = preview.attaches_anything();
        self.drop_overlay.show(preview);
        if !attaches {
            self.composer.editor_view().clear_drop_caret();
        } else if let Some((ex, ey)) = over_composer_point {
            self.composer.editor_view().set_drop_caret_at_point(ex, ey);
        } else {
            self.composer.show_cursor_drop_caret();
        }
    }

    /// Clears active drag outline, caption, and drop caret.
    pub fn clear_drop_feedback(&self) {
        self.drop_overlay.clear();
        self.composer.editor_view().clear_drop_caret();
    }

    /// Notice spoken when a transcript drop cannot resolve the composer's cursor (for example when a long draft is scrolled away from its cursor).
    const UNRESOLVED_CURSOR_DROP_NOTICE: &'static str =
        "Not attached: scroll the draft back to its cursor or drop directly in the composer";

    /// Commits a local file drop onto the conversation (composer point or transcript).
    pub fn commit_drop_paths(
        &self,
        paths: &[&Path],
        over_composer_point: Option<(f64, f64)>,
    ) -> bool {
        let preview = ConversationDropPreview::from_paths(paths);
        let target = self.resolve_drop_target(over_composer_point);
        self.clear_drop_feedback();
        if !preview.attaches_anything() {
            return false;
        }
        let Some(target) = target else {
            if self.drop_context.borrow().open {
                self.drop_overlay.flash_refusal();
                self.conversation_overlay.announce(
                    Self::UNRESOLVED_CURSOR_DROP_NOTICE,
                    gtk::AccessibleAnnouncementPriority::High,
                );
            }
            return false;
        };
        let drop_id = self.drop_overlay.next_drop_id(true);
        let encoded: Vec<Vec<u8>> = paths
            .iter()
            .map(|p| p.as_os_str().as_encoded_bytes().to_vec())
            .collect();
        self.sink.action(GuiAction::DropFiles {
            drop_id,
            target,
            paths: encoded,
        })
    }

    /// Commits a raw image data drop onto the conversation (enforcing the 25 MB cap).
    pub fn commit_drop_raw_image(
        &self,
        media_type: &str,
        suggested_name: &str,
        source_label: &str,
        data: &[u8],
        over_composer_point: Option<(f64, f64)>,
    ) -> bool {
        let target = self.resolve_drop_target(over_composer_point);
        self.clear_drop_feedback();
        let Some(target) = target else {
            if self.drop_context.borrow().open {
                self.drop_overlay.flash_refusal();
                self.conversation_overlay.announce(
                    Self::UNRESOLVED_CURSOR_DROP_NOTICE,
                    gtk::AccessibleAnnouncementPriority::High,
                );
            }
            return false;
        };
        if let Err(msg) = validate_raw_image_bytes(data, suggested_name) {
            self.drop_overlay.flash_refusal();
            self.conversation_overlay
                .announce(&msg, gtk::AccessibleAnnouncementPriority::High);
            self.sink.log_message(1, &msg);
            return false;
        }
        let drop_id = self.drop_overlay.next_drop_id(true);
        self.sink.action(GuiAction::DropImageData {
            drop_id,
            target,
            media_type: media_type.as_bytes().to_vec(),
            suggested_name: suggested_name.as_bytes().to_vec(),
            source_label: source_label.as_bytes().to_vec(),
            data: data.to_vec(),
        })
    }

    /// Snapshots the active conversation identity so async clipboard reads can reject target drift.
    pub fn drop_context_snapshot(&self) -> ConversationDropContext {
        self.drop_context.borrow().clone()
    }

    /// Commits a clipboard-pasted raw image only if the initiating conversation and composer target still match.
    pub fn commit_pasted_raw_image(
        &self,
        release_ctx: &ConversationDropContext,
        expected_pos: Option<minga_wire::outbound::TextPosition>,
        media_type: &str,
        data: &[u8],
    ) -> bool {
        if !self.drop_context.borrow().matches_release(release_ctx) {
            return false;
        }
        let current_pos = self.composer.cursor_text_position();
        if current_pos != expected_pos {
            return false;
        }
        let Some(pos) = current_pos else {
            self.drop_overlay.flash_refusal();
            self.conversation_overlay.announce(
                Self::UNRESOLVED_CURSOR_DROP_NOTICE,
                gtk::AccessibleAnnouncementPriority::High,
            );
            return false;
        };
        if let Err(msg) = validate_raw_image_bytes(data, "") {
            self.report_pasted_image_refusal(&msg);
            return false;
        }
        let drop_id = self.drop_overlay.next_drop_id(true);
        self.sink.action(GuiAction::DropImageData {
            drop_id,
            target: DropTarget::Text(pos),
            media_type: media_type.as_bytes().to_vec(),
            suggested_name: Vec::new(),
            source_label: b"clipboard".to_vec(),
            data: data.to_vec(),
        })
    }

    /// Reports a client-side clipboard image refusal without disturbing the existing draft.
    pub fn report_pasted_image_refusal(&self, message: &str) {
        self.drop_overlay.flash_refusal();
        self.conversation_overlay
            .announce(message, gtk::AccessibleAnnouncementPriority::High);
        self.sink.log_message(1, message);
    }

    fn resolve_drop_target(&self, over_composer_point: Option<(f64, f64)>) -> Option<DropTarget> {
        if let Some((ex, ey)) = over_composer_point {
            let (cell, _) = self.composer.editor_view().snapped_cell_at(ex, ey);
            if let Some(pos) = self.composer.text_position_for_cell(cell) {
                return Some(DropTarget::Text(pos));
            }
        }
        self.composer.cursor_text_position().map(DropTarget::Text)
    }

    /// Handles `Effect::DropResult`: refusal flash + accessibility announcement.
    pub fn handle_drop_result(&self, result: &GuiDropResult) {
        self.drop_overlay
            .handle_drop_result(&self.conversation_overlay, result);
    }

    /// Handles `Effect::InlineObjectPreview` (`object_id > 0` opens with focus; `0` dismisses).
    pub fn handle_inline_object_preview(&self, preview: &GuiInlineObjectPreview) {
        if preview.object_id == 0 {
            self.composer.dismiss_inline_object_preview();
        } else {
            let _ = self
                .composer
                .show_inline_object_preview(preview.object_id, true);
        }
    }

    /// Captures the active conversation identity at drop release time (used by async drop tests).
    #[doc(hidden)]
    pub fn capture_drop_context(&self) -> ConversationDropContext {
        self.drop_context.borrow().clone()
    }

    /// Captures the release-time drop target bound to the active composer presentation (used by async drop tests).
    #[doc(hidden)]
    pub fn capture_drop_target(
        &self,
        over_composer_point: Option<(f64, f64)>,
    ) -> Option<DropTarget> {
        if !self.drop_context.borrow().open {
            return None;
        }
        self.resolve_drop_target(over_composer_point)
    }

    /// Completes a pending async file-list drop only if `release_ctx` still matches the active conversation.
    #[doc(hidden)]
    pub fn finish_pending_drop_paths(
        &self,
        release_ctx: &ConversationDropContext,
        paths: &[&Path],
        target: DropTarget,
    ) -> bool {
        if !self.drop_context.borrow().matches_release(release_ctx) {
            return false;
        }
        let preview = ConversationDropPreview::from_paths(paths);
        if !preview.attaches_anything() {
            return false;
        }
        let drop_id = self.drop_overlay.next_drop_id(true);
        let encoded: Vec<Vec<u8>> = paths
            .iter()
            .map(|p| p.as_os_str().as_encoded_bytes().to_vec())
            .collect();
        self.sink.action(GuiAction::DropFiles {
            drop_id,
            target,
            paths: encoded,
        })
    }

    /// Completes a pending async raw-image drop only if `release_ctx` still matches the active conversation.
    #[doc(hidden)]
    pub fn finish_pending_drop_raw_image(
        &self,
        release_ctx: &ConversationDropContext,
        media_type: &str,
        suggested_name: &str,
        source_label: &str,
        data: &[u8],
        target: DropTarget,
    ) -> bool {
        if !self.drop_context.borrow().matches_release(release_ctx) {
            return false;
        }
        if let Err(msg) = validate_raw_image_bytes(data, suggested_name) {
            self.drop_overlay.flash_refusal();
            self.conversation_overlay
                .announce(&msg, gtk::AccessibleAnnouncementPriority::High);
            self.sink.log_message(1, &msg);
            return false;
        }
        let drop_id = self.drop_overlay.next_drop_id(true);
        self.sink.action(GuiAction::DropImageData {
            drop_id,
            target,
            media_type: media_type.as_bytes().to_vec(),
            suggested_name: suggested_name.as_bytes().to_vec(),
            source_label: source_label.as_bytes().to_vec(),
            data: data.to_vec(),
        })
    }

    /// Handles a window-level key press against any open composer, transcript, or queue image preview popover.
    pub fn handle_preview_key(&self, keyval: gdk::Key, mods: gdk::ModifierType) -> bool {
        self.composer.handle_preview_key(keyval, mods)
            || self.transcript.preview_popover().handle_key(keyval, mods)
            || self.queue.preview_popover().handle_key(keyval, mods)
    }

    /// Routes window-level capture keys while the composer's Session Changes popover is open.
    pub fn handle_changes_popover_key(&self, keyval: gdk::Key) -> Option<glib::Propagation> {
        self.composer.handle_changes_popover_key(keyval)
    }

    /// Routes window-level capture keys while the composer's model inspection popover is open.
    pub fn handle_model_popover_key(
        &self,
        keyval: gdk::Key,
        mods: gdk::ModifierType,
    ) -> Option<glib::Propagation> {
        self.composer.handle_model_popover_key(keyval, mods)
    }

    /// Routes window-level capture keys while the composer's model pill holds keyboard focus.
    pub fn handle_model_pill_key(
        &self,
        keyval: gdk::Key,
        mods: gdk::ModifierType,
    ) -> Option<glib::Propagation> {
        if !self.body_box.is_visible() || !self.composer_slot.is_visible() {
            return None;
        }
        self.composer.handle_model_pill_key(keyval, mods)
    }

    /// Clears transient drop/preview state on BEAM reconnect.
    pub fn reset_connection_state(&self) {
        self.drop_context.borrow_mut().reset_connection();
        self.composer.dismiss_inline_object_preview();
        self.transcript.preview_popover().dismiss();
        self.queue.preview_popover().dismiss();
        self.composer.editor_view().reset_inline_interaction();
        self.drop_overlay.reset();
    }

    pub fn set_font(&self, font: FontSpec) {
        self.composer.set_font(font);
    }

    pub fn set_light_theme(&self, is_light: bool) {
        if is_light {
            self.body_box.add_css_class("minga-light-theme");
        } else {
            self.body_box.remove_css_class("minga-light-theme");
        }
    }

    pub fn set_theme(&self, roles: RoleColors, editor_theme: EditorTheme) {
        let surface = roles.get(ColorRole::Surface);
        let surface_rgb =
            (u32::from(surface.0) << 16) | (u32::from(surface.1) << 8) | u32::from(surface.2);
        self.set_light_theme(crate::surface::which_key::is_light_rgb(surface_rgb));
        self.transcript.set_theme(&roles);
        self.queue.set_theme(&roles);
        self.question.set_theme(&roles);
        self.completion
            .set_colors((roles.get(ColorRole::Focus), roles.get(ColorRole::TextMuted)));
        self.composer.set_theme(roles, editor_theme);
    }

    pub fn set_preedit(&self, preedit: Option<Preedit>) {
        self.composer.set_preedit(preedit);
    }

    /// Emits `GuiAction::AgentStopTurn` for the currently committed `stop_target`.
    pub fn stop_turn(&self) -> bool {
        let chat = self.last_chat.borrow();
        let Some(target) = &chat.stop_target else {
            return false;
        };
        self.sink.action(GuiAction::AgentStopTurn {
            session_id: target.session_id.clone(),
            request_id: target.request_id.clone(),
        })
    }

    /// Emits `GuiAction::AgentContinueTurn` for the currently committed `continue_target`.
    pub fn continue_turn(&self) -> bool {
        let chat = self.last_chat.borrow();
        let Some(target) = &chat.continue_target else {
            return false;
        };
        self.sink.action(GuiAction::AgentContinueTurn {
            session_id: target.session_id.clone(),
            request_id: target.request_id.clone(),
        })
    }

    /// Returns the live, visible, sensitive scratch-folder `Move to Project…` button when present.
    pub fn scratch_move_button(&self) -> Option<gtk::Button> {
        if !self.body_box.is_visible() {
            return None;
        }
        self.transcript.scratch_move_button()
    }

    /// Returns the live, visible, sensitive composer model pill when reachable by `F6` panel cycling.
    pub fn model_pill_button(&self) -> Option<gtk::Button> {
        if !self.body_box.is_visible() || !self.composer_slot.is_visible() {
            return None;
        }
        self.composer.model_pill_focus_button()
    }

    /// Returns the live, visible, sensitive composer context pressure cue when reachable by `F6` panel cycling.
    pub fn context_pressure_button(&self) -> Option<gtk::Button> {
        if !self.body_box.is_visible() || !self.composer_slot.is_visible() {
            return None;
        }
        self.composer.context_pressure_focus_button()
    }

    /// Returns the live, visible, sensitive composer working-folder badge when present (including in disconnected chats).
    pub fn working_folder_button(&self) -> Option<gtk::MenuButton> {
        if !self.body_box.is_visible() || !self.composer_slot.is_visible() {
            return None;
        }
        self.composer.working_folder_button()
    }

    /// Returns the live, visible, sensitive send-error recovery button when present (`surface_id = 198`, v157, #6515).
    pub fn error_recovery_button(&self) -> Option<gtk::Button> {
        if !self.body_box.is_visible() {
            return None;
        }
        self.transcript.error_recovery_button()
    }

    /// Returns the switch-project control while a read-only conversation is on screen.
    pub fn peek_footer_button(&self) -> Option<gtk::Button> {
        self.footer_banner
            .button
            .is_visible()
            .then(|| self.footer_banner.button.clone())
    }

    /// Emits `GuiAction::ExecuteCommand` with `name`.
    pub fn execute_command(&self, name: &str) -> bool {
        self.sink.action(GuiAction::ExecuteCommand {
            name: name.as_bytes().to_vec(),
        })
    }

    /// Presents a full published `Presented` frame (conversation, composer, completion, and focus).
    pub fn present_model(&self, model: Presented<'_>) {
        let theme = model.committed.theme();
        if !theme.colors().is_empty() {
            let is_light = theme
                .color(ColorRole::Surface.slot())
                .is_some_and(crate::surface::which_key::is_light_rgb);
            self.set_light_theme(is_light);
            let fallback = RoleColors::default();
            let roles = RoleColors::from_fn(|role| {
                theme
                    .color(role.slot())
                    .map(crate::editor::theme::rgb24)
                    .unwrap_or_else(|| fallback.get(role))
            });
            self.transcript.set_theme(&roles);
            self.queue.set_theme(&roles);
            self.question.set_theme(&roles);
        }
        let conv = model.committed.conversation();
        let peek_banner = conversation_banner(model);
        self.transcript.set_peek_steps(model.chrome.subagent_peek());
        self.transcript.set_apply_enabled(peek_banner.is_none());
        self.transcript
            .set_send_error_recovery(conv.chat().send_error_recovery.as_ref());
        let placement = model.chrome.surface_rect(SURFACE_ID_AGENT_CHAT_CONTENT);
        self.present_conversation_with_chrome(
            conv.chat(),
            conv.transcript(),
            placement,
            model.chrome.agent_pane_target(),
            model.chrome.split_separators(),
        );

        let show_queue = conv.chat().visible && conv.chat().lifecycle.is_none();
        if show_queue
            && let Some(queue) = model.chrome.agent_queue()
            && queue.visible != 0
        {
            self.queue.present(queue);
            self.queue_slot.set_visible(true);
        } else {
            self.queue.clear();
            self.queue_slot.set_visible(false);
        }

        self.footer_banner.present(peek_banner);
        let composer_visible = peek_banner.is_none()
            && (is_composer_visible(conv.chat())
                || (conv.chat().visible && conv.chat().working_folder.is_some()));
        self.composer_slot.set_visible(composer_visible);
        self.composer.present(model);

        if conv.chat().visible {
            self.completion.present(model);
        } else {
            self.completion.present_completion(None, None);
        }

        let question_focused = conv.chat().question.as_ref().is_some_and(|q| q.focused);
        let peek_focused = model
            .chrome
            .subagent_peek()
            .is_some_and(|p| p.panes.first().is_some_and(|pane| pane.flags & 0x01 != 0));
        if conv.chat().visible
            && conv.chat().input_focused
            && composer_visible
            && !question_focused
            && !peek_focused
            && model.chrome.focus().is_some_and(|f| f.surface == 2)
        {
            let view = self.composer.editor_view();
            if let Some(root) = view.root()
                && root
                    .focus()
                    .is_none_or(|f| f.is::<EditorView>() && !f.is_ancestor(&self.question_slot))
                && !view.has_focus()
            {
                view.grab_focus();
            }
        }
    }

    /// Presents committed `Chat`, `HeldTranscript`, and optional `SurfacePlacement` rect.
    pub fn present_conversation(
        &self,
        chat: &Chat,
        transcript: &HeldTranscript,
        placement: Option<Rect>,
    ) {
        self.present_conversation_with_chrome(chat, transcript, placement, None, None);
    }

    /// Presents committed conversation alongside BEAM `PaneTarget` and `GuiSplitSeparators`.
    pub fn present_conversation_with_chrome(
        &self,
        chat: &Chat,
        transcript: &HeldTranscript,
        placement: Option<Rect>,
        pane_target: Option<GuiAgentChatPaneTarget>,
        split_separators: Option<&GuiSplitSeparators>,
    ) {
        *self.last_chat.borrow_mut() = chat.clone();
        self.drop_context
            .borrow_mut()
            .update(chat, transcript, pane_target.as_ref());
        if !chat.visible {
            self.clear_drop_feedback();
            self.composer.dismiss_inline_object_preview();
            self.transcript.preview_popover().dismiss();
            self.queue.preview_popover().dismiss();
            if self.frame.is_visible() {
                self.frame.set_visible(false);
                self.frame.set_can_target(false);
                self.pane_label.update(0, "", None, None, 0, 0);
                self.lifecycle.update(None, 0);
                self.transcript.clear();
            }
            self.transcript.set_peek_steps(None);
            self.transcript.set_pane_target(None);
            self.queue.clear();
            self.queue_slot.set_visible(false);
            self.question.set_question(None, None);
            self.question_slot.set_visible(false);
            return;
        }

        let title = checked_text(&chat.title);
        let available_width_px = self.frame.pane_width_px(placement.as_ref());
        let header_focused = chat
            .pane_label
            .map(|focused| focused || chat.question.as_ref().is_some_and(|q| q.focused));
        let pane_target_for_footer = pane_target.clone();
        self.pane_label.update(
            chat.status,
            title.as_ref(),
            header_focused,
            pane_target,
            available_width_px,
            chat.session_started_at_unix_ms,
        );
        self.lifecycle
            .update(chat.lifecycle.as_ref(), chat.prompt_presentation);

        let turn_active = has_active_turn(chat.status);
        let show_working_tail =
            turn_active && matches!(chat.status, 1 | 2) && chat.question.is_none();
        let actions_enabled = chat.lifecycle.is_none();
        let stop_key_hint = if chat.stop_target.is_some() {
            checked_text(&chat.stop_key_hint)
        } else {
            std::borrow::Cow::Borrowed("")
        };
        let reply_review_key = checked_text(&chat.reply_review_key);
        self.transcript.set_stop_key_hint(stop_key_hint.as_ref());
        self.transcript
            .set_reply_review_key(reply_review_key.as_ref());
        self.transcript
            .set_pane_target(pane_target_for_footer.as_ref());
        self.transcript.set_input_focused(chat.input_focused);
        self.transcript
            .update(transcript, turn_active, show_working_tail, actions_enabled);
        self.transcript.apply_transcript_focus(
            chat.focused_entry_id,
            chat.focused_block_index,
            chat.rail_toggle_entry_id,
            chat.rail_toggle_gen,
            chat.scroll_cmd,
            chat.scroll_gen,
        );

        self.question.set_question(chat.question.as_ref(), None);
        self.question_slot.set_sensitive(actions_enabled);
        self.question_slot.set_visible(chat.question.is_some());

        self.frame.set_can_target(true);
        self.frame.set_visible(true);
        self.frame
            .set_placement(placement, chat.pane_label.is_some(), split_separators);
    }
}

impl Drop for AgentChatSurface {
    fn drop(&mut self) {
        if let Some((cache, id)) = self.queue_cache_listener.borrow_mut().take() {
            cache.disconnect_changed(id);
        }
    }
}

fn map_point_into_composer(
    overlay: &gtk::Overlay,
    composer: &AgentComposer,
    x: f64,
    y: f64,
) -> Option<(f64, f64)> {
    if !composer.is_open() {
        return None;
    }
    let view = composer.editor_view();
    let w = f64::from(view.width());
    let h = f64::from(view.height());
    if w <= 0.0 || h <= 0.0 {
        return None;
    }
    let pt = overlay.compute_point(view, &graphene::Point::new(x as f32, y as f32))?;
    let (ex, ey) = (f64::from(pt.x()), f64::from(pt.y()));
    (ex >= 0.0 && ex <= w && ey >= 0.0 && ey <= h).then_some((ex, ey))
}

fn install_conversation_drop_target(
    overlay: &gtk::Overlay,
    drop_overlay: &Rc<ConversationDropOverlay>,
    composer: &Rc<AgentComposer>,
    drop_context: &Rc<RefCell<ConversationDropContext>>,
    sink: IntentSink,
) {
    let target =
        gtk::DropTargetAsync::new(Some(conversation_drop_formats()), gdk::DragAction::COPY);
    let active_drag = Rc::new(RefCell::new(ActiveDrag::default()));

    target.connect_accept(|_, gdk_drop| {
        let formats = gdk_drop.formats();
        formats.contains_type(gdk::FileList::static_type())
            || formats.contain_mime_type("text/uri-list")
            || preferred_raw_image_mime(&formats).is_some()
            || formats.contains_type(gdk::Texture::static_type())
    });

    let update_motion = {
        let overlay_weak = overlay.downgrade();
        let drop_overlay_weak = Rc::downgrade(drop_overlay);
        let composer_weak = Rc::downgrade(composer);
        let drop_context = Rc::clone(drop_context);
        let active_drag = Rc::clone(&active_drag);
        Rc::new(
            move |gdk_drop: &gdk::Drop, x: f64, y: f64| -> gdk::DragAction {
                let (Some(overlay), Some(drop_overlay), Some(composer)) = (
                    overlay_weak.upgrade(),
                    drop_overlay_weak.upgrade(),
                    composer_weak.upgrade(),
                ) else {
                    return gdk::DragAction::empty();
                };
                if !drop_context.borrow().open || !composer.has_presentation() {
                    drop_overlay.clear();
                    composer.editor_view().clear_drop_caret();
                    return gdk::DragAction::empty();
                }

                let is_same = active_drag
                    .borrow()
                    .drop
                    .as_ref()
                    .and_then(|w| w.upgrade())
                    .is_some_and(|cur| cur == *gdk_drop);

                if !is_same {
                    let formats = gdk_drop.formats();
                    let mut drag = active_drag.borrow_mut();
                    drag.drop = Some(gdk_drop.downgrade());
                    if formats.contains_type(gdk::FileList::static_type())
                        || formats.contain_mime_type("text/uri-list")
                    {
                        let provisional = ConversationDropPreview::raw_image(None);
                        drag.preview = Some(provisional.clone());
                        drop(drag);
                        drop_overlay.show(provisional);

                        let drop_weak = gdk_drop.downgrade();
                        let active_for_cb = Rc::clone(&active_drag);
                        let overlay_for_cb = Rc::downgrade(&drop_overlay);
                        let composer_for_cb = Rc::downgrade(&composer);
                        let has_raw = preferred_raw_image_mime(&formats).is_some()
                            || formats.contains_type(gdk::Texture::static_type());
                        gdk_drop.read_value_async(
                            gdk::FileList::static_type(),
                            glib::Priority::DEFAULT,
                            None::<&gio::Cancellable>,
                            move |res| {
                                let still_active = active_for_cb
                                    .borrow()
                                    .drop
                                    .as_ref()
                                    .and_then(|w| w.upgrade())
                                    .zip(drop_weak.upgrade())
                                    .is_some_and(|(a, b)| a == b);
                                if !still_active {
                                    return;
                                }
                                let Ok(val) = res else {
                                    return;
                                };
                                let Ok(list) = val.get::<gdk::FileList>() else {
                                    return;
                                };
                                let files = list.files();
                                let local_paths: Vec<PathBuf> =
                                    files.iter().filter_map(|f| f.path()).collect();
                                let refined = if !local_paths.is_empty() {
                                    ConversationDropPreview::from_paths(&local_paths)
                                } else {
                                    let name = files
                                        .first()
                                        .and_then(|f| suggested_name_from_uri(&f.uri()));
                                    if has_raw {
                                        ConversationDropPreview::raw_image(name)
                                    } else {
                                        ConversationDropPreview::from_candidates(&[
                                            DroppedCandidate::unsupported(name),
                                        ])
                                    }
                                };
                                let attaches = refined.attaches_anything();
                                active_for_cb.borrow_mut().preview = Some(refined.clone());
                                if let Some(do_ref) = overlay_for_cb.upgrade() {
                                    do_ref.show(refined);
                                }
                                if !attaches && let Some(c) = composer_for_cb.upgrade() {
                                    c.editor_view().clear_drop_caret();
                                }
                            },
                        );
                    } else if preferred_raw_image_mime(&formats).is_some()
                        || formats.contains_type(gdk::Texture::static_type())
                    {
                        let preview = ConversationDropPreview::raw_image(None);
                        drag.preview = Some(preview.clone());
                        drop(drag);
                        drop_overlay.show(preview);
                    } else {
                        let preview = ConversationDropPreview::from_candidates(&[
                            DroppedCandidate::unsupported(None),
                        ]);
                        drag.preview = Some(preview.clone());
                        drop(drag);
                        drop_overlay.show(preview);
                    }
                }

                let accepts = active_drag
                    .borrow()
                    .preview
                    .as_ref()
                    .is_none_or(ConversationDropPreview::attaches_anything);
                if !accepts {
                    composer.editor_view().clear_drop_caret();
                    return gdk::DragAction::empty();
                }
                if let Some((ex, ey)) = map_point_into_composer(&overlay, &composer, x, y) {
                    composer.editor_view().set_drop_caret_at_point(ex, ey);
                } else {
                    composer.show_cursor_drop_caret();
                }
                gdk::DragAction::COPY
            },
        )
    };

    {
        let on_enter = Rc::clone(&update_motion);
        target.connect_drag_enter(move |_, drop, x, y| on_enter(drop, x, y));
    }
    {
        let on_motion = Rc::clone(&update_motion);
        target.connect_drag_motion(move |_, drop, x, y| on_motion(drop, x, y));
    }
    {
        let drop_overlay_weak = Rc::downgrade(drop_overlay);
        let composer_weak = Rc::downgrade(composer);
        let active_drag = Rc::clone(&active_drag);
        target.connect_drag_leave(move |_, _| {
            *active_drag.borrow_mut() = ActiveDrag::default();
            if let Some(do_ref) = drop_overlay_weak.upgrade() {
                do_ref.clear();
            }
            if let Some(c) = composer_weak.upgrade() {
                c.editor_view().clear_drop_caret();
            }
        });
    }
    {
        let overlay_weak = overlay.downgrade();
        let drop_overlay_weak = Rc::downgrade(drop_overlay);
        let composer_weak = Rc::downgrade(composer);
        let drop_context = Rc::clone(drop_context);
        let active_drag = Rc::clone(&active_drag);
        target.connect_drop(move |_, drop, x, y| {
            let (Some(overlay), Some(drop_overlay), Some(composer)) = (
                overlay_weak.upgrade(),
                drop_overlay_weak.upgrade(),
                composer_weak.upgrade(),
            ) else {
                drop.finish(gdk::DragAction::empty());
                return false;
            };

            let release_ctx = drop_context.borrow().clone();
            let attaches = active_drag
                .borrow()
                .preview
                .as_ref()
                .is_none_or(ConversationDropPreview::attaches_anything);
            let target_pos = if release_ctx.open {
                map_point_into_composer(&overlay, &composer, x, y)
                    .map(|(ex, ey)| composer.editor_view().snapped_cell_at(ex, ey).0)
                    .and_then(|cell| composer.text_position_for_cell(cell))
                    .or_else(|| composer.cursor_text_position())
                    .map(DropTarget::Text)
            } else {
                None
            };

            *active_drag.borrow_mut() = ActiveDrag::default();
            drop_overlay.clear();
            composer.editor_view().clear_drop_caret();

            let Some(target_pos) = target_pos else {
                if release_ctx.open && attaches {
                    drop_overlay.flash_refusal();
                    overlay.announce(
                        AgentChatSurface::UNRESOLVED_CURSOR_DROP_NOTICE,
                        gtk::AccessibleAnnouncementPriority::High,
                    );
                }
                drop.finish(gdk::DragAction::empty());
                return false;
            };

            let formats = drop.formats();
            if formats.contains_type(gdk::FileList::static_type())
                || formats.contain_mime_type("text/uri-list")
            {
                let drop_clone = drop.clone();
                let drop_overlay_cb = Rc::clone(&drop_overlay);
                let drop_context_cb = Rc::clone(&drop_context);
                let overlay_cb = overlay.clone();
                let sink_cb = sink.clone();
                drop.read_value_async(
                    gdk::FileList::static_type(),
                    glib::Priority::DEFAULT,
                    None::<&gio::Cancellable>,
                    move |res| {
                        if !drop_context_cb.borrow().matches_release(&release_ctx) {
                            drop_clone.finish(gdk::DragAction::empty());
                            return;
                        }
                        let files = res
                            .ok()
                            .and_then(|v| v.get::<gdk::FileList>().ok())
                            .map(|l| l.files())
                            .unwrap_or_default();
                        let local_paths: Vec<PathBuf> =
                            files.iter().filter_map(|f| f.path()).collect();
                        if !local_paths.is_empty() {
                            let preview = ConversationDropPreview::from_paths(&local_paths);
                            if !preview.attaches_anything() {
                                drop_clone.finish(gdk::DragAction::empty());
                                return;
                            }
                            let drop_id = drop_overlay_cb.next_drop_id(true);
                            let paths = local_paths
                                .iter()
                                .map(|p| p.as_os_str().as_encoded_bytes().to_vec())
                                .collect();
                            let sent = sink_cb.action(GuiAction::DropFiles {
                                drop_id,
                                target: target_pos,
                                paths,
                            });
                            drop_clone.finish(if sent {
                                gdk::DragAction::COPY
                            } else {
                                gdk::DragAction::empty()
                            });
                        } else {
                            let suggested = files
                                .first()
                                .and_then(|f| suggested_name_from_uri(&f.uri()))
                                .unwrap_or_default();
                            extract_and_send_raw_image(
                                drop_clone,
                                target_pos,
                                suggested,
                                release_ctx,
                                drop_context_cb,
                                drop_overlay_cb,
                                overlay_cb,
                                sink_cb,
                            );
                        }
                    },
                );
                return true;
            }

            extract_and_send_raw_image(
                drop.clone(),
                target_pos,
                String::new(),
                release_ctx,
                Rc::clone(&drop_context),
                drop_overlay,
                overlay,
                sink.clone(),
            );
            true
        });
    }

    overlay.add_controller(target);
}

#[allow(clippy::too_many_arguments)]
fn extract_and_send_raw_image(
    drop: gdk::Drop,
    target: DropTarget,
    suggested_name: String,
    release_ctx: ConversationDropContext,
    drop_context: Rc<RefCell<ConversationDropContext>>,
    drop_overlay: Rc<ConversationDropOverlay>,
    announce_widget: gtk::Overlay,
    sink: IntentSink,
) {
    let formats = drop.formats();
    if let Some(mime) = preferred_raw_image_mime(&formats) {
        let drop_clone = drop.clone();
        drop.read_async(
            &[mime],
            glib::Priority::DEFAULT,
            None::<&gio::Cancellable>,
            move |res| {
                if !drop_context.borrow().matches_release(&release_ctx) {
                    drop_clone.finish(gdk::DragAction::empty());
                    return;
                }
                match res {
                    Ok((stream, resolved_mime)) => {
                        let media_type = resolved_mime.to_string();
                        read_stream_capped(stream, move |bytes_res| {
                            if !drop_context.borrow().matches_release(&release_ctx) {
                                drop_clone.finish(gdk::DragAction::empty());
                                return;
                            }
                            match bytes_res {
                                Ok(bytes) => {
                                    finish_raw_image_drop(
                                        &drop_clone,
                                        target,
                                        &media_type,
                                        &suggested_name,
                                        bytes,
                                        &drop_overlay,
                                        &announce_widget,
                                        &sink,
                                    );
                                }
                                Err(_) => {
                                    let msg = "Not attached: could not read dropped image data";
                                    drop_overlay.flash_refusal();
                                    announce_widget
                                        .announce(msg, gtk::AccessibleAnnouncementPriority::High);
                                    sink.log_message(1, msg);
                                    drop_clone.finish(gdk::DragAction::empty());
                                }
                            }
                        });
                    }
                    Err(_) => {
                        drop_clone.finish(gdk::DragAction::empty());
                    }
                }
            },
        );
        return;
    }

    if formats.contains_type(gdk::Texture::static_type()) {
        let drop_clone = drop.clone();
        drop.read_value_async(
            gdk::Texture::static_type(),
            glib::Priority::DEFAULT,
            None::<&gio::Cancellable>,
            move |res| {
                if !drop_context.borrow().matches_release(&release_ctx) {
                    drop_clone.finish(gdk::DragAction::empty());
                    return;
                }
                let Ok(val) = res else {
                    drop_clone.finish(gdk::DragAction::empty());
                    return;
                };
                let Ok(texture) = val.get::<gdk::Texture>() else {
                    drop_clone.finish(gdk::DragAction::empty());
                    return;
                };
                let bytes = texture.save_to_png_bytes().as_ref().to_vec();
                finish_raw_image_drop(
                    &drop_clone,
                    target,
                    "image/png",
                    &suggested_name,
                    bytes,
                    &drop_overlay,
                    &announce_widget,
                    &sink,
                );
            },
        );
        return;
    }

    drop.finish(gdk::DragAction::empty());
}

#[allow(clippy::too_many_arguments)]
fn finish_raw_image_drop(
    drop: &gdk::Drop,
    target: DropTarget,
    media_type: &str,
    suggested_name: &str,
    data: Vec<u8>,
    drop_overlay: &ConversationDropOverlay,
    announce_widget: &gtk::Overlay,
    sink: &IntentSink,
) {
    if let Err(msg) = validate_raw_image_bytes(&data, suggested_name) {
        drop_overlay.flash_refusal();
        announce_widget.announce(&msg, gtk::AccessibleAnnouncementPriority::High);
        sink.log_message(1, &msg);
        drop.finish(gdk::DragAction::empty());
        return;
    }
    let drop_id = drop_overlay.next_drop_id(true);
    let sent = sink.action(GuiAction::DropImageData {
        drop_id,
        target,
        media_type: media_type.as_bytes().to_vec(),
        suggested_name: suggested_name.as_bytes().to_vec(),
        source_label: Vec::new(),
        data,
    });
    drop.finish(if sent {
        gdk::DragAction::COPY
    } else {
        gdk::DragAction::empty()
    });
}

#[derive(Clone)]
enum Inner {
    Chat(Rc<AgentChatSurface>),
    Help(Rc<AgentHelpSurface>),
    SubagentPeek(Rc<SubagentPeekSurface>),
    Placeholder(Rc<Placeholder>),
}

/// Unified `Surface` wrapper for [`KINDS`].
#[derive(Clone)]
pub struct AgentSurface {
    inner: Inner,
}

impl AgentSurface {
    /// One of [`KINDS`].
    pub fn new(kind: SurfaceKind, sink: IntentSink) -> AgentSurface {
        debug_assert!(KINDS.contains(&kind));
        let inner = match kind {
            SurfaceKind::AgentChat => Inner::Chat(Rc::new(AgentChatSurface::new(sink))),
            SurfaceKind::AgentHelp => Inner::Help(Rc::new(AgentHelpSurface::new(sink))),
            SurfaceKind::SubagentPeek => {
                Inner::SubagentPeek(Rc::new(SubagentPeekSurface::new(sink)))
            }
            _ => Inner::Placeholder(Rc::new(Placeholder::new(kind))),
        };
        AgentSurface { inner }
    }

    pub fn as_chat(&self) -> Option<&Rc<AgentChatSurface>> {
        match &self.inner {
            Inner::Chat(chat) => Some(chat),
            _ => None,
        }
    }

    pub fn as_help(&self) -> Option<&Rc<AgentHelpSurface>> {
        match &self.inner {
            Inner::Help(help) => Some(help),
            _ => None,
        }
    }

    pub fn as_subagent_peek(&self) -> Option<&Rc<SubagentPeekSurface>> {
        match &self.inner {
            Inner::SubagentPeek(peek) => Some(peek),
            _ => None,
        }
    }

    pub fn set_pane_metrics(&self, metrics: CellMetrics, grid: Option<GridSize>) {
        match &self.inner {
            Inner::Chat(chat) => chat.set_pane_metrics(metrics, grid),
            Inner::SubagentPeek(peek) => peek.set_pane_metrics(metrics, grid),
            _ => {}
        }
    }

    pub fn set_font(&self, font: FontSpec) {
        if let Inner::Chat(chat) = &self.inner {
            chat.set_font(font);
        }
    }

    pub fn set_theme(&self, roles: RoleColors, editor_theme: EditorTheme) {
        match &self.inner {
            Inner::Chat(chat) => chat.set_theme(roles, editor_theme),
            Inner::SubagentPeek(peek) => peek.set_theme(roles),
            _ => {}
        }
    }

    pub fn set_preedit(&self, preedit: Option<Preedit>) {
        if let Inner::Chat(chat) = &self.inner {
            chat.set_preedit(preedit);
        }
    }

    pub fn set_asset_cache(&self, cache: AssetCache) {
        if let Inner::Chat(chat) = &self.inner {
            chat.set_asset_cache(cache);
        }
    }

    pub fn handle_drop_result(&self, result: &GuiDropResult) {
        if let Inner::Chat(chat) = &self.inner {
            chat.handle_drop_result(result);
        }
    }

    pub fn handle_inline_object_preview(&self, preview: &GuiInlineObjectPreview) {
        if let Inner::Chat(chat) = &self.inner {
            chat.handle_inline_object_preview(preview);
        }
    }

    pub fn reset_connection_state(&self) {
        if let Inner::Chat(chat) = &self.inner {
            chat.reset_connection_state();
        }
    }
}

impl Surface for AgentSurface {
    fn kind(&self) -> SurfaceKind {
        match &self.inner {
            Inner::Chat(_) => SurfaceKind::AgentChat,
            Inner::Help(_) => SurfaceKind::AgentHelp,
            Inner::SubagentPeek(_) => SurfaceKind::SubagentPeek,
            Inner::Placeholder(p) => p.kind(),
        }
    }

    fn widget(&self) -> gtk::Widget {
        match &self.inner {
            Inner::Chat(c) => c.widget(),
            Inner::Help(h) => h.widget(),
            Inner::SubagentPeek(p) => p.widget(),
            Inner::Placeholder(p) => p.widget(),
        }
    }

    fn present(&self, model: Presented<'_>) {
        match &self.inner {
            Inner::Chat(c) => c.present_model(model),
            Inner::Help(h) => h.present(model),
            Inner::SubagentPeek(p) => p.present(model),
            Inner::Placeholder(p) => p.present(model),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compute_layout_places_split_pane_with_32px_jump_bar_inside_top() {
        let metrics = CellMetrics {
            cell_w: 8.0,
            cell_h: 18.0,
            pitch: 20.0,
            baseline: 14.0,
            underline_y: 16.0,
            underline_thickness: 1.0,
            strike_y: 10.0,
            strike_thickness: 1.0,
        };
        let grid = GridSize {
            rows: 30,
            cols: 120,
        };
        let placement = Rect {
            row: 1,
            col: 61,
            width: 59,
            height: 29,
        };
        let layout = compute_layout(Some(placement), true, metrics, grid, 980, 600);
        assert!(layout.is_split);
        assert_eq!(layout.label, Some((488, 20, 492, 32)));
        assert_eq!(layout.body, (488, 52, 492, 548));
    }

    #[test]
    fn compute_layout_fills_window_without_label_when_full_window() {
        let metrics = CellMetrics {
            cell_w: 8.0,
            cell_h: 18.0,
            pitch: 20.0,
            baseline: 14.0,
            underline_y: 16.0,
            underline_thickness: 1.0,
            strike_y: 10.0,
            strike_thickness: 1.0,
        };
        let grid = GridSize {
            rows: 30,
            cols: 120,
        };
        let layout = compute_layout(None, false, metrics, grid, 980, 600);
        assert!(!layout.is_split);
        assert_eq!(layout.label, None);
        assert_eq!(layout.body, (0, 0, 980, 600));
    }

    #[test]
    fn has_active_turn_includes_thinking_tool_and_approval_waiting() {
        assert!(!has_active_turn(0)); // idle
        assert!(has_active_turn(1)); // thinking
        assert!(has_active_turn(2)); // tool_executing
        assert!(!has_active_turn(3)); // error
        assert!(!has_active_turn(4)); // planning
        assert!(has_active_turn(5)); // approval_waiting
        assert!(!has_active_turn(6)); // needs_you
        assert!(!has_active_turn(99)); // unknown
    }

    #[test]
    fn conversation_drop_context_rejects_switch_hide_bounce_and_reconnect() {
        let mut ctx = ConversationDropContext::default();
        ctx.update_fields(true, Some(1), Some(2), 1000, Some(b"s1".to_vec()));
        let release = ctx.clone();

        // Staying in the same conversation across turn completion still matches.
        ctx.update_fields(true, Some(1), Some(2), 1000, None);
        assert!(ctx.matches_release(&release));

        // Switching to another transcript epoch rejects the pending release.
        ctx.update_fields(true, Some(2), Some(2), 2000, Some(b"s2".to_vec()));
        assert!(!ctx.matches_release(&release));

        // Switching back to epoch 1 still rejects the original release (epoch_seq bumped).
        ctx.update_fields(true, Some(1), Some(2), 1000, Some(b"s1".to_vec()));
        assert!(!ctx.matches_release(&release));

        // Hiding and reopening rejects a pending release captured before hide.
        let before_hide = ctx.clone();
        ctx.update_fields(false, None, None, 0, None);
        assert!(!ctx.matches_release(&before_hide));
        ctx.update_fields(true, Some(1), Some(2), 1000, Some(b"s1".to_vec()));
        assert!(!ctx.matches_release(&before_hide));

        // Reconnect rejects a pending release captured before reset.
        let before_reset = ctx.clone();
        ctx.reset_connection();
        assert!(!ctx.matches_release(&before_reset));

        // Starting a turn in the same idle conversation still matches.
        let mut idle = ConversationDropContext::default();
        idle.update_fields(true, Some(3), Some(2), 3000, None);
        let idle_release = idle.clone();
        idle.update_fields(true, Some(3), Some(2), 3000, Some(b"s3".to_vec()));
        assert!(idle.matches_release(&idle_release));
    }
}
