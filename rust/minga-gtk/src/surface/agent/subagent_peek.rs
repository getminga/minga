//! Subagent peek split (`gui_subagent_peek`, 0xAF, `gui_subagent_peek_transcript`, 0xB0; `SubagentPeekView.swift`, `design/boards/V41SubagentMac.dc.html`).
//!
//! Renders an active child subagent alongside the parent conversation at `pane.peek_rect`, reusing `TranscriptView`, `build_state_mark`, and `build_chevron`.

use std::cell::RefCell;
use std::rc::Rc;

use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk::{gdk, glib, graphene, pango};
use gtk4 as gtk;
use minga_model::conversation::HeldTranscript;
use minga_model::design_tokens::{ColorRole, SpineState};
use minga_wire::generated::enums::{
    BriefMarkdownBlockKind, BriefTableAlignment, SubagentSettingSource,
};
use minga_wire::generated::messages::{
    BriefMarkdownBlock, BriefStyledRun, GuiSubagentPeek, GuiSubagentPeekDetails, Rect,
    SubagentPeekPane,
};
use minga_wire::outbound::{GuiAction, SubagentPeekAction};

use super::compute_layout;
use super::pane_label::{MARK_SIZE_PX, build_state_mark, clear_box};
use super::queue::{QueueIcon, build_queue_icon};
use super::tool_card::build_chevron;
use super::transcript::TranscriptView;
use crate::editor::columns::checked_text;
use crate::editor::{CellMetrics, FontSpec, GridSize};
use crate::style::{RoleColors, metrics};
use crate::surface::editor::fit as fit_editor_grid;
use crate::surface::{IntentSink, Presented, Surface, SurfaceKind};

const FLAG_FOCUSED: u8 = 0x01;
const FLAG_EDITING: u8 = 0x02;
const FLAG_BRIEF_OPEN: u8 = 0x04;
const FLAG_SENDING: u8 = 0x08;
const FLAG_HAS_RESULT: u8 = 0x10;

const DETAIL_MIN_HEIGHT_PX: i32 = 44;
const DETAIL_MAX_HEIGHT_PX: i32 = 120;
const DRAFT_MAX_HEIGHT_PX: i32 = 80;
const DRAFT_LINE_PAD_PX: i32 = 8;

/// Decoded flags of a [`SubagentPeekPane`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PaneFlags {
    pub focused: bool,
    pub editing: bool,
    pub brief_open: bool,
    pub sending: bool,
    pub has_result: bool,
}

impl PaneFlags {
    pub fn from_wire(flags: u8) -> PaneFlags {
        PaneFlags {
            focused: flags & FLAG_FOCUSED != 0,
            editing: flags & FLAG_EDITING != 0,
            brief_open: flags & FLAG_BRIEF_OPEN != 0,
            sending: flags & FLAG_SENDING != 0,
            has_result: flags & FLAG_HAS_RESULT != 0,
        }
    }

    pub fn inspecting(self) -> bool {
        self.focused && !self.editing
    }
}

/// Converts a UTF-8 byte column within `line` to a clamped byte index at a valid char boundary.
pub fn clamp_byte_column(line: &str, byte_col: u32) -> usize {
    let mut idx = usize::try_from(byte_col)
        .unwrap_or(line.len())
        .min(line.len());
    while idx > 0 && !line.is_char_boundary(idx) {
        idx -= 1;
    }
    idx
}

mod frame_imp {
    use super::*;

    #[derive(Default)]
    pub struct SubagentPeekFrame {
        pub(super) body_box: RefCell<Option<gtk::Widget>>,
        pub(super) peek_rect: RefCell<Option<Rect>>,
        pub(super) pane_metrics: RefCell<Option<(CellMetrics, Option<GridSize>)>>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for SubagentPeekFrame {
        const NAME: &'static str = "MingaSubagentPeekFrame";
        type Type = super::SubagentPeekFrame;
        type ParentType = gtk::Widget;

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-subagent-peek-frame");
        }
    }

    impl ObjectImpl for SubagentPeekFrame {
        fn dispose(&self) {
            while let Some(child) = self.obj().first_child() {
                child.unparent();
            }
        }
    }

    impl WidgetImpl for SubagentPeekFrame {
        fn request_mode(&self) -> gtk::SizeRequestMode {
            gtk::SizeRequestMode::ConstantSize
        }

        fn measure(&self, _orientation: gtk::Orientation, _for_size: i32) -> (i32, i32, i32, i32) {
            (0, 0, -1, -1)
        }

        fn contains(&self, x: f64, y: f64) -> bool {
            let Some(body) = self.body_box.borrow().clone() else {
                return false;
            };
            if !body.is_visible() {
                return false;
            }
            body.compute_bounds(&*self.obj()).is_some_and(|bounds| {
                bounds.contains_point(&graphene::Point::new(x as f32, y as f32))
            })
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
            let layout = compute_layout(
                self.peek_rect.borrow().clone(),
                false,
                metrics,
                grid,
                width,
                height,
            );
            if let Some(body) = self.body_box.borrow().as_ref() {
                let (bx, by, bw, bh) = layout.body;
                let _ = body.measure(gtk::Orientation::Horizontal, -1);
                let _ = body.measure(gtk::Orientation::Vertical, bw);
                body.size_allocate(&gtk::Allocation::new(bx, by, bw, bh), -1);
            }
        }
    }
}

