//! Shared 32 px Jump Bar rendered above split panes and task review frames (`SplitPaneHeaderView.swift`, `PaneHeaderMetrics`).
//!
//! File panes show leading folder breadcrumbs with width-aware compression (falling back to qualifier when the directory is empty), a Devicon or vector document icon, a `TypeStep::Emphasis` filename, an optional modified dot, and an optional trailing review counter. Agent panes show a state mark (or idle vector icon) and `Session › <goal>` (dropping `Session ›` when narrow so `<goal>` keeps the full bar width, or showing `Session` alone when untitled). When unfocused with a valid BEAM window target, clicking the bar sends [`GuiAction::FocusWindow`].

use std::cell::{Cell, RefCell};
use std::rc::Rc;

use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk::{cairo, glib, pango};
use gtk4 as gtk;
use minga_model::design_tokens::SpineState;
use minga_wire::generated::messages::{
    GuiAgentChatPaneTarget, PaneFileIcon, PaneFileIdentity, PaneReviewSource,
};
use minga_wire::outbound::GuiAction;

use crate::editor::columns::checked_text;
use crate::style::metrics::{TypeStep, pane_header};
use crate::style::motion;
use crate::surface::IntentSink;
use crate::surface::agent::pane_label::build_state_mark;

/// Width-aware breadcrumb compression tier (`SplitPaneHeaderView.FolderSegmentLayout`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FolderSegmentLayout {
    Full,
    CompressedMiddle,
    Tight,
    LeafOnly,
}

/// What a [`SplitPaneHeader`] renders on a given frame.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PaneHeaderKind {
    File {
        window_id: u16,
        generation: u64,
        identity: PaneFileIdentity,
        icon: Option<PaneFileIcon>,
        review_source: Option<PaneReviewSource>,
        available_width_px: i32,
    },
    Agent {
        status: u8,
        title: String,
        is_focused: bool,
        target: Option<GuiAgentChatPaneTarget>,
        available_width_px: i32,
        started_at_unix_ms: u64,
    },
}

mod host_imp {
    use super::*;

    #[derive(Default)]
    pub struct PaneHeaderHost {
        pub(super) child: RefCell<Option<gtk::Widget>>,
        pub(super) width_cap: Cell<i32>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for PaneHeaderHost {
        const NAME: &'static str = "MingaPaneHeaderHost";
        type Type = super::PaneHeaderHost;
        type ParentType = gtk::Widget;

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-pane-header-host");
        }
    }

    impl ObjectImpl for PaneHeaderHost {
        fn dispose(&self) {
            while let Some(child) = self.obj().first_child() {
                child.unparent();
            }
        }
    }

    impl WidgetImpl for PaneHeaderHost {
        fn request_mode(&self) -> gtk::SizeRequestMode {
            gtk::SizeRequestMode::ConstantSize
        }

        fn measure(&self, orientation: gtk::Orientation, for_size: i32) -> (i32, i32, i32, i32) {
            let child = self.child.borrow().clone();
            match orientation {
                gtk::Orientation::Horizontal => {
                    let cap = self.width_cap.get();
                    if cap > 0 {
                        // Report minimum 1 and natural `cap` so `gtk::Fixed` never widens the pane beyond its split column.
                        return (1, cap, -1, -1);
                    }
                    if let Some(c) = child {
                        let (_, nat, _, _) = c.measure(gtk::Orientation::Horizontal, for_size);
                        (1, nat.max(1), -1, -1)
                    } else {
                        (1, 1, -1, -1)
                    }
                }
                gtk::Orientation::Vertical => {
                    let h = pane_header::HEIGHT_PX as i32;
                    if let Some(c) = child {
                        let (min_v, nat_v, _, _) = c.measure(gtk::Orientation::Vertical, for_size);
                        (min_v.max(h), nat_v.max(h), -1, -1)
                    } else {
                        (h, h, -1, -1)
                    }
                }
                _ => (0, 0, -1, -1),
            }
        }

        fn size_allocate(&self, width: i32, height: i32, baseline: i32) {
            if let Some(child) = self.child.borrow().as_ref() {
                let _ = child.measure(gtk::Orientation::Horizontal, -1);
                let _ = child.measure(gtk::Orientation::Vertical, width.max(1));
                child.size_allocate(
                    &gtk::Allocation::new(0, 0, width.max(1), height.max(1)),
                    baseline,
                );
            }
        }
    }
}

