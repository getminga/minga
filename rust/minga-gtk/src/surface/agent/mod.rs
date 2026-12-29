//! The agent surfaces: the conversation, transcript, and outbox queue (`SurfaceKind::AgentChat` /
//! `AgentQueue`), Agent Help (`SurfaceKind::AgentHelp`), and Subagent Peek (`SurfaceKind::SubagentPeek`).

pub mod activity_rail;
pub mod help;
pub mod inline_code;
pub mod markdown;
pub mod pane_label;
pub mod queue;
pub mod subagent_peek;
pub mod tool_card;
pub mod transcript;

use std::cell::{Cell, RefCell};
use std::rc::Rc;

use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk::{glib, graphene};
use gtk4 as gtk;
use minga_model::conversation::{Chat, HeldTranscript};
use minga_model::design_tokens::ColorRole;
use minga_wire::generated::messages::{GuiAgentChatPaneTarget, Rect};
use minga_wire::hand::gui_split_separators::GuiSplitSeparators;
use minga_wire::outbound::GuiAction;

use crate::editor::columns::checked_text;
use crate::editor::{CellMetrics, EditorTheme, EditorView, FontSpec, GridSize, Preedit};
use crate::style::{RoleColors, metrics};
use crate::surface::agent_approval_card::AgentApprovalCard;
use crate::surface::agent_completion::CompletionPopup;
use crate::surface::agent_composer::{AgentComposer, is_composer_visible};
use crate::surface::agent_question_card::AgentQuestionCard;
use crate::surface::editor::fit as fit_editor_grid;
use crate::surface::fallback::Placeholder;
use crate::surface::{IntentSink, Presented, Surface, SurfaceKind};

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
    body_box: gtk::Box,
    lifecycle: LifecycleBanner,
    transcript: Rc<TranscriptView>,
    queue_slot: gtk::Box,
    queue: AgentQueueView,
    question_slot: gtk::Box,
    question: AgentQuestionCard,
    composer_slot: gtk::Box,
    composer: AgentComposer,
    completion: CompletionPopup,
    sink: IntentSink,
    last_chat: RefCell<Chat>,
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

        let lifecycle = LifecycleBanner::new(sink.clone());
        let transcript = TranscriptView::new(sink.clone());
        transcript.set_approval_hook(Rc::new(|_msg_id, card, actions_enabled, sink| {
            let view = AgentApprovalCard::new(sink.clone());
            view.set_card_with_actions(card, actions_enabled);
            view.widget()
        }));

        // Named mount slots for Wave 4C (`queue_slot`), Wave 4A-3 (`question_slot`),
        // and Wave 4A-2 (`composer_slot`). Hidden until populated.
        let queue_slot = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .visible(false)
            .build();
        let queue = AgentQueueView::new(sink.clone());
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

        let composer = AgentComposer::new(sink.clone());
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

        // Keep lifecycle, transcript, queue, and question slots inside an Overlay above
        // `composer_slot` so the completion popup floats directly over the bottom edge
        // above the composer without shifting layout.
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

        body_box.append(&upper_overlay);
        body_box.append(&composer_column);

        let frame = AgentChatFrame::new(&pane_label.widget(), &body_box.clone().upcast());
        frame.set_visible(false);
        frame.set_can_target(false);

        AgentChatSurface {
            frame,
            pane_label,
            body_box,
            lifecycle,
            transcript,
            queue_slot,
            queue,
            question_slot,
            question,
            composer_slot,
            composer,
            completion,
            sink,
            last_chat: RefCell::new(Chat::default()),
        }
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
        self.transcript.set_peek_steps(model.chrome.subagent_peek());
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

        let composer_visible = is_composer_visible(conv.chat());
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
        if !chat.visible {
            if self.frame.is_visible() {
                self.frame.set_visible(false);
                self.frame.set_can_target(false);
                self.pane_label.update(0, "", None, None, 0);
                self.lifecycle.update(None, 0);
                self.transcript.clear();
            }
            self.transcript.set_peek_steps(None);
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
        self.pane_label.update(
            chat.status,
            title.as_ref(),
            header_focused,
            pane_target,
            available_width_px,
        );
        self.lifecycle
            .update(chat.lifecycle.as_ref(), chat.prompt_presentation);

        let turn_active = has_active_turn(chat.status);
        let show_working_tail =
            turn_active && matches!(chat.status, 1 | 2) && chat.question.is_none();
        let actions_enabled = chat.lifecycle.is_none();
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
}