glib::wrapper! {
    pub struct SubagentPeekFrame(ObjectSubclass<frame_imp::SubagentPeekFrame>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl SubagentPeekFrame {
    pub fn new(body_box: &gtk::Widget) -> SubagentPeekFrame {
        let obj: SubagentPeekFrame = glib::Object::new();
        body_box.set_parent(&obj);
        *obj.imp().body_box.borrow_mut() = Some(body_box.clone());
        obj
    }

    pub fn set_peek_rect(&self, rect: Option<Rect>) {
        let imp = self.imp();
        if *imp.peek_rect.borrow() != rect {
            *imp.peek_rect.borrow_mut() = rect;
            self.queue_allocate();
        }
    }

    pub fn set_pane_metrics(&self, metrics: CellMetrics, grid: Option<GridSize>) {
        let imp = self.imp();
        if *imp.pane_metrics.borrow() != Some((metrics, grid)) {
            *imp.pane_metrics.borrow_mut() = Some((metrics, grid));
            self.queue_allocate();
        }
    }
}

/// Native GTK4 Subagent Peek surface (`SurfaceKind::SubagentPeek`).
pub struct SubagentPeekSurface {
    frame: SubagentPeekFrame,
    body_box: gtk::Box,
    header_top_box: gtk::Box,
    disclosure_box: gtk::Box,
    header_meta_box: gtk::Box,
    brief_box: gtk::Box,
    so_far_btn: gtk::Button,
    transcript: Rc<TranscriptView>,
    result_box: gtk::Box,
    composer_box: gtk::Box,
    draft_scroller: gtk::ScrolledWindow,
    draft_area: SubagentDraftView,
    sink: IntentSink,
    roles: RefCell<RoleColors>,
    last_pane: RefCell<Option<SubagentPeekPane>>,
    last_details: RefCell<Option<GuiSubagentPeekDetails>>,
    last_token: RefCell<Vec<u8>>,
    assignment_open: Rc<RefCell<bool>>,
    full_task_disclosure: RefCell<Option<FullTaskDisclosure>>,
    draft_state: Rc<RefCell<DraftState>>,
}

struct FullTaskDisclosure {
    text: String,
    toggle: gtk::ToggleButton,
    label: gtk::Label,
}

#[derive(Default)]
struct DraftState {
    window_id: u16,
    token: Vec<u8>,
    text: String,
    editing: bool,
    cursor_row: u32,
    cursor_column: u32,
    text_rgb: Option<crate::style::Rgb>,
}

mod draft_imp {
    use super::*;

    #[derive(Default)]
    pub struct SubagentDraftView {
        pub(super) state: RefCell<Rc<RefCell<DraftState>>>,
        pub(super) size: RefCell<(i32, i32)>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for SubagentDraftView {
        const NAME: &'static str = "MingaSubagentDraftView";
        type Type = super::SubagentDraftView;
        type ParentType = gtk::Widget;

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-subagent-draft");
            klass.set_accessible_role(gtk::AccessibleRole::TextBox);
        }
    }

    impl ObjectImpl for SubagentDraftView {}

    impl WidgetImpl for SubagentDraftView {
        fn request_mode(&self) -> gtk::SizeRequestMode {
            gtk::SizeRequestMode::ConstantSize
        }

        fn measure(&self, orientation: gtk::Orientation, _for_size: i32) -> (i32, i32, i32, i32) {
            let (w, h) = *self.size.borrow();
            match orientation {
                gtk::Orientation::Horizontal => (w, w, -1, -1),
                gtk::Orientation::Vertical => (h, h, -1, -1),
                _ => (0, 0, -1, -1),
            }
        }

        fn snapshot(&self, snapshot: &gtk::Snapshot) {
            let obj = self.obj();
            let state_rc = self.state.borrow();
            let state = state_rc.borrow();
            let font_desc = draft_font_desc();
            let layout = obj.create_pango_layout(None);
            layout.set_font_description(Some(&font_desc));

            let fg: gdk::RGBA = obj.color();
            let lines: Vec<&str> = state.text.split('\n').collect();
            let line_h = measure_line_height(obj.upcast_ref(), &font_desc);

            for (row_idx, line) in lines.iter().enumerate() {
                let y = f32::from(DRAFT_LINE_PAD_PX as i16) + (row_idx as f32) * (line_h as f32);
                let shown = if line.is_empty() { " " } else { *line };
                layout.set_text(shown);
                snapshot.save();
                snapshot.translate(&graphene::Point::new(DRAFT_LINE_PAD_PX as f32, y));
                snapshot.append_layout(&layout, &fg);
                snapshot.restore();

                if state.editing && row_idx == state.cursor_row as usize {
                    let byte_col = if line.is_empty() {
                        0
                    } else {
                        clamp_byte_column(line, state.cursor_column)
                    };
                    let (strong, _) = layout.cursor_pos(byte_col as i32);
                    let cx = DRAFT_LINE_PAD_PX as f32 + (strong.x() as f32) / (pango::SCALE as f32);
                    snapshot.append_color(&fg, &graphene::Rect::new(cx, y, 1.5, line_h as f32));
                }
            }
        }
    }
}

glib::wrapper! {
    pub struct SubagentDraftView(ObjectSubclass<draft_imp::SubagentDraftView>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl SubagentDraftView {
    fn new(state: Rc<RefCell<DraftState>>) -> SubagentDraftView {
        let obj: SubagentDraftView = glib::Object::new();
        *obj.imp().state.borrow_mut() = state;
        obj.set_hexpand(true);
        obj.add_css_class("minga-subagent-draft-area");
        obj
    }

    fn set_content_size(&self, w: i32, h: i32) {
        let mut size = self.imp().size.borrow_mut();
        if *size != (w, h) {
            *size = (w, h);
            self.queue_resize();
        }
    }
}

impl SubagentPeekSurface {
    pub fn new(sink: IntentSink) -> SubagentPeekSurface {
        let side_rail = metrics::spacing::XL as i32;
        let body_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .vexpand(true)
            .css_classes(["minga-subagent-peek"])
            .build();
        body_box.update_property(&[gtk::accessible::Property::Label("Subagent peek")]);

        let header_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .css_classes(["minga-subagent-header"])
            .build();
        let header_top_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .build();
        let disclosure_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .visible(false)
            .build();
        let header_meta_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .build();
        header_box.append(&header_top_box);
        header_box.append(&disclosure_box);
        header_box.append(&header_meta_box);
        body_box.append(&header_box);

        let top_sep = gtk::Separator::builder()
            .orientation(gtk::Orientation::Horizontal)
            .build();
        body_box.append(&top_sep);

        let brief_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::XS as i32)
            .margin_start(side_rail)
            .margin_end(side_rail)
            .hexpand(true)
            .build();
        body_box.append(&brief_box);

        let result_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .margin_start(side_rail)
            .margin_end(side_rail)
            .hexpand(true)
            .visible(false)
            .build();
        body_box.append(&result_box);
        let so_far_lbl = gtk::Label::builder()
            .label("Activity")
            .xalign(0.0)
            .css_classes(["minga-text-emphasis", "minga-semibold"])
            .build();
        let so_far_btn = gtk::Button::builder()
            .child(&so_far_lbl)
            .halign(gtk::Align::Start)
            .margin_start(side_rail)
            .margin_end(side_rail)
            .focus_on_click(false)
            .can_focus(false)
            .css_classes(["minga-subagent-section-btn"])
            .build();
        so_far_btn.set_cursor_from_name(Some("pointer"));
        so_far_btn.set_tooltip_text(Some("Focus activity inspection"));
        so_far_btn.update_property(&[gtk::accessible::Property::Label("Activity")]);
        body_box.append(&so_far_btn);

        let transcript = TranscriptView::new(sink.clone());
        transcript.set_compact(true);
        body_box.append(&transcript.widget());

        let composer_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::SM as i32)
            .margin_start(side_rail)
            .margin_end(side_rail)
            .hexpand(true)
            .css_classes(["minga-subagent-composer"])
            .build();
        body_box.append(&composer_box);

        let draft_state = Rc::new(RefCell::new(DraftState::default()));
        let draft_area = SubagentDraftView::new(Rc::clone(&draft_state));

        let state_click = Rc::clone(&draft_state);
        let sink_click = sink.clone();
        let click = gtk::GestureClick::new();
        click.connect_released(move |gesture, _, x, y| {
            gesture.set_state(gtk::EventSequenceState::Claimed);
            let Some(widget) = gesture.widget() else {
                return;
            };
            let state = state_click.borrow();
            if state.window_id == 0 || state.token.is_empty() {
                return;
            }
            let font_desc = draft_font_desc();
            let line_h = measure_line_height(&widget, &font_desc).max(1.0);
            let lines: Vec<&str> = state.text.split('\n').collect();
            let rel_y = (y - f64::from(DRAFT_LINE_PAD_PX)).max(0.0);
            let row = (rel_y / line_h).floor() as usize;
            let row = row.min(lines.len().saturating_sub(1));
            let line = lines.get(row).copied().unwrap_or("");
            let col = if line.is_empty() {
                0
            } else {
                let layout = widget.create_pango_layout(Some(line));
                layout.set_font_description(Some(&font_desc));
                let rel_x =
                    ((x - f64::from(DRAFT_LINE_PAD_PX)).max(0.0) * f64::from(pango::SCALE)) as i32;
                let (_, index, trailing) = layout.xy_to_index(rel_x, 0);
                let mut byte_pos = usize::try_from(index.max(0)).unwrap_or(0).min(line.len());
                if trailing > 0
                    && let Some(ch) = line[byte_pos..].chars().next()
                {
                    byte_pos = (byte_pos + ch.len_utf8()).min(line.len());
                }
                u32::try_from(byte_pos).unwrap_or(u32::MAX)
            };
            sink_click.action(GuiAction::SubagentPeekAction(SubagentPeekAction::Compose {
                window_id: state.window_id,
                displayed: state.token.clone(),
                row: u32::try_from(row).unwrap_or(u32::MAX),
                column: col,
            }));
        });
        draft_area.add_controller(click);

        let draft_scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Automatic)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_height(true)
            .max_content_height(DRAFT_MAX_HEIGHT_PX)
            .hexpand(true)
            .child(&draft_area)
            .build();

        let frame = SubagentPeekFrame::new(&body_box.clone().upcast());
        frame.set_visible(false);
        frame.set_can_target(false);

        let surface = SubagentPeekSurface {
            frame,
            body_box,
            header_top_box,
            disclosure_box,
            header_meta_box,
            brief_box,
            so_far_btn,
            transcript,
            result_box,
            composer_box,
            draft_scroller,
            draft_area,
            sink,
            roles: RefCell::new(RoleColors::default()),
            last_pane: RefCell::new(None),
            last_details: RefCell::new(None),
            last_token: RefCell::new(Vec::new()),
            assignment_open: Rc::new(RefCell::new(false)),
            full_task_disclosure: RefCell::new(None),
            draft_state,
        };
        surface.connect_so_far();
        surface
    }

    fn connect_so_far(&self) {
        let sink = self.sink.clone();
        let state = Rc::clone(&self.draft_state);
        self.so_far_btn.connect_clicked(move |_| {
            let st = state.borrow();
            if st.window_id == 0 || st.token.is_empty() {
                return;
            }
            sink.action(GuiAction::SubagentPeekAction(SubagentPeekAction::Inspect {
                window_id: st.window_id,
                displayed: st.token.clone(),
            }));
        });
    }

    pub fn is_open(&self) -> bool {
        self.frame.is_visible()
    }

    pub fn is_focused(&self) -> bool {
        self.last_pane
            .borrow()
            .as_ref()
            .is_some_and(|p| PaneFlags::from_wire(p.flags).focused)
    }

    pub fn is_editing(&self) -> bool {
        self.last_pane
            .borrow()
            .as_ref()
            .is_some_and(|p| PaneFlags::from_wire(p.flags).editing)
    }

    pub fn body_box(&self) -> &gtk::Box {
        &self.body_box
    }

    pub fn transcript_view(&self) -> &Rc<TranscriptView> {
        &self.transcript
    }

    pub fn set_pane_metrics(&self, metrics: CellMetrics, grid: Option<GridSize>) {
        self.frame.set_pane_metrics(metrics, grid);
    }

    pub fn set_light_theme(&self, is_light: bool) {
        if is_light {
            self.body_box.add_css_class("minga-light-theme");
        } else {
            self.body_box.remove_css_class("minga-light-theme");
        }
    }

    pub fn set_theme(&self, roles: RoleColors) {
        let surface = roles.get(ColorRole::Surface);
        let surface_rgb =
            (u32::from(surface.0) << 16) | (u32::from(surface.1) << 8) | u32::from(surface.2);
        self.set_light_theme(crate::surface::which_key::is_light_rgb(surface_rgb));
        self.transcript.set_theme(&roles);
        *self.roles.borrow_mut() = roles;
        self.draft_state.borrow_mut().text_rgb = Some(self.roles.borrow().get(ColorRole::Text));
        self.draft_area.queue_draw();
    }

    /// Returns the mounted "Full task" toggle button when visible and sensitive for F6 panel cycling.
    pub fn full_task_button(&self) -> Option<gtk::ToggleButton> {
        self.full_task_disclosure
            .borrow()
            .as_ref()
            .map(|d| &d.toggle)
            .filter(|b| b.is_visible() && b.is_sensitive())
            .cloned()
    }

    /// Sends `SubagentPeekAction::InsertText` for the currently displayed pane.
    pub fn insert_text(&self, text: &str) -> bool {
        if text.is_empty() {
            return false;
        }
        let guard = self.last_pane.borrow();
        let Some(pane) = guard.as_ref() else {
            return false;
        };
        if pane.window_id == 0 || pane.token.is_empty() {
            return false;
        }
        self.sink.action(GuiAction::SubagentPeekAction(
            SubagentPeekAction::InsertText {
                window_id: pane.window_id,
                displayed: pane.token.clone(),
                text: text.as_bytes().to_vec(),
            },
        ))
    }

    pub fn present_peek(
        &self,
        gui_peek: Option<&GuiSubagentPeek>,
        gui_details: Option<&GuiSubagentPeekDetails>,
        child_transcript: Option<&HeldTranscript>,
    ) {
        let Some(pane) = gui_peek.and_then(|p| p.panes.first()) else {
            if self.frame.is_visible() {
                self.frame.set_visible(false);
                self.frame.set_can_target(false);
                *self.last_pane.borrow_mut() = None;
                *self.last_details.borrow_mut() = None;
                *self.assignment_open.borrow_mut() = false;
                *self.full_task_disclosure.borrow_mut() = None;
                clear_box(&self.disclosure_box);
                self.disclosure_box.set_visible(false);
                self.last_token.borrow_mut().clear();
                self.transcript.clear();
            }
            return;
        };

        let matching_details =
            gui_details.filter(|d| d.window_id == pane.window_id && d.token == pane.token);

        let token_changed = *self.last_token.borrow() != pane.token;
        if token_changed {
            *self.last_token.borrow_mut() = pane.token.clone();
            *self.assignment_open.borrow_mut() = false;
            self.transcript.clear();
            self.transcript.set_kickoff_prompt(&pane.brief);
        }

        let pane_changed = self.last_pane.borrow().as_ref() != Some(pane);
        let details_changed = self.last_details.borrow().as_ref() != matching_details;
        if pane_changed || details_changed {
            *self.last_pane.borrow_mut() = Some(pane.clone());
            *self.last_details.borrow_mut() = matching_details.cloned();
            self.rebuild_chrome(pane, matching_details, !token_changed);
        }

        let turn_active = SpineState::from_wire(pane.state) == Some(SpineState::Working);
        let empty_transcript = HeldTranscript::default();
        let transcript = child_transcript.unwrap_or(&empty_transcript);
        self.transcript
            .update(transcript, turn_active, false, false);

        self.frame.set_peek_rect(Some(pane.peek_rect.clone()));
        self.frame.set_can_target(true);
        self.frame.set_visible(true);
    }

    fn rebuild_chrome(
        &self,
        pane: &SubagentPeekPane,
        details: Option<&GuiSubagentPeekDetails>,
        same_child: bool,
    ) {
        let flags = PaneFlags::from_wire(pane.flags);
        let inspecting = flags.inspecting();

        if flags.focused {
            self.body_box
                .remove_css_class("minga-subagent-peek-unfocused");
            self.body_box.add_css_class("minga-subagent-peek-focused");
        } else {
            self.body_box
                .remove_css_class("minga-subagent-peek-focused");
            self.body_box.add_css_class("minga-subagent-peek-unfocused");
        }

        let parent_text = checked_text(&pane.parent);
        let title_text = checked_text(&pane.title);
        self.body_box
            .update_property(&[gtk::accessible::Property::Label(&format!(
                "Subagent peek: {title_text}"
            ))]);

        // Header top row and title
        clear_box(&self.header_top_box);

        let top_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .build();
        let parent_lbl = gtk::Label::builder()
            .label(format!("{parent_text} \u{203a}"))
            .xalign(0.0)
            .hexpand(true)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .css_classes(["minga-text-body", "minga-muted"])
            .build();
        let title_lbl = gtk::Label::builder()
            .label(title_text.as_ref())
            .xalign(0.0)
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .lines(2)
            .ellipsize(pango::EllipsizeMode::End)
            .accessible_role(gtk::AccessibleRole::Heading)
            .css_classes(["minga-text-title", "minga-semibold"])
            .build();
        parent_lbl.set_tooltip_text(Some(parent_text.as_ref()));
        title_lbl.set_tooltip_text(Some(title_text.as_ref()));
        top_row.append(&parent_lbl);

        let close_btn = gtk::Button::builder()
            .focus_on_click(false)
            .can_focus(false)
            .valign(gtk::Align::Start)
            .css_classes(if inspecting {
                vec!["minga-subagent-close-btn", "minga-subagent-close-pill"]
            } else {
                vec!["minga-subagent-close-btn", "minga-subagent-close-circle"]
            })
            .build();
        if inspecting {
            close_btn.set_child(Some(&build_close_pill_content()));
        } else {
            close_btn.set_child(Some(&build_queue_icon(
                QueueIcon::Xmark,
                12,
                &["minga-muted"],
            )));
        }
        close_btn.set_cursor_from_name(Some("pointer"));
        close_btn.update_property(&[gtk::accessible::Property::Label("Close subagent peek")]);
        {
            let sink = self.sink.clone();
            let window_id = pane.window_id;
            let token = pane.token.clone();
            close_btn.connect_clicked(move |_| {
                sink.action(GuiAction::SubagentPeekAction(SubagentPeekAction::Close {
                    window_id,
                    displayed: token.clone(),
                }));
            });
        }
        top_row.append(&close_btn);
        self.header_top_box.append(&top_row);
        self.header_top_box.append(&title_lbl);

        // Full assignment disclosure (reachable by keyboard F6/Return/Space/Escape, pointer, and AT-SPI).
        // Keep visible whenever an assignment exists because a narrow header can clip even titles below 160 chars.
        // Reuse the mounted widgets across same-child refreshes so focus, scroll offset, and selection survive.
        let assignment_text = details
            .map(|d| checked_text(&d.assignment).into_owned())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| checked_text(&pane.brief).into_owned());
        if assignment_text.is_empty() {
            *self.full_task_disclosure.borrow_mut() = None;
            clear_box(&self.disclosure_box);
            self.disclosure_box.set_visible(false);
        } else {
            let reused = same_child
                && self
                    .full_task_disclosure
                    .borrow_mut()
                    .as_mut()
                    .is_some_and(|disclosure| {
                        if disclosure.text != assignment_text {
                            disclosure.label.set_label(&assignment_text);
                            disclosure.text = assignment_text.clone();
                        }
                        true
                    });
            if !reused {
                clear_box(&self.disclosure_box);
                let expanded = *self.assignment_open.borrow();
                let toggle = gtk::ToggleButton::builder()
                    .label(if expanded {
                        "Hide full task"
                    } else {
                        "Full task"
                    })
                    .active(expanded)
                    .halign(gtk::Align::Start)
                    .can_focus(true)
                    .css_classes(["minga-subagent-section-btn", "minga-text-small"])
                    .build();
                toggle.set_cursor_from_name(Some("pointer"));
                toggle
                    .set_tooltip_text(Some("Show or hide the full task assignment (F6 to focus)"));
                toggle.update_property(&[gtk::accessible::Property::Label("Full task assignment")]);
                toggle.update_state(&[gtk::accessible::State::Expanded(Some(expanded))]);
                let full_lbl = gtk::Label::builder()
                    .label(&assignment_text)
                    .xalign(0.0)
                    .yalign(0.0)
                    .hexpand(true)
                    .wrap(true)
                    .wrap_mode(pango::WrapMode::WordChar)
                    .selectable(true)
                    .css_classes(["minga-text-body", "minga-subagent-secondary"])
                    .build();
                let full_scroll = gtk::ScrolledWindow::builder()
                    .hscrollbar_policy(gtk::PolicyType::Never)
                    .vscrollbar_policy(gtk::PolicyType::Automatic)
                    .propagate_natural_height(true)
                    .max_content_height(DETAIL_MAX_HEIGHT_PX)
                    .hexpand(true)
                    .visible(expanded)
                    .child(&full_lbl)
                    .build();
                let scroll_ref = full_scroll.clone();
                let state_ref = Rc::clone(&self.assignment_open);
                toggle.connect_toggled(move |btn| {
                    let open = btn.is_active();
                    if let Ok(mut guard) = state_ref.try_borrow_mut() {
                        *guard = open;
                    }
                    scroll_ref.set_visible(open);
                    btn.set_label(if open { "Hide full task" } else { "Full task" });
                    btn.update_state(&[gtk::accessible::State::Expanded(Some(open))]);
                });
                self.disclosure_box.append(&toggle);
                self.disclosure_box.append(&full_scroll);
                self.disclosure_box.set_visible(true);
                *self.full_task_disclosure.borrow_mut() = Some(FullTaskDisclosure {
                    text: assignment_text,
                    toggle,
                    label: full_lbl,
                });
            }
        }

        // Header status, metadata, and siblings
        clear_box(&self.header_meta_box);

        // State and elapsed are separate so a long remote host cannot hide the outcome.
        let status_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .build();
        if let Some(state) = SpineState::from_wire(pane.state) {
            status_row.append(&build_state_mark(state, MARK_SIZE_PX));
            let elapsed = checked_text(&pane.elapsed);
            let status_lbl = gtk::Label::builder()
                .label(state.token().word)
                .single_line_mode(true)
                .css_classes(["minga-text-body", "minga-semibold"])
                .build();
            status_row.append(&status_lbl);
            if !elapsed.is_empty() {
                let elapsed_lbl = gtk::Label::builder()
                    .label(format!("\u{00b7} {elapsed}"))
                    .single_line_mode(true)
                    .ellipsize(pango::EllipsizeMode::End)
                    .css_classes(["minga-text-body", "minga-muted"])
                    .build();
                elapsed_lbl.set_tooltip_text(Some(elapsed.as_ref()));
                status_row.append(&elapsed_lbl);
            }
        }
        self.header_meta_box.append(&status_row);

        // Child model and resolved thinking level metadata (never parent fallback).
        if let Some(meta_text) = details.and_then(format_setting_metadata) {
            let meta_lbl = gtk::Label::builder()
                .label(&meta_text)
                .xalign(0.0)
                .wrap(true)
                .wrap_mode(pango::WrapMode::WordChar)
                .ellipsize(pango::EllipsizeMode::End)
                .lines(2)
                .css_classes(["minga-text-small", "minga-muted"])
                .build();
            meta_lbl.set_tooltip_text(Some(&meta_text));
            self.header_meta_box.append(&meta_lbl);
        }

        // Sibling strip
        if pane.siblings.len() > 1 {
            self.header_meta_box
                .append(&self.sibling_row(pane, inspecting));
        }

        // Brief
        self.rebuild_brief(pane, details, flags);

        // Result
        clear_box(&self.result_box);
        if flags.has_result {
            let res_heading = gtk::Label::builder()
                .label("Result")
                .xalign(0.0)
                .accessible_role(gtk::AccessibleRole::Heading)
                .css_classes(["minga-text-emphasis", "minga-semibold"])
                .build();
            self.result_box.append(&res_heading);
            let card = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .hexpand(true)
                .css_classes(["minga-subagent-result-card"])
                .build();
            card.append(&build_detail_scroller(&checked_text(&pane.result), true));
            self.result_box.append(&card);
        }
        self.result_box.set_visible(flags.has_result);
        self.rebuild_composer(pane, flags);
    }

    fn sibling_row(&self, pane: &SubagentPeekPane, inspecting: bool) -> gtk::Box {
        let sibling_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .hexpand(true)
            .build();
        let strip_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .build();
        for sib in &pane.siblings {
            let is_current = sib.token == pane.token;
            let sib_state = SpineState::from_wire(sib.state).unwrap_or(SpineState::Working);
            let sib_title = checked_text(&sib.title);
            let btn = gtk::Button::builder()
                .child(&build_state_mark(sib_state, MARK_SIZE_PX))
                .focus_on_click(false)
                .can_focus(false)
                .css_classes(if is_current {
                    vec![
                        "minga-subagent-sibling-btn",
                        "minga-subagent-sibling-active",
                    ]
                } else {
                    vec!["minga-subagent-sibling-btn"]
                })
                .build();
            btn.set_cursor_from_name(Some("pointer"));
            let state = sib_state.token().word;
            let acc = if is_current {
                format!("{sib_title}, {state}, selected")
            } else {
                format!("{sib_title}, {state}")
            };
            btn.set_tooltip_text(Some(&acc));
            btn.update_property(&[gtk::accessible::Property::Label(&acc)]);
            let sink = self.sink.clone();
            let window_id = pane.window_id;
            let displayed = pane.token.clone();
            let target = sib.token.clone();
            btn.connect_clicked(move |_| {
                sink.action(GuiAction::SubagentPeekAction(SubagentPeekAction::Sibling {
                    window_id,
                    displayed: displayed.clone(),
                    target: target.clone(),
                }));
            });
            strip_box.append(&btn);
        }
        let sib_scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Automatic)
            .vscrollbar_policy(gtk::PolicyType::Never)
            .propagate_natural_height(true)
            .hexpand(true)
            .child(&strip_box)
            .build();
        sibling_row.append(&sib_scroller);

        let count_lbl = gtk::Label::builder()
            .label(format!("{} of {}", pane.index, pane.siblings.len()))
            .single_line_mode(true)
            .valign(gtk::Align::Center)
            .css_classes(["minga-text-body", "minga-muted"])
            .build();
        sibling_row.append(&count_lbl);
        let index = usize::from(pane.index);
        if inspecting {
            for (target, glyph, key, label) in [
                (index.checked_sub(2), "\u{2039}", "[[", "Previous subagent"),
                (Some(index), "\u{203a}", "]]", "Next subagent"),
            ] {
                let target = target.and_then(|index| pane.siblings.get(index));
                let btn = gtk::Button::builder()
                    .child(&build_hint_pair(glyph, key))
                    .focus_on_click(false)
                    .can_focus(false)
                    .sensitive(target.is_some())
                    .css_classes(["minga-subagent-section-btn"])
                    .build();
                btn.set_tooltip_text(Some(&format!("{label} ({key})")));
                btn.update_property(&[gtk::accessible::Property::Label(label)]);
                if let Some(target) = target {
                    let sink = self.sink.clone();
                    let window_id = pane.window_id;
                    let displayed = pane.token.clone();
                    let target = target.token.clone();
                    btn.set_cursor_from_name(Some("pointer"));
                    btn.connect_clicked(move |_| {
                        sink.action(GuiAction::SubagentPeekAction(SubagentPeekAction::Sibling {
                            window_id,
                            displayed: displayed.clone(),
                            target: target.clone(),
                        }));
                    });
                }
                sibling_row.append(&btn);
            }
        }
        sibling_row
    }

    fn rebuild_brief(
        &self,
        pane: &SubagentPeekPane,
        details: Option<&GuiSubagentPeekDetails>,
        flags: PaneFlags,
    ) {
        let inspecting = flags.inspecting();
        clear_box(&self.brief_box);
        let brief_content = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::SM as i32)
            .valign(gtk::Align::Center)
            .build();
        brief_content.append(&build_chevron(!flags.brief_open));
        let brief_lbl = gtk::Label::builder()
            .label("Brief")
            .xalign(0.0)
            .hexpand(true)
            .single_line_mode(true)
            .css_classes(["minga-text-emphasis", "minga-semibold"])
            .build();
        brief_content.append(&brief_lbl);
        if inspecting {
            let za_lbl = gtk::Label::builder()
                .label("za")
                .single_line_mode(true)
                .css_classes([
                    "minga-text-body",
                    "monospace",
                    "minga-medium",
                    "minga-subagent-accent-ink",
                ])
                .build();
            brief_content.append(&za_lbl);
        }
        let brief_btn = gtk::Button::builder()
            .child(&brief_content)
            .hexpand(true)
            .focus_on_click(false)
            .can_focus(false)
            .css_classes(["minga-subagent-section-btn", "minga-subagent-brief-btn"])
            .build();
        brief_btn.set_cursor_from_name(Some("pointer"));
        brief_btn.update_property(&[gtk::accessible::Property::Label("Brief")]);
        brief_btn.update_state(&[gtk::accessible::State::Expanded(Some(flags.brief_open))]);
        brief_btn.set_tooltip_text(Some(if inspecting {
            "Toggle brief (za)"
        } else {
            "Toggle brief"
        }));
        {
            let sink = self.sink.clone();
            let window_id = pane.window_id;
            let token = pane.token.clone();
            brief_btn.connect_clicked(move |_| {
                sink.action(GuiAction::SubagentPeekAction(SubagentPeekAction::Brief {
                    window_id,
                    displayed: token.clone(),
                }));
            });
        }
        self.brief_box.append(&brief_btn);
        if flags.brief_open {
            let brief_scroller = match details.filter(|d| !d.brief_blocks.is_empty()) {
                Some(d) => build_brief_markdown_scroller(&d.brief_blocks),
                None => build_detail_scroller(&checked_text(&pane.brief), false),
            };
            self.brief_box.append(&brief_scroller);
        }
    }

    fn rebuild_composer(&self, pane: &SubagentPeekPane, flags: PaneFlags) {
        let inspecting = flags.inspecting();
        // Detach draft_scroller cleanly before clearing composer_box so the persistent DrawingArea stays alive.
        if self.draft_scroller.parent().is_some() {
            self.composer_box.remove(&self.draft_scroller);
        }
        clear_box(&self.composer_box);

        if flags.editing {
            self.composer_box
                .add_css_class("minga-subagent-composer-editing");
        } else {
            self.composer_box
                .remove_css_class("minga-subagent-composer-editing");
        }

        let notice = checked_text(&pane.notice);
        if !notice.is_empty() {
            let notice_lbl = gtk::Label::builder()
                .label(notice.as_ref())
                .xalign(0.0)
                .wrap(true)
                .wrap_mode(pango::WrapMode::WordChar)
                .css_classes(["minga-text-body", "minga-subagent-secondary"])
                .build();
            self.composer_box.append(&notice_lbl);
        }

        if flags.editing || flags.sending {
            let lbl = gtk::Label::builder()
                .label("Message this subagent")
                .xalign(0.0)
                .css_classes(["minga-text-emphasis", "minga-medium"])
                .build();
            self.composer_box.append(&lbl);
        } else {
            let trigger_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .valign(gtk::Align::Center)
                .build();
            if inspecting {
                let key_lbl = gtk::Label::builder()
                    .label("i")
                    .single_line_mode(true)
                    .css_classes([
                        "minga-text-body",
                        "monospace",
                        "minga-semibold",
                        "minga-subagent-accent-ink",
                    ])
                    .build();
                trigger_box.append(&key_lbl);
            }
            let text_lbl = gtk::Label::builder()
                .label("Message this subagent")
                .single_line_mode(true)
                .css_classes(["minga-text-emphasis", "minga-medium"])
                .build();
            trigger_box.append(&text_lbl);

            let btn = gtk::Button::builder()
                .child(&trigger_box)
                .halign(gtk::Align::Start)
                .focus_on_click(false)
                .can_focus(false)
                .css_classes(["minga-subagent-compose-btn"])
                .build();
            btn.set_cursor_from_name(Some("pointer"));
            btn.update_property(&[gtk::accessible::Property::Label("Message this subagent")]);
            btn.set_tooltip_text(Some(if inspecting {
                "Message this subagent (i)"
            } else {
                "Message this subagent"
            }));
            let sink = self.sink.clone();
            let window_id = pane.window_id;
            let token = pane.token.clone();
            let row = pane.cursor_row;
            let column = pane.cursor_column;
            btn.connect_clicked(move |_| {
                sink.action(GuiAction::SubagentPeekAction(SubagentPeekAction::Compose {
                    window_id,
                    displayed: token.clone(),
                    row,
                    column,
                }));
            });
            self.composer_box.append(&btn);
        }

        let prompt_text = checked_text(&pane.prompt);
        {
            let mut st = self.draft_state.borrow_mut();
            st.window_id = pane.window_id;
            st.token = pane.token.clone();
            st.text = prompt_text.to_string();
            st.editing = flags.editing;
            st.cursor_row = pane.cursor_row;
            st.cursor_column = pane.cursor_column;
        }
        self.draft_area
            .update_property(&[gtk::accessible::Property::Label(
                &if prompt_text.is_empty() {
                    "Subagent message draft, empty".to_string()
                } else {
                    format!("Subagent message draft: {prompt_text}")
                },
            )]);

        if !prompt_text.is_empty() || flags.editing {
            let line_count = prompt_text.split('\n').count().max(1) as i32;
            let font_desc = draft_font_desc();
            let line_h =
                measure_line_height(self.draft_area.upcast_ref(), &font_desc).ceil() as i32;
            let desired_h =
                (line_count * line_h + DRAFT_LINE_PAD_PX * 2).max(line_h + DRAFT_LINE_PAD_PX * 2);
            let max_line_w = prompt_text
                .split('\n')
                .map(|line| {
                    let layout = self.draft_area.create_pango_layout(Some(line));
                    layout.set_font_description(Some(&font_desc));
                    let (w, _) = layout.pixel_size();
                    w
                })
                .max()
                .unwrap_or(0);
            self.draft_area
                .set_content_size((max_line_w + DRAFT_LINE_PAD_PX * 2).max(120), desired_h);
            self.draft_area.queue_draw();
            self.composer_box.append(&self.draft_scroller);
        }

        if flags.sending {
            let sending_lbl = gtk::Label::builder()
                .label("Sending\u{2026}")
                .xalign(0.0)
                .css_classes(["minga-text-body", "minga-muted"])
                .build();
            self.composer_box.append(&sending_lbl);
        } else if flags.editing {
            let footer = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::MD as i32)
                .valign(gtk::Align::Center)
                .build();
            let send_btn = gtk::Button::builder()
                .label("Send")
                .focus_on_click(false)
                .can_focus(false)
                .sensitive(!prompt_text.is_empty())
                .css_classes(["minga-subagent-send-btn"])
                .build();
            send_btn.set_tooltip_text(Some("Send to this subagent (Return)"));
            send_btn.update_property(&[gtk::accessible::Property::Label("Send to this subagent")]);
            if !prompt_text.is_empty() {
                send_btn.set_cursor_from_name(Some("pointer"));
            }
            {
                let sink = self.sink.clone();
                let window_id = pane.window_id;
                let token = pane.token.clone();
                send_btn.connect_clicked(move |_| {
                    sink.action(GuiAction::SubagentPeekAction(SubagentPeekAction::Submit {
                        window_id,
                        displayed: token.clone(),
                    }));
                });
            }
            footer.append(&send_btn);

            footer.append(&build_hint_pair("Esc", "\u{00b7} inspect"));
            self.composer_box.append(&footer);
        }
    }
}