glib::wrapper! {
    /// Width-capped host widget ensuring ellipsized headers never widen parent `gtk::Fixed` cells.
    pub struct PaneHeaderHost(ObjectSubclass<host_imp::PaneHeaderHost>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl PaneHeaderHost {
    fn new(child: &impl IsA<gtk::Widget>) -> PaneHeaderHost {
        let obj: PaneHeaderHost = glib::Object::new();
        let widget: gtk::Widget = child.clone().upcast();
        widget.set_parent(&obj);
        *obj.imp().child.borrow_mut() = Some(widget);
        obj.set_overflow(gtk::Overflow::Hidden);
        obj
    }

    fn set_width_cap(&self, width_px: i32) {
        let clamped = width_px.max(0);
        if self.imp().width_cap.get() != clamped {
            self.imp().width_cap.set(clamped);
            self.queue_resize();
        }
    }
}

/// Shared 32 px split-pane Jump Bar widget.
pub struct SplitPaneHeader {
    host: PaneHeaderHost,
    root: gtk::Box,
    prefix_box: gtk::Box,
    file_glyph: gtk::Label,
    fallback_icon_box: gtk::Box,
    mark_slot: gtk::Box,
    primary_label: gtk::Label,
    modified_dot: gtk::DrawingArea,
    review_badge: gtk::Label,
    elapsed_label: gtk::Label,
    elapsed_timer: Rc<RefCell<Option<glib::SourceId>>>,
    elapsed_anchor: Rc<Cell<u64>>,
    reference_now_unix_ms: Rc<Cell<Option<u64>>>,
    shown: Cell<bool>,
    click_target: Rc<Cell<(bool, u16, u64)>>,
    last_signature: RefCell<Option<CachedHeader>>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct CachedHeader {
    kind: CachedKind,
    focused: bool,
    window_id: u16,
    generation: u64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum CachedKind {
    File {
        basename: String,
        directory: String,
        qualifier: String,
        icon_glyph: String,
        icon_color: u32,
        modified: bool,
        review_ordinal: u32,
        review_total: u32,
        folder_layout: FolderSegmentLayout,
        compact_review: bool,
    },
    Agent {
        state: Option<SpineState>,
        title: String,
        show_session_prefix: bool,
        started_at_unix_ms: u64,
        reference_now_unix_ms: Option<u64>,
    },
}

impl SplitPaneHeader {
    /// Builds a hidden [`SplitPaneHeader`] wired to emit `FocusWindow` on unfocused clicks.
    pub fn new(sink: IntentSink) -> SplitPaneHeader {
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .valign(gtk::Align::Fill)
            .hexpand(true)
            .vexpand(false)
            .can_target(true)
            .css_classes(["minga-pane-header"])
            .build();
        root.set_size_request(-1, pane_header::HEIGHT_PX as i32);

        let overlay = gtk::Overlay::builder().hexpand(true).vexpand(true).build();

        let rail = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(0)
            .valign(gtk::Align::Fill)
            .hexpand(true)
            .vexpand(true)
            .css_classes(["minga-pane-header-rail"])
            .build();

        let underline = gtk::Box::builder()
            .hexpand(true)
            .vexpand(false)
            .valign(gtk::Align::End)
            .can_target(false)
            .css_classes(["minga-pane-header-underline"])
            .build();

        let prefix_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(pane_header::BREADCRUMB_GAP_PX as i32)
            .valign(gtk::Align::Center)
            .visible(false)
            .css_classes(["minga-pane-header-breadcrumbs"])
            .build();

        let file_glyph = gtk::Label::builder()
            .valign(gtk::Align::Center)
            .single_line_mode(true)
            .visible(false)
            .css_classes(["minga-pane-header-icon-glyph"])
            .build();

        let fallback_icon_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .valign(gtk::Align::Center)
            .visible(false)
            .css_classes(["minga-pane-header-icon"])
            .build();

        let mark_slot = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .valign(gtk::Align::Center)
            .visible(false)
            .css_classes(["minga-pane-header-mark"])
            .build();

        let primary_label = gtk::Label::builder()
            .xalign(0.0)
            .valign(gtk::Align::Center)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::Middle)
            .css_classes(["minga-pane-header-primary"])
            .build();

        let dot_sz = pane_header::MODIFIED_DOT_SIZE_PX as i32;
        let modified_dot = gtk::DrawingArea::builder()
            .content_width(dot_sz)
            .content_height(dot_sz)
            .valign(gtk::Align::Center)
            .visible(false)
            .accessible_role(gtk::AccessibleRole::Presentation)
            .css_classes(["minga-pane-header-dot"])
            .build();
        modified_dot.set_draw_func(|area, cr, w, h| {
            let rgba = area.color();
            cr.set_source_rgba(
                f64::from(rgba.red()),
                f64::from(rgba.green()),
                f64::from(rgba.blue()),
                f64::from(rgba.alpha()),
            );
            let r = f64::from(w.min(h)) / 2.0;
            cr.arc(
                f64::from(w) / 2.0,
                f64::from(h) / 2.0,
                r,
                0.0,
                std::f64::consts::TAU,
            );
            let _ = cr.fill();
        });

        let spacer = gtk::Box::builder().hexpand(true).build();

        let review_badge = gtk::Label::builder()
            .valign(gtk::Align::Center)
            .single_line_mode(true)
            .visible(false)
            .css_classes(["minga-pane-header-review"])
            .build();

        let elapsed_label = gtk::Label::builder()
            .valign(gtk::Align::Center)
            .single_line_mode(true)
            .visible(false)
            .css_classes(["minga-pane-header-elapsed", "monospace"])
            .build();

        rail.append(&mark_slot);
        rail.append(&prefix_box);
        rail.append(&file_glyph);
        rail.append(&fallback_icon_box);
        rail.append(&primary_label);
        rail.append(&modified_dot);
        rail.append(&spacer);
        rail.append(&review_badge);
        rail.append(&elapsed_label);

        overlay.set_child(Some(&rail));
        overlay.add_overlay(&underline);
        root.append(&overlay);

        let host = PaneHeaderHost::new(&root);
        host.set_visible(false);
        host.set_valign(gtk::Align::Start);
        host.set_hexpand(true);
        host.set_vexpand(false);

        let elapsed_timer: Rc<RefCell<Option<glib::SourceId>>> = Rc::new(RefCell::new(None));
        let elapsed_anchor = Rc::new(Cell::new(0_u64));
        let reference_now_unix_ms: Rc<Cell<Option<u64>>> = Rc::new(Cell::new(None));

        {
            let lbl_map = elapsed_label.clone();
            let timer_map = Rc::clone(&elapsed_timer);
            let anchor_map = Rc::clone(&elapsed_anchor);
            let ref_now_map = Rc::clone(&reference_now_unix_ms);
            elapsed_label.connect_map(move |_| {
                start_elapsed_timer(&lbl_map, &timer_map, &anchor_map, &ref_now_map);
            });
        }
        {
            let timer_unmap = Rc::clone(&elapsed_timer);
            elapsed_label.connect_unmap(move |_| {
                cancel_elapsed_timer(&timer_unmap);
            });
        }

        let click_target = Rc::new(Cell::new((true, 0_u16, 0_u64)));
        let click_ref = Rc::clone(&click_target);
        let gesture = gtk::GestureClick::builder().button(1).build();
        gesture.connect_released(move |_, _, _, _| {
            let (focused, window_id, generation) = click_ref.get();
            if !focused && window_id > 0 {
                sink.action(GuiAction::FocusWindow {
                    window_id,
                    generation,
                });
            }
        });
        host.add_controller(gesture);

        SplitPaneHeader {
            host,
            root,
            prefix_box,
            file_glyph,
            fallback_icon_box,
            mark_slot,
            primary_label,
            modified_dot,
            review_badge,
            elapsed_label,
            elapsed_timer,
            elapsed_anchor,
            reference_now_unix_ms,
            shown: Cell::new(false),
            click_target,
            last_signature: RefCell::new(None),
        }
    }

    /// The outer width-capped GTK widget.
    pub fn widget(&self) -> gtk::Widget {
        self.host.clone().upcast()
    }

    /// Bounds the natural width reported to parent `gtk::Fixed` containers (`0` for unconstrained).
    pub fn set_width_cap(&self, width_px: i32) {
        self.host.set_width_cap(width_px);
    }

    /// Whether the header is currently visible.
    pub fn is_shown(&self) -> bool {
        self.shown.get()
    }

    /// True when the header is visible, unfocused, and bound to a focusable window id.
    pub fn is_clickable(&self) -> bool {
        let (focused, window_id, _) = self.click_target.get();
        self.shown.get() && !focused && window_id > 0
    }

    /// Overrides the clock used for deterministic elapsed-time formatting in tests and captures.
    pub fn set_reference_now_unix_ms(&self, now_ms: Option<u64>) {
        self.reference_now_unix_ms.set(now_ms);
        if now_ms.is_some() {
            cancel_elapsed_timer(&self.elapsed_timer);
        }
        *self.last_signature.borrow_mut() = None;
    }

    /// Hides the header and clears its click target and elapsed timer.
    pub fn hide(&self) {
        self.shown.set(false);
        self.click_target.set((true, 0, 0));
        self.elapsed_anchor.set(0);
        cancel_elapsed_timer(&self.elapsed_timer);
        self.elapsed_label.set_visible(false);
        if self.host.is_visible() {
            self.host.set_visible(false);
        }
    }

    /// Updates the header contents, styling, click target, and accessibility label.
    pub fn update(&self, kind: &PaneHeaderKind) {
        let (window_id, generation, focused) = match kind {
            PaneHeaderKind::File {
                window_id,
                generation,
                identity,
                ..
            } => (*window_id, *generation, (identity.flags & 0x01) != 0),
            PaneHeaderKind::Agent {
                target, is_focused, ..
            } => (
                target.as_ref().map_or(0, |t| t.window_id),
                target.as_ref().map_or(0, |t| t.generation),
                *is_focused,
            ),
        };
        self.shown.set(true);
        self.click_target.set((focused, window_id, generation));
        self.host.set_visible(true);

        let is_agent = matches!(kind, PaneHeaderKind::Agent { .. });
        set_class(&self.root, "minga-pane-header-focused", focused);
        set_class(&self.root, "minga-pane-header-unfocused", !focused);
        set_class(&self.root, "minga-pane-header-agent", is_agent);
        set_class(&self.root, "minga-pane-header-file", !is_agent);

        match kind {
            PaneHeaderKind::File {
                identity,
                icon,
                review_source,
                available_width_px,
                ..
            } => self.update_file(
                focused,
                window_id,
                generation,
                identity,
                icon.as_ref(),
                review_source.as_ref(),
                *available_width_px,
            ),
            PaneHeaderKind::Agent {
                status,
                title,
                is_focused,
                target,
                available_width_px,
                started_at_unix_ms,
            } => self.update_agent(
                *status,
                title,
                *is_focused,
                target.as_ref().map_or(0, |t| t.window_id),
                target.as_ref().map_or(0, |t| t.generation),
                *available_width_px,
                *started_at_unix_ms,
            ),
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn update_file(
        &self,
        focused: bool,
        window_id: u16,
        generation: u64,
        identity: &PaneFileIdentity,
        icon: Option<&PaneFileIcon>,
        review_source: Option<&PaneReviewSource>,
        available_width_px: i32,
    ) {
        let basename = checked_text(&identity.basename).into_owned();
        let directory = checked_text(&identity.directory).into_owned();
        let qualifier = checked_text(&identity.qualifier).into_owned();
        let modified = (identity.flags & 0x02) != 0;
        let icon_glyph = icon
            .map(|i| checked_text(&i.icon).into_owned())
            .unwrap_or_default();
        let icon_color = icon.map_or(0, |i| i.color);
        let review_ordinal = review_source.map_or(0, |r| r.ordinal);
        let review_total = review_source.map_or(0, |r| r.total);
        let has_review = review_total > 0;
        let compact_review = available_width_px > 0 && available_width_px < 360;

        let (segments, folder_layout) = folder_segments(
            &directory,
            &qualifier,
            &basename,
            available_width_px,
            has_review,
            compact_review,
        );

        let signature = CachedHeader {
            kind: CachedKind::File {
                basename: basename.clone(),
                directory: directory.clone(),
                qualifier: qualifier.clone(),
                icon_glyph: icon_glyph.clone(),
                icon_color,
                modified,
                review_ordinal,
                review_total,
                folder_layout,
                compact_review,
            },
            focused,
            window_id,
            generation,
        };
        if self.last_signature.borrow().as_ref() == Some(&signature) {
            return;
        }
        *self.last_signature.borrow_mut() = Some(signature);

        self.mark_slot.set_visible(false);
        self.elapsed_anchor.set(0);
        cancel_elapsed_timer(&self.elapsed_timer);
        self.elapsed_label.set_visible(false);

        clear_box(&self.prefix_box);
        if segments.is_empty() {
            self.prefix_box.set_visible(false);
        } else {
            self.prefix_box.append(&build_folder_icon(
                pane_header::BREADCRUMB_ICON_SIZE_PX as i32,
            ));
            let chev_sz = pane_header::BREADCRUMB_CHEVRON_SIZE_PX as i32;
            for seg in &segments {
                let lbl = gtk::Label::builder()
                    .label(seg)
                    .valign(gtk::Align::Center)
                    .single_line_mode(true)
                    .css_classes(["minga-pane-header-crumb"])
                    .build();
                self.prefix_box.append(&lbl);
                self.prefix_box.append(&build_chevron_icon(chev_sz));
            }
            self.prefix_box.set_visible(true);
        }

        if icon_glyph.is_empty() {
            self.file_glyph.set_visible(false);
            clear_box(&self.fallback_icon_box);
            self.fallback_icon_box
                .append(&build_doc_icon(pane_header::ICON_SIZE_PX as i32));
            self.fallback_icon_box.set_visible(true);
        } else {
            self.fallback_icon_box.set_visible(false);
            self.file_glyph.set_label(&icon_glyph);
            if focused && icon_color != 0 {
                let r = (((icon_color >> 16) & 0xFF) as u16) * 257;
                let g = (((icon_color >> 8) & 0xFF) as u16) * 257;
                let b = ((icon_color & 0xFF) as u16) * 257;
                let attrs = pango::AttrList::new();
                attrs.insert(pango::AttrColor::new_foreground(r, g, b));
                self.file_glyph.set_attributes(Some(&attrs));
            } else {
                self.file_glyph.set_attributes(None);
            }
            self.file_glyph.set_visible(true);
        }

        let title_text = if basename.is_empty() {
            "[No Name]".to_string()
        } else {
            basename
        };
        self.primary_label
            .set_ellipsize(pango::EllipsizeMode::Middle);
        self.primary_label.set_label(&title_text);
        self.primary_label
            .set_tooltip_text(if directory.is_empty() {
                None
            } else {
                Some(&directory)
            });
        self.modified_dot.set_visible(modified);

        if has_review {
            let text = if compact_review {
                format!("{review_ordinal}/{review_total}")
            } else {
                format!("change {review_ordinal} of {review_total}")
            };
            self.review_badge.set_label(&text);
            self.review_badge.set_visible(true);
        } else {
            self.review_badge.set_visible(false);
        }

        let a11y = file_accessibility_label(
            &title_text,
            &directory,
            &qualifier,
            modified,
            has_review.then_some((review_ordinal, review_total)),
        );
        self.host
            .update_property(&[gtk::accessible::Property::Label(&a11y)]);
    }

    #[allow(clippy::too_many_arguments)]
    fn update_agent(
        &self,
        status: u8,
        title: &str,
        focused: bool,
        window_id: u16,
        generation: u64,
        available_width_px: i32,
        started_at_unix_ms: u64,
    ) {
        let state = SpineState::from_agent_status(status);
        let ref_now = self.reference_now_unix_ms.get();
        let elapsed_text = if started_at_unix_ms > 0 {
            let now_ms = ref_now.unwrap_or_else(current_unix_ms);
            Some(session_elapsed_label(started_at_unix_ms, now_ms))
        } else {
            None
        };
        let elapsed_reserve_px = elapsed_text.as_deref().map_or(0, |text| {
            let char_px = (TypeStep::Body.px() as f64 * 0.62).ceil() as i32;
            (pane_header::SECONDARY_TO_META_GAP_PX as i32) + (text.chars().count() as i32) * char_px
        });
        let show_session_prefix =
            should_show_agent_prefix_with_reserve(title, available_width_px, elapsed_reserve_px);
        let signature = CachedHeader {
            kind: CachedKind::Agent {
                state,
                title: title.to_string(),
                show_session_prefix,
                started_at_unix_ms,
                reference_now_unix_ms: ref_now,
            },
            focused,
            window_id,
            generation,
        };
        if self.last_signature.borrow().as_ref() == Some(&signature) {
            return;
        }
        *self.last_signature.borrow_mut() = Some(signature);

        self.file_glyph.set_visible(false);
        self.modified_dot.set_visible(false);
        self.review_badge.set_visible(false);

        clear_box(&self.mark_slot);
        clear_box(&self.fallback_icon_box);
        if let Some(s) = state {
            self.fallback_icon_box.set_visible(false);
            self.mark_slot
                .append(&build_state_mark(s, pane_header::ICON_SIZE_PX as i32));
            self.mark_slot.set_visible(true);
        } else {
            self.mark_slot.set_visible(false);
            self.fallback_icon_box
                .append(&build_agent_idle_icon(pane_header::ICON_SIZE_PX as i32));
            self.fallback_icon_box.set_visible(true);
        }

        clear_box(&self.prefix_box);
        if show_session_prefix {
            let prefix = gtk::Label::builder()
                .label("Session")
                .valign(gtk::Align::Center)
                .single_line_mode(true)
                .css_classes(["minga-pane-header-crumb"])
                .build();
            self.prefix_box.append(&prefix);
            self.prefix_box.append(&build_chevron_icon(
                pane_header::BREADCRUMB_CHEVRON_SIZE_PX as i32,
            ));
            self.prefix_box.set_visible(true);
        } else {
            self.prefix_box.set_visible(false);
        }

        // Leaf title matches `SplitPaneHeaderView.agentContent`: `<goal>` is the primary leaf (`13 pt` semibold when focused), or `"Session"` alone when untitled.
        self.primary_label.set_ellipsize(pango::EllipsizeMode::End);
        if title.is_empty() {
            self.primary_label.set_label("Session");
            self.primary_label.set_tooltip_text(None);
        } else {
            self.primary_label.set_label(title);
            self.primary_label.set_tooltip_text(Some(title));
        }

        let prev_anchor = self.elapsed_anchor.replace(started_at_unix_ms);
        if let Some(ref elapsed) = elapsed_text {
            self.elapsed_label.set_label(elapsed);
            self.elapsed_label
                .update_property(&[gtk::accessible::Property::Label(&format!(
                    "{elapsed} elapsed"
                ))]);
            self.elapsed_label.set_visible(true);
            if prev_anchor != started_at_unix_ms {
                cancel_elapsed_timer(&self.elapsed_timer);
            }
            if self.elapsed_label.is_mapped() {
                start_elapsed_timer(
                    &self.elapsed_label,
                    &self.elapsed_timer,
                    &self.elapsed_anchor,
                    &self.reference_now_unix_ms,
                );
            }
        } else {
            cancel_elapsed_timer(&self.elapsed_timer);
            self.elapsed_label.set_visible(false);
        }

        let base_a11y = agent_accessibility_label(title);
        let a11y = match elapsed_text {
            Some(ref e) => format!("{base_a11y}, {e} elapsed"),
            None => base_a11y,
        };
        self.host
            .update_property(&[gtk::accessible::Property::Label(&a11y)]);
    }
}

/// Formats the split conversation header's elapsed session time (`SplitPaneHeaderView.sessionElapsedLabel`).
#[must_use]
pub fn session_elapsed_label(started_at_unix_ms: u64, now_unix_ms: u64) -> String {
    let minutes = now_unix_ms.saturating_sub(started_at_unix_ms) / 60_000;
    format!("{minutes} min")
}

fn current_unix_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .ok()
        .and_then(|d| u64::try_from(d.as_millis()).ok())
        .unwrap_or(0)
}

fn cancel_elapsed_timer(timer: &Rc<RefCell<Option<glib::SourceId>>>) {
    if let Some(id) = timer.borrow_mut().take() {
        id.remove();
    }
}

fn start_elapsed_timer(
    label: &gtk::Label,
    timer: &Rc<RefCell<Option<glib::SourceId>>>,
    anchor: &Rc<Cell<u64>>,
    reference_now_unix_ms: &Rc<Cell<Option<u64>>>,
) {
    let started_at = anchor.get();
    if started_at == 0
        || timer.borrow().is_some()
        || reference_now_unix_ms.get().is_some()
        || motion::reduce_motion()
    {
        return;
    }
    let weak_lbl = label.downgrade();
    let cb_timer = Rc::clone(timer);
    let cb_anchor = Rc::clone(anchor);
    let cb_ref_now = Rc::clone(reference_now_unix_ms);
    let source = glib::timeout_add_seconds_local(60, move || {
        let Some(lbl) = weak_lbl.upgrade() else {
            *cb_timer.borrow_mut() = None;
            return glib::ControlFlow::Break;
        };
        let started = cb_anchor.get();
        if started == 0 || !lbl.is_mapped() || cb_ref_now.get().is_some() || motion::reduce_motion()
        {
            *cb_timer.borrow_mut() = None;
            return glib::ControlFlow::Break;
        }
        let elapsed = session_elapsed_label(started, current_unix_ms());
        lbl.set_label(&elapsed);
        lbl.update_property(&[gtk::accessible::Property::Label(&format!(
            "{elapsed} elapsed"
        ))]);
        glib::ControlFlow::Continue
    });
    *timer.borrow_mut() = Some(source);
}

/// Computes whether `Session › ` fits before `<goal>` in an agent header (`SplitPaneHeaderView.swift:320-330`).
pub fn should_show_agent_prefix(title: &str, available_width_px: i32) -> bool {
    should_show_agent_prefix_with_reserve(title, available_width_px, 0)
}

fn should_show_agent_prefix_with_reserve(
    title: &str,
    available_width_px: i32,
    trailing_reserve_px: i32,
) -> bool {
    if title.is_empty() {
        return false;
    }
    if available_width_px <= 0 {
        return true;
    }
    let prefix_char_px = (TypeStep::Body.px() as f64 * 0.62).ceil() as i32;
    let title_char_px = (TypeStep::Emphasis.px() as f64 * 0.66).ceil() as i32;
    let overhead = (pane_header::RAIL_PADDING_H_PX * 2
        + pane_header::ICON_SIZE_PX
        + pane_header::ICON_TO_TITLE_GAP_PX
        + pane_header::BREADCRUMB_CHEVRON_SIZE_PX
        + pane_header::BREADCRUMB_GAP_PX * 2) as i32
        + "Session".len() as i32 * prefix_char_px
        + trailing_reserve_px;
    let title_w = (title.chars().count() as i32).min(48) * title_char_px;
    overhead + title_w <= available_width_px
}

/// Computes the breadcrumb segments and compression tier that fit `available_width_px`, falling back to `qualifier` when `directory` is empty.
pub fn folder_segments(
    directory: &str,
    qualifier: &str,
    basename: &str,
    available_width_px: i32,
    has_review: bool,
    compact_review: bool,
) -> (Vec<String>, FolderSegmentLayout) {
    let dir_segs: Vec<String> = directory
        .split('/')
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .collect();
    let segs = if !dir_segs.is_empty() {
        dir_segs
    } else {
        let q = qualifier.trim();
        if q.is_empty() {
            return (Vec::new(), FolderSegmentLayout::Full);
        }
        vec![q.to_string()]
    };
    if available_width_px <= 0 {
        return (segs, FolderSegmentLayout::Full);
    }

    let crumb_char_px = (TypeStep::Body.px() as f64 * 0.62).ceil() as i32;
    let title_char_px = (TypeStep::Emphasis.px() as f64 * 0.66).ceil() as i32;
    let basename_chars = (basename.chars().count() as i32).clamp(4, 24);
    let review_px = if has_review {
        if compact_review { 48 } else { 112 }
    } else {
        0
    };
    let fixed_reserve = (pane_header::RAIL_PADDING_H_PX * 2
        + pane_header::ICON_SIZE_PX
        + pane_header::ICON_TO_TITLE_GAP_PX
        + pane_header::SECONDARY_TO_META_GAP_PX) as i32
        + basename_chars * title_char_px
        + review_px;
    let budget = available_width_px - fixed_reserve;

    let estimate = |items: &[String]| -> i32 {
        let gaps = pane_header::BREADCRUMB_GAP_PX as i32;
        let folder_icon = pane_header::BREADCRUMB_ICON_SIZE_PX as i32;
        let chev = pane_header::BREADCRUMB_CHEVRON_SIZE_PX as i32;
        let segs_px: i32 = items
            .iter()
            .map(|s| s.chars().count() as i32 * crumb_char_px + chev + gaps * 2)
            .sum();
        folder_icon + gaps + segs_px + pane_header::SECONDARY_TO_META_GAP_PX as i32
    };

    if estimate(&segs) <= budget {
        return (segs, FolderSegmentLayout::Full);
    }
    if segs.len() >= 3 {
        let compressed = vec![
            segs.first().cloned().unwrap_or_default(),
            "…".to_string(),
            segs.last().cloned().unwrap_or_default(),
        ];
        if estimate(&compressed) <= budget {
            return (compressed, FolderSegmentLayout::CompressedMiddle);
        }
    }
    let tight = if segs.len() >= 2 {
        vec!["…".to_string(), segs.last().cloned().unwrap_or_default()]
    } else {
        vec![segs[0].clone()]
    };
    if estimate(&tight) <= budget {
        return (tight, FolderSegmentLayout::Tight);
    }
    (Vec::new(), FolderSegmentLayout::LeafOnly)
}

/// Formats the accessibility label for a file Jump Bar (`SplitPaneHeaderView.accessibilityLabel`).
pub fn file_accessibility_label(
    basename: &str,
    directory: &str,
    qualifier: &str,
    modified: bool,
    review: Option<(u32, u32)>,
) -> String {
    let mut parts = vec![basename.to_string()];
    if !directory.is_empty() {
        parts.push(directory.to_string());
    } else if !qualifier.trim().is_empty() {
        parts.push(qualifier.trim().to_string());
    }
    if modified {
        parts.push("unsaved changes".to_string());
    }
    if let Some((ordinal, total)) = review
        && total > 0
    {
        parts.push(format!("change {ordinal} of {total}"));
    }
    parts.join(", ")
}

/// Formats the accessibility label for an agent Jump Bar (`SplitPaneHeaderView.accessibilityLabel`).
pub fn agent_accessibility_label(title: &str) -> String {
    if title.is_empty() {
        "Session".to_string()
    } else {
        format!("Session, {title}")
    }
}

fn set_class(widget: &impl IsA<gtk::Widget>, class_name: &str, enabled: bool) {
    if enabled {
        widget.add_css_class(class_name);
    } else {
        widget.remove_css_class(class_name);
    }
}

fn clear_box(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

fn build_chevron_icon(size_px: i32) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(size_px)
        .content_height(size_px)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes(["minga-pane-header-chevron"])
        .build();
    area.set_draw_func(move |widget, cr, width, height| {
        let rgba = widget.color();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let w = f64::from(width);
        let h = f64::from(height);
        cr.set_line_width(1.25);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        cr.move_to(w * 0.34, h * 0.22);
        cr.line_to(w * 0.66, h * 0.50);
        cr.line_to(w * 0.34, h * 0.78);
        let _ = cr.stroke();
    });
    area
}

fn build_folder_icon(size_px: i32) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(size_px)
        .content_height(size_px)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes(["minga-pane-header-folder-icon"])
        .build();
    area.set_draw_func(move |widget, cr, width, height| {
        let rgba = widget.color();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let w = f64::from(width);
        let h = f64::from(height);
        cr.set_line_width(1.1);
        cr.set_line_join(cairo::LineJoin::Round);
        cr.move_to(w * 0.10, h * 0.24);
        cr.line_to(w * 0.42, h * 0.24);
        cr.line_to(w * 0.52, h * 0.36);
        cr.line_to(w * 0.90, h * 0.36);
        cr.line_to(w * 0.90, h * 0.80);
        cr.line_to(w * 0.10, h * 0.80);
        cr.close_path();
        let _ = cr.stroke();
    });
    area
}

fn build_doc_icon(size_px: i32) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(size_px)
        .content_height(size_px)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes(["minga-pane-header-doc-icon"])
        .build();
    area.set_draw_func(move |widget, cr, width, height| {
        let rgba = widget.color();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let w = f64::from(width);
        let h = f64::from(height);
        cr.set_line_width(1.15);
        cr.set_line_join(cairo::LineJoin::Round);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.move_to(w * 0.22, h * 0.12);
        cr.line_to(w * 0.60, h * 0.12);
        cr.line_to(w * 0.78, h * 0.30);
        cr.line_to(w * 0.78, h * 0.88);
        cr.line_to(w * 0.22, h * 0.88);
        cr.close_path();
        let _ = cr.stroke();
        cr.move_to(w * 0.34, h * 0.50);
        cr.line_to(w * 0.66, h * 0.50);
        cr.move_to(w * 0.34, h * 0.68);
        cr.line_to(w * 0.60, h * 0.68);
        let _ = cr.stroke();
    });
    area
}

fn build_agent_idle_icon(size_px: i32) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(size_px)
        .content_height(size_px)
        .valign(gtk::Align::Center)
        .accessible_role(gtk::AccessibleRole::Presentation)
        .css_classes(["minga-pane-header-agent-icon"])
        .build();
    area.set_draw_func(move |widget, cr, width, height| {
        let rgba = widget.color();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let w = f64::from(width);
        let h = f64::from(height);
        cr.set_line_width(1.15);
        cr.rectangle(w * 0.24, h * 0.24, w * 0.52, h * 0.52);
        let _ = cr.stroke();
        for frac in [0.38, 0.62] {
            cr.move_to(w * frac, h * 0.10);
            cr.line_to(w * frac, h * 0.24);
            cr.move_to(w * frac, h * 0.76);
            cr.line_to(w * frac, h * 0.90);
            cr.move_to(w * 0.10, h * frac);
            cr.line_to(w * 0.24, h * frac);
            cr.move_to(w * 0.76, h * frac);
            cr.line_to(w * 0.90, h * frac);
        }
        let _ = cr.stroke();
    });
    area
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn folder_breadcrumbs_compress_from_full_to_leaf_only_as_width_shrinks() {
        let dir = "rust/minga-gtk/src/surface/agent";
        assert_eq!(
            folder_segments(dir, "", "pane_label.rs", 900, false, false),
            (
                vec![
                    "rust".into(),
                    "minga-gtk".into(),
                    "src".into(),
                    "surface".into(),
                    "agent".into()
                ],
                FolderSegmentLayout::Full
            )
        );
        assert_eq!(
            folder_segments(dir, "", "pane_label.rs", 390, false, false),
            (
                vec!["rust".into(), "…".into(), "agent".into()],
                FolderSegmentLayout::CompressedMiddle
            )
        );
        assert_eq!(
            folder_segments(dir, "", "pane_label.rs", 290, false, false),
            (vec!["…".into(), "agent".into()], FolderSegmentLayout::Tight)
        );
        assert_eq!(
            folder_segments(dir, "", "pane_label.rs", 160, false, false),
            (Vec::<String>::new(), FolderSegmentLayout::LeafOnly)
        );
        // Empty directory falls back to qualifier when wide enough.
        assert_eq!(
            folder_segments("", "[scratch]", "notes.md", 600, false, false),
            (vec!["[scratch]".into()], FolderSegmentLayout::Full)
        );
    }

    #[test]
    fn agent_session_prefix_shows_when_wide_and_drops_when_narrow_or_untitled() {
        assert!(!should_show_agent_prefix("", 900));
        assert!(should_show_agent_prefix("Fix scroll sync", 900));
        assert!(!should_show_agent_prefix(
            "Fix scroll sync with a longer goal",
            220
        ));
    }

    #[test]
    fn accessibility_labels_include_state_and_metadata() {
        assert_eq!(
            file_accessibility_label("editor.rs", "src/surface", "", true, Some((2, 5))),
            "editor.rs, src/surface, unsaved changes, change 2 of 5"
        );
        assert_eq!(
            file_accessibility_label("*Messages*", "", "system", false, None),
            "*Messages*, system"
        );
        assert_eq!(
            file_accessibility_label("init.lua", "", "", false, None),
            "init.lua"
        );
        assert_eq!(agent_accessibility_label(""), "Session");
        assert_eq!(
            agent_accessibility_label("Fix scroll sync"),
            "Session, Fix scroll sync"
        );
    }

    #[test]
    fn session_elapsed_label_formats_whole_minutes_and_reserves_width() {
        assert_eq!(session_elapsed_label(10_000, 9_000), "0 min");
        assert_eq!(session_elapsed_label(0, 59_999), "0 min");
        assert_eq!(session_elapsed_label(0, 60_000), "1 min");
        assert_eq!(session_elapsed_label(0, 12 * 60_000 + 45_000), "12 min");
        assert!(should_show_agent_prefix_with_reserve("Fix bug", 400, 50));
        assert!(!should_show_agent_prefix_with_reserve("Fix bug", 200, 80));
    }
}