impl Surface for SubagentPeekSurface {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::SubagentPeek
    }

    fn widget(&self) -> gtk::Widget {
        self.frame.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        let theme = model.committed.theme();
        if !theme.colors().is_empty() {
            let is_light = theme
                .color(ColorRole::Surface.slot())
                .is_some_and(crate::surface::which_key::is_light_rgb);
            self.set_light_theme(is_light);
        }
        if !model.chrome.is_open(SurfaceKind::SubagentPeek) {
            self.present_peek(None, None, None);
            return;
        }
        let child_transcript = model
            .committed
            .conversation()
            .peek()
            .map(|p| p.transcript());
        self.present_peek(
            model.chrome.subagent_peek(),
            model.chrome.subagent_peek_details(),
            child_transcript,
        );
    }
}

fn build_close_pill_content() -> gtk::Box {
    let pair = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::MD as i32)
        .valign(gtk::Align::Center)
        .build();
    let text_lbl = gtk::Label::builder()
        .label("Close")
        .single_line_mode(true)
        .css_classes(["minga-text-body", "minga-medium"])
        .build();
    let key_lbl = gtk::Label::builder()
        .label("q")
        .single_line_mode(true)
        .css_classes([
            "minga-text-small",
            "monospace",
            "minga-semibold",
            "minga-subagent-accent-ink",
        ])
        .build();
    pair.append(&text_lbl);
    pair.append(&key_lbl);
    pair
}

fn build_hint_pair(key: &str, label: &str) -> gtk::Box {
    let pair = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(metrics::spacing::XS as i32)
        .valign(gtk::Align::Center)
        .build();
    let key_lbl = gtk::Label::builder()
        .label(key)
        .single_line_mode(true)
        .css_classes([
            "minga-text-body",
            "monospace",
            "minga-semibold",
            "minga-subagent-accent-ink",
        ])
        .build();
    pair.append(&key_lbl);
    if !label.is_empty() {
        let text_lbl = gtk::Label::builder()
            .label(label)
            .single_line_mode(true)
            .css_classes(["minga-text-body", "minga-muted"])
            .build();
        pair.append(&text_lbl);
    }
    pair
}

fn build_detail_scroller(text: &str, padded: bool) -> gtk::ScrolledWindow {
    let lbl = gtk::Label::builder()
        .label(text)
        .xalign(0.0)
        .yalign(0.0)
        .hexpand(true)
        .wrap(true)
        .wrap_mode(pango::WrapMode::WordChar)
        .selectable(true)
        .css_classes(["minga-text-emphasis", "minga-subagent-secondary"])
        .build();
    if padded {
        let pad = metrics::spacing::MD as i32;
        lbl.set_margin_top(pad);
        lbl.set_margin_bottom(pad);
        lbl.set_margin_start(pad);
        lbl.set_margin_end(pad);
    }
    gtk::ScrolledWindow::builder()
        .hscrollbar_policy(gtk::PolicyType::Never)
        .vscrollbar_policy(gtk::PolicyType::Automatic)
        .min_content_height(DETAIL_MIN_HEIGHT_PX)
        .max_content_height(DETAIL_MAX_HEIGHT_PX)
        .propagate_natural_height(true)
        .hexpand(true)
        .child(&lbl)
        .build()
}

fn format_setting_metadata(details: &GuiSubagentPeekDetails) -> Option<String> {
    let model = checked_text(&details.model);
    let level = checked_text(&details.thinking_level);
    if details.model_source == SubagentSettingSource::Inherited
        && !model.is_empty()
        && details.thinking_source == SubagentSettingSource::Inherited
        && !level.is_empty()
    {
        return Some(format!("{model} \u{00b7} {level} \u{00b7} inherited"));
    }

    let mut parts = Vec::new();
    match details.model_source {
        SubagentSettingSource::Unavailable => parts.push("Model unavailable".to_string()),
        SubagentSettingSource::Unsupported => {}
        SubagentSettingSource::Inherited if !model.is_empty() => {
            parts.push(format!("{model} (inherited)"));
        }
        SubagentSettingSource::Explicit if !model.is_empty() => parts.push(model.into_owned()),
        _ => {}
    }

    match details.thinking_source {
        SubagentSettingSource::Unsupported => {}
        SubagentSettingSource::Unavailable => parts.push("Thinking unavailable".to_string()),
        SubagentSettingSource::Inherited if !level.is_empty() => {
            parts.push(format!("{level} (inherited)"));
        }
        SubagentSettingSource::Explicit if !level.is_empty() => {
            parts.push(level.into_owned());
        }
        _ => {}
    }

    if parts.is_empty() {
        None
    } else {
        Some(parts.join(" \u{00b7} "))
    }
}

fn build_brief_markdown_scroller(blocks: &[BriefMarkdownBlock]) -> gtk::ScrolledWindow {
    let container = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::SM as i32)
        .hexpand(true)
        .build();
    for block in blocks {
        match block.kind {
            BriefMarkdownBlockKind::Spacer => {}
            BriefMarkdownBlockKind::Rule => {
                container.append(
                    &gtk::Separator::builder()
                        .orientation(gtk::Orientation::Horizontal)
                        .build(),
                );
            }
            BriefMarkdownBlockKind::Heading => {
                let text = brief_block_markup(block);
                let lbl = gtk::Label::builder()
                    .use_markup(true)
                    .label(&text)
                    .xalign(0.0)
                    .wrap(true)
                    .wrap_mode(pango::WrapMode::WordChar)
                    .selectable(true)
                    .accessible_role(gtk::AccessibleRole::Heading)
                    .css_classes(["minga-text-emphasis", "minga-semibold"])
                    .build();
                container.append(&lbl);
            }
            BriefMarkdownBlockKind::CodeBlock => {
                let text = if block.lines.is_empty() {
                    checked_text(&block.code).into_owned()
                } else {
                    block
                        .lines
                        .iter()
                        .map(|line| {
                            line.runs
                                .iter()
                                .map(|r| checked_text(&r.text).into_owned())
                                .collect::<String>()
                        })
                        .collect::<Vec<_>>()
                        .join("\n")
                };
                let lbl = gtk::Label::builder()
                    .label(&text)
                    .xalign(0.0)
                    .wrap(false)
                    .selectable(true)
                    .css_classes(["minga-text-small", "monospace"])
                    .build();
                let scroller = gtk::ScrolledWindow::builder()
                    .hscrollbar_policy(gtk::PolicyType::Automatic)
                    .vscrollbar_policy(gtk::PolicyType::Never)
                    .child(&lbl)
                    .build();
                container.append(&scroller);
            }
            BriefMarkdownBlockKind::Table => {
                let grid = gtk::Grid::builder()
                    .column_spacing(metrics::spacing::MD as i32)
                    .row_spacing(metrics::spacing::XS as i32)
                    .build();
                for (col, cell) in block.header_cells.iter().enumerate() {
                    let align = match cell.alignment {
                        BriefTableAlignment::Center => 0.5,
                        BriefTableAlignment::Right => 1.0,
                        _ => 0.0,
                    };
                    let lbl = gtk::Label::builder()
                        .use_markup(true)
                        .label(brief_runs_markup(&cell.runs))
                        .xalign(align)
                        .selectable(true)
                        .css_classes(["minga-text-small", "minga-semibold"])
                        .build();
                    grid.attach(&lbl, col as i32, 0, 1, 1);
                }
                for (row_idx, row) in block.rows.iter().enumerate() {
                    for (col, cell) in row.cells.iter().enumerate() {
                        let align = block
                            .header_cells
                            .get(col)
                            .map(|h| match h.alignment {
                                BriefTableAlignment::Center => 0.5,
                                BriefTableAlignment::Right => 1.0,
                                _ => 0.0,
                            })
                            .unwrap_or(0.0);
                        let lbl = gtk::Label::builder()
                            .use_markup(true)
                            .label(brief_runs_markup(&cell.runs))
                            .xalign(align)
                            .selectable(true)
                            .css_classes(["minga-text-small"])
                            .build();
                        grid.attach(&lbl, col as i32, (row_idx + 1) as i32, 1, 1);
                    }
                }
                let scroller = gtk::ScrolledWindow::builder()
                    .hscrollbar_policy(gtk::PolicyType::Automatic)
                    .vscrollbar_policy(gtk::PolicyType::Never)
                    .child(&grid)
                    .build();
                container.append(&scroller);
            }
            BriefMarkdownBlockKind::Paragraph
            | BriefMarkdownBlockKind::ListItem
            | BriefMarkdownBlockKind::Blockquote => {
                let lbl = gtk::Label::builder()
                    .use_markup(true)
                    .label(brief_block_markup(block))
                    .xalign(0.0)
                    .wrap(true)
                    .wrap_mode(pango::WrapMode::WordChar)
                    .selectable(true)
                    .css_classes(["minga-text-body", "minga-subagent-secondary"])
                    .build();
                if block.kind == BriefMarkdownBlockKind::Blockquote {
                    lbl.set_margin_start(metrics::spacing::MD as i32);
                }
                container.append(&lbl);
            }
        }
    }
    gtk::ScrolledWindow::builder()
        .hscrollbar_policy(gtk::PolicyType::Never)
        .vscrollbar_policy(gtk::PolicyType::Automatic)
        .min_content_height(DETAIL_MIN_HEIGHT_PX)
        .max_content_height(DETAIL_MAX_HEIGHT_PX)
        .propagate_natural_height(true)
        .hexpand(true)
        .child(&container)
        .build()
}

fn brief_block_markup(block: &BriefMarkdownBlock) -> String {
    if !block.lines.is_empty() {
        block
            .lines
            .iter()
            .map(|line| brief_runs_markup(&line.runs))
            .collect::<Vec<_>>()
            .join("\n")
    } else {
        brief_runs_markup(&block.runs)
    }
}

fn brief_runs_markup(runs: &[BriefStyledRun]) -> String {
    let mut out = String::new();
    for run in runs {
        let escaped = glib::markup_escape_text(&checked_text(&run.text));
        let mut piece = escaped.to_string();
        if run.flags & 0x10 != 0 {
            piece = format!("<tt>{piece}</tt>");
        }
        if run.flags & 0x01 != 0 {
            piece = format!("<b>{piece}</b>");
        }
        if run.flags & 0x02 != 0 {
            piece = format!("<i>{piece}</i>");
        }
        if run.flags & 0x04 != 0 {
            piece = format!("<u>{piece}</u>");
        }
        out.push_str(&piece);
    }
    out
}

fn draft_font_desc() -> pango::FontDescription {
    let mut desc = pango::FontDescription::new();
    desc.set_family("monospace");
    desc.set_absolute_size(f64::from(metrics::TypeStep::Emphasis.px()) * f64::from(pango::SCALE));
    desc
}

fn measure_line_height(widget: &gtk::Widget, desc: &pango::FontDescription) -> f64 {
    let layout = widget.create_pango_layout(Some("Ag"));
    layout.set_font_description(Some(desc));
    let (_, h) = layout.pixel_size();
    f64::from(h.max(14))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pane_flags_decode_all_five_bits() {
        let f = PaneFlags::from_wire(0b10101);
        assert!(f.focused);
        assert!(!f.editing);
        assert!(f.brief_open);
        assert!(!f.sending);
        assert!(f.has_result);
        assert!(f.inspecting());

        let editing = PaneFlags::from_wire(0b00011);
        assert!(editing.focused);
        assert!(editing.editing);
        assert!(!editing.inspecting());
    }

    #[test]
    fn clamp_byte_column_stays_on_utf8_boundaries() {
        let s = "aé🚀b";
        // 'a' (0..1), 'é' (1..3), '🚀' (3..7), 'b' (7..8)
        assert_eq!(clamp_byte_column(s, 0), 0);
        assert_eq!(clamp_byte_column(s, 2), 1);
        assert_eq!(clamp_byte_column(s, 5), 3);
        assert_eq!(clamp_byte_column(s, 8), 8);
        assert_eq!(clamp_byte_column(s, 99), 8);
    }
}
