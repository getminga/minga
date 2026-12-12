//! Which-key (`gui_which_key`, 0x72; the `V41WhichKey` board; `docs/design/surfaces.md`, "Which-key"; `docs/design/anatomy.md`, "Which-key panel").
//!
//! Anchored above the modeline: breadcrumb and panel hints on top, then sections in columns (split every 12 rows), wrapped into bands when narrower than the window and scrollable vertically if even wrapped bands exceed the window height. Fades in and out in 120 ms (`WhichKeyOverlay.fadeDuration`, `macos/Sources/Views/Overlays/WhichKeyOverlay.swift:35-40`), or 0 ms under Reduce Motion (`style::motion::reduce_motion()`). Clicking an entry sends `which_key_press`; clicking an ancestor crumb sends `which_key_back`.

use std::cell::RefCell;
use std::rc::Rc;

use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk::{cairo, glib};
use gtk4 as gtk;
use minga_wire::hand::gui_which_key::{Entry, WhichKeyPanel};
use minga_wire::outbound::GuiAction;

use super::{IntentSink, Presented, Surface, SurfaceKind};
use crate::editor::columns::checked_text;
use crate::style::{self, metrics};

/// `WhichKeyOverlay.fadeDuration` (`macos/Sources/Views/Overlays/WhichKeyOverlay.swift:35`): 120 ms.
pub const FADE_DURATION_MS: u32 = 120;

/// `WhichKeyOverlay.maxRowsPerColumn` (`macos/Sources/Views/Overlays/WhichKeyOverlay.swift:33`).
pub const MAX_ROWS_PER_COLUMN: usize = 12;

/// One section of consecutive entries sharing a `section` title.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Section<'a> {
    pub title: String,
    pub entries: Vec<&'a Entry>,
}

/// One laid-out column: a chunk of up to `MAX_ROWS_PER_COLUMN` entries from one section.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Column<'a> {
    pub title: String,
    pub has_heading: bool,
    pub entries: Vec<&'a Entry>,
}

/// Groups consecutive entries by `section` and splits sections taller than `max_rows` into columns, matching `WhichKeyState.sections` (`WhichKeyState.swift:31-41`) and `WhichKeyLayout.columns` (`WhichKeyOverlay.swift:363-389`).
pub fn build_columns<'a>(entries: &'a [Entry], max_rows: usize) -> Vec<Column<'a>> {
    let mut sections: Vec<Section<'a>> = Vec::new();
    for entry in entries {
        let title = checked_text(&entry.section).into_owned();
        if let Some(last) = sections.last_mut()
            && last.title == title
        {
            last.entries.push(entry);
        } else {
            sections.push(Section {
                title,
                entries: vec![entry],
            });
        }
    }
    let titled = sections.iter().any(|s| !s.title.is_empty());
    let rows = max_rows.max(1);
    let mut columns = Vec::new();
    for section in sections {
        for (idx, chunk) in section.entries.chunks(rows).enumerate() {
            columns.push(Column {
                title: if idx == 0 {
                    section.title.clone()
                } else {
                    String::new()
                },
                has_heading: titled,
                entries: chunk.to_vec(),
            });
        }
    }
    columns
}

/// One placed column rectangle in `ColumnFlow`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FlowRect {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

/// Arranges columns left-to-right with `column_gap` and wraps into bands separated by `band_gap` when a column would pass `max_width`, matching `WhichKeyColumnFlow.arrangement` (`WhichKeyOverlay.swift:326-348`).
pub fn arrange_columns(
    sizes: &[(i32, i32)],
    max_width: i32,
    column_gap: i32,
    band_gap: i32,
) -> ((i32, i32), Vec<FlowRect>) {
    let width = max_width.max(1);
    let mut rects = Vec::with_capacity(sizes.len());
    let mut x = 0i32;
    let mut y = 0i32;
    let mut band_height = 0i32;
    let mut used_width = 0i32;
    for &(col_w, col_h) in sizes {
        let col_w = col_w.min(width).max(0);
        let col_h = col_h.max(0);
        if x > 0 && x.saturating_add(column_gap).saturating_add(col_w) > width {
            y = y.saturating_add(band_height).saturating_add(band_gap);
            x = 0;
            band_height = 0;
        }
        if x > 0 {
            x = x.saturating_add(column_gap);
        }
        rects.push(FlowRect {
            x,
            y,
            width: col_w,
            height: col_h,
        });
        x = x.saturating_add(col_w);
        used_width = used_width.max(x);
        band_height = band_height.max(col_h);
    }
    ((used_width, y.saturating_add(band_height)), rects)
}

/// Transition duration for the which-key fade: 120 ms, or 0 ms under Reduce Motion (`WhichKeyOverlay.swift:35-40`).
pub fn fade_duration_ms(reduce_motion: bool) -> u32 {
    if reduce_motion { 0 } else { FADE_DURATION_MS }
}

fn tone_class(tone: u8) -> &'static str {
    match tone {
        1 => "minga-tone-needs-you",
        2 => "minga-tone-failure",
        _ => "minga-muted",
    }
}

mod flow_imp {
    use super::*;

    #[derive(Default)]
    pub struct ColumnFlow {
        pub(super) column_gap: std::cell::Cell<i32>,
        pub(super) band_gap: std::cell::Cell<i32>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for ColumnFlow {
        const NAME: &'static str = "MingaWhichKeyFlow";
        type Type = super::ColumnFlow;
        type ParentType = gtk::Widget;

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-which-key-flow");
            klass.set_accessible_role(gtk::AccessibleRole::Group);
        }
    }

    impl ObjectImpl for ColumnFlow {
        fn dispose(&self) {
            while let Some(child) = self.obj().first_child() {
                child.unparent();
            }
        }
    }

    impl WidgetImpl for ColumnFlow {
        fn request_mode(&self) -> gtk::SizeRequestMode {
            gtk::SizeRequestMode::HeightForWidth
        }

        fn measure(&self, orientation: gtk::Orientation, for_size: i32) -> (i32, i32, i32, i32) {
            let children = self.obj().children();
            if children.is_empty() {
                return (0, 0, -1, -1);
            }
            let column_gap = self.column_gap.get();
            let band_gap = self.band_gap.get();
            match orientation {
                gtk::Orientation::Horizontal => {
                    let mut min_w = 0i32;
                    let mut nat_w = 0i32;
                    for (idx, child) in children.iter().enumerate() {
                        let (c_min, c_nat, _, _) = child.measure(gtk::Orientation::Horizontal, -1);
                        min_w = min_w.max(c_min);
                        if idx > 0 {
                            nat_w = nat_w.saturating_add(column_gap);
                        }
                        nat_w = nat_w.saturating_add(c_nat);
                    }
                    (min_w, nat_w.max(min_w), -1, -1)
                }
                gtk::Orientation::Vertical => {
                    let width = if for_size < 0 { i32::MAX } else { for_size };
                    let sizes: Vec<(i32, i32)> = children
                        .iter()
                        .map(|child| {
                            let (c_min, c_nat, _, _) =
                                child.measure(gtk::Orientation::Horizontal, -1);
                            let col_w = c_nat.min(width).max(c_min.min(width));
                            let (_, col_h, _, _) = child.measure(gtk::Orientation::Vertical, col_w);
                            (col_w, col_h)
                        })
                        .collect();
                    let ((_, total_h), _) = arrange_columns(&sizes, width, column_gap, band_gap);
                    (total_h, total_h, -1, -1)
                }
                _ => (0, 0, -1, -1),
            }
        }

        fn size_allocate(&self, width: i32, _height: i32, _baseline: i32) {
            let children = self.obj().children();
            if children.is_empty() {
                return;
            }
            let column_gap = self.column_gap.get();
            let band_gap = self.band_gap.get();
            let sizes: Vec<(i32, i32)> = children
                .iter()
                .map(|child| {
                    let (c_min, c_nat, _, _) = child.measure(gtk::Orientation::Horizontal, -1);
                    let col_w = c_nat.min(width).max(c_min.min(width));
                    let (_, col_h, _, _) = child.measure(gtk::Orientation::Vertical, col_w);
                    (col_w, col_h)
                })
                .collect();
            let (_, rects) = arrange_columns(&sizes, width, column_gap, band_gap);
            for (child, rect) in children.iter().zip(rects) {
                child.size_allocate(
                    &gtk::Allocation::new(rect.x, rect.y, rect.width, rect.height),
                    -1,
                );
            }
        }
    }
}

glib::wrapper! {
    pub struct ColumnFlow(ObjectSubclass<flow_imp::ColumnFlow>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl ColumnFlow {
    pub fn new(column_gap: i32, band_gap: i32) -> ColumnFlow {
        let obj: ColumnFlow = glib::Object::new();
        obj.imp().column_gap.set(column_gap);
        obj.imp().band_gap.set(band_gap);
        obj
    }

    pub fn clear(&self) {
        while let Some(child) = self.first_child() {
            child.unparent();
        }
    }

    pub fn append(&self, child: &impl IsA<gtk::Widget>) {
        child.set_parent(self);
    }

    fn children(&self) -> Vec<gtk::Widget> {
        let mut items = Vec::new();
        let mut cursor = self.first_child();
        while let Some(child) = cursor {
            cursor = child.next_sibling();
            if child.should_layout() {
                items.push(child);
            }
        }
        items
    }
}

mod frame_imp {
    use super::*;

    #[derive(Default)]
    pub struct WhichKeyFrame {
        pub(super) margin: std::cell::Cell<i32>,
        pub(super) header: RefCell<Option<gtk::Box>>,
        pub(super) flow: RefCell<Option<ColumnFlow>>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for WhichKeyFrame {
        const NAME: &'static str = "MingaWhichKeyFrame";
        type Type = super::WhichKeyFrame;
        type ParentType = gtk::Widget;

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-which-key-frame");
        }
    }

    impl ObjectImpl for WhichKeyFrame {
        fn dispose(&self) {
            while let Some(child) = self.obj().first_child() {
                child.unparent();
            }
        }
    }

    impl WhichKeyFrame {
        /// Horizontal `(min, nat)` width of the inner panel, including its CSS padding and 1 px border.
        fn panel_horizontal(&self, child: &gtk::Widget) -> (i32, i32) {
            let extra = (metrics::spacing::LG as i32) * 2 + 2;
            let (c_min, c_nat, _, _) = child.measure(gtk::Orientation::Horizontal, -1);
            let (h_min, h_nat) = self.header.borrow().as_ref().map_or((0, 0), |h| {
                let (a, b, _, _) = h.measure(gtk::Orientation::Horizontal, -1);
                (a, b)
            });
            let (f_min, f_nat) = self.flow.borrow().as_ref().map_or((0, 0), |f| {
                let (a, b, _, _) = f.measure(gtk::Orientation::Horizontal, -1);
                (a, b)
            });
            (
                c_min
                    .max(h_min.saturating_add(extra))
                    .max(f_min.saturating_add(extra)),
                c_nat
                    .max(h_nat.saturating_add(extra))
                    .max(f_nat.saturating_add(extra)),
            )
        }
        /// Vertical `(min, nat)` height of the inner panel at `panel_w`, including CSS padding, 1 px border, and wrapped flow height.
        fn panel_vertical(&self, child: &gtk::Widget, panel_w: i32) -> (i32, i32) {
            let extra_h = (metrics::spacing::LG as i32) * 2 + 2;
            let extra_v = (metrics::spacing::MD as i32) * 2 + 2;
            let content_w = panel_w.saturating_sub(extra_h).max(1);
            let (c_min, c_nat, _, _) = child.measure(gtk::Orientation::Vertical, panel_w);
            let (h_min, h_nat) = self.header.borrow().as_ref().map_or((0, 0), |h| {
                let (a, b, _, _) = h.measure(gtk::Orientation::Vertical, content_w);
                (a, b)
            });
            // `GtkScrolledWindow` with `propagate_natural_width(false)` queries its child with `for_size = -1`, so query `ColumnFlow` directly at `content_w` to preserve band-wrapped height.
            let (f_min, f_nat) = self.flow.borrow().as_ref().map_or((0, 0), |f| {
                let (a, b, _, _) = f.measure(gtk::Orientation::Vertical, content_w);
                (a, b)
            });
            let wrapped_nat = h_nat.saturating_add(f_nat).saturating_add(extra_v);
            let wrapped_min = h_min
                .saturating_add(f_min.min(c_min))
                .saturating_add(extra_v);
            (c_min.max(wrapped_min), c_nat.max(wrapped_nat))
        }
    }

    impl WidgetImpl for WhichKeyFrame {
        fn request_mode(&self) -> gtk::SizeRequestMode {
            gtk::SizeRequestMode::HeightForWidth
        }

        fn measure(&self, orientation: gtk::Orientation, for_size: i32) -> (i32, i32, i32, i32) {
            let Some(child) = self.obj().first_child() else {
                return (0, 0, -1, -1);
            };
            let m = self.margin.get();
            match orientation {
                gtk::Orientation::Horizontal => {
                    let (p_min, p_nat) = self.panel_horizontal(&child);
                    (
                        p_min.saturating_add(2 * m),
                        p_nat.saturating_add(2 * m),
                        -1,
                        -1,
                    )
                }
                gtk::Orientation::Vertical => {
                    let avail_w = if for_size < 0 {
                        i32::MAX
                    } else {
                        for_size.saturating_sub(2 * m).max(1)
                    };
                    let (p_min_w, p_nat_w) = self.panel_horizontal(&child);
                    let panel_w = p_nat_w.min(avail_w).max(p_min_w.min(avail_w));
                    let (c_min_h, c_nat_h) = self.panel_vertical(&child, panel_w);
                    (
                        c_min_h.saturating_add(2 * m),
                        c_nat_h.saturating_add(2 * m),
                        -1,
                        -1,
                    )
                }
                _ => (0, 0, -1, -1),
            }
        }

        fn contains(&self, x: f64, y: f64) -> bool {
            let Some(child) = self.obj().first_child() else {
                return false;
            };
            child.compute_bounds(&*self.obj()).is_some_and(|bounds| {
                bounds.contains_point(&gtk::graphene::Point::new(x as f32, y as f32))
            })
        }

        fn size_allocate(&self, width: i32, height: i32, _baseline: i32) {
            let Some(child) = self.obj().first_child() else {
                return;
            };
            let m = self.margin.get();
            let avail_w = width.saturating_sub(2 * m).max(1);
            let avail_h = height.saturating_sub(2 * m).max(1);
            let (p_min_w, p_nat_w) = self.panel_horizontal(&child);
            let panel_w = p_nat_w.min(avail_w).max(p_min_w.min(avail_w));
            let (_, c_nat_h) = self.panel_vertical(&child, panel_w);
            let panel_h = c_nat_h.min(avail_h);
            let x = ((width - panel_w) / 2).max(m);
            let y = (height - m - panel_h).max(m);
            child.size_allocate(&gtk::Allocation::new(x, y, panel_w, panel_h), -1);
        }
    }
}

glib::wrapper! {
    pub struct WhichKeyFrame(ObjectSubclass<frame_imp::WhichKeyFrame>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl WhichKeyFrame {
    pub fn new(margin: i32) -> WhichKeyFrame {
        let obj: WhichKeyFrame = glib::Object::new();
        obj.imp().margin.set(margin);
        obj
    }

    pub fn set_child(&self, child: &impl IsA<gtk::Widget>) {
        while let Some(existing) = self.first_child() {
            existing.unparent();
        }
        child.set_parent(self);
    }
}

/// The GTK4 which-key surface (`SurfaceKind::WhichKey`).
pub struct WhichKey {
    frame: WhichKeyFrame,
    panel: gtk::Box,
    header_crumbs: gtk::Box,
    header_hints: gtk::Box,
    flow: ColumnFlow,
    sink: IntentSink,
    current_panel: RefCell<Option<WhichKeyPanel>>,
    /// The `path` of the currently presented panel; stale click closures compare against this before sending actions.
    active_path: Rc<RefCell<Option<Vec<u8>>>>,
    open: Rc<std::cell::Cell<bool>>,
    hide_timer: Rc<RefCell<Option<glib::SourceId>>>,
}

impl WhichKey {
    pub fn new(sink: IntentSink) -> WhichKey {
        let frame = WhichKeyFrame::new(metrics::spacing::MD as i32);
        frame.set_visible(false);
        frame.set_can_target(false);

        let panel = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .css_classes(["minga-which-key"])
            .build();
        panel.update_property(&[gtk::accessible::Property::Label("Which-key")]);

        let header = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .css_classes(["minga-wk-header"])
            .build();

        let header_crumbs = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .valign(gtk::Align::Baseline)
            .build();

        let spacer = gtk::Box::builder().hexpand(true).build();

        let header_hints = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XL as i32)
            .valign(gtk::Align::Baseline)
            .build();

        header.append(&header_crumbs);
        header.append(&spacer);
        header.append(&header_hints);
        panel.append(&header);

        let flow = ColumnFlow::new(metrics::spacing::PANEL as i32, metrics::spacing::MD as i32);
        let scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_height(true)
            .propagate_natural_width(false)
            .child(&flow)
            .build();
        panel.append(&scroll);

        *frame.imp().header.borrow_mut() = Some(header);
        *frame.imp().flow.borrow_mut() = Some(flow.clone());
        frame.set_child(&panel);

        WhichKey {
            frame,
            panel,
            header_crumbs,
            header_hints,
            flow,
            sink,
            current_panel: RefCell::new(None),
            active_path: Rc::new(RefCell::new(None)),
            open: Rc::new(std::cell::Cell::new(false)),
            hide_timer: Rc::new(RefCell::new(None)),
        }
    }

    pub fn is_open(&self) -> bool {
        self.open.get()
    }

    /// The fade duration in milliseconds for the current Reduce Motion setting (`WhichKeyOverlay.fadeDuration`).
    pub fn fade_duration_ms(&self) -> u32 {
        fade_duration_ms(style::reduce_motion())
    }

    /// Presents one `WhichKeyPanel` directly (used by `Surface::present` and visual/unit tests).
    pub fn set_panel(&self, panel: Option<&WhichKeyPanel>) {
        let visible_panel = panel.filter(|p| !p.entries.is_empty());
        let same = self.current_panel.borrow().as_ref() == visible_panel;
        if same {
            return;
        }
        *self.current_panel.borrow_mut() = visible_panel.cloned();
        *self.active_path.borrow_mut() = visible_panel.map(|p| p.path.clone());

        if let Some(timer) = self.hide_timer.borrow_mut().take() {
            timer.remove();
        }
        let reduce = style::reduce_motion();
        if reduce {
            self.panel.add_css_class("minga-wk-instant");
        } else {
            self.panel.remove_css_class("minga-wk-instant");
        }

        match visible_panel {
            None => {
                self.open.set(false);
                self.frame.set_can_target(false);
                self.panel.remove_css_class("minga-wk-open");
                if reduce {
                    self.frame.set_visible(false);
                } else {
                    let frame = self.frame.clone();
                    let open = Rc::clone(&self.open);
                    let timer_slot = Rc::clone(&self.hide_timer);
                    let id = glib::timeout_add_local_once(
                        std::time::Duration::from_millis(u64::from(FADE_DURATION_MS)),
                        move || {
                            *timer_slot.borrow_mut() = None;
                            if !open.get() {
                                frame.set_visible(false);
                            }
                        },
                    );
                    *self.hide_timer.borrow_mut() = Some(id);
                }
            }
            Some(panel) => {
                let was_open = self.open.get();
                self.open.set(true);
                self.rebuild_header(panel);
                self.rebuild_columns(panel);
                self.frame.set_can_target(true);
                self.frame.set_visible(true);
                if reduce || was_open {
                    self.panel.add_css_class("minga-wk-open");
                } else {
                    let widget = self.panel.clone();
                    let open = Rc::clone(&self.open);
                    glib::idle_add_local_once(move || {
                        if open.get() {
                            widget.add_css_class("minga-wk-open");
                        }
                    });
                }
            }
        }
    }

    fn rebuild_header(&self, panel: &WhichKeyPanel) {
        clear_box(&self.header_crumbs);
        clear_box(&self.header_hints);

        for (index, crumb) in panel.crumbs.iter().enumerate() {
            if index > 0 {
                let sep = gtk::Label::builder()
                    .label("›")
                    .valign(gtk::Align::Baseline)
                    .css_classes(["minga-text-small", "minga-muted"])
                    .build();
                self.header_crumbs.append(&sep);
            }
            let key_text = checked_text(&crumb.key);
            let label_text = checked_text(&crumb.label);

            let content = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .valign(gtk::Align::Baseline)
                .build();
            let key_label = gtk::Label::builder()
                .label(key_text.as_ref())
                .valign(gtk::Align::Baseline)
                .css_classes(["minga-wk-crumb-key", "monospace", "minga-text-small"])
                .build();
            content.append(&key_label);
            if !label_text.is_empty() {
                let name_label = gtk::Label::builder()
                    .label(label_text.as_ref())
                    .valign(gtk::Align::Baseline)
                    .single_line_mode(true)
                    .ellipsize(gtk::pango::EllipsizeMode::End)
                    .css_classes(["minga-wk-crumb-label", "minga-text-small"])
                    .build();
                content.append(&name_label);
            }

            let accessible_name = if label_text.is_empty() {
                key_text.to_string()
            } else {
                format!("{key_text} {label_text}")
            };

            if crumb.path == panel.path {
                content.update_property(&[gtk::accessible::Property::Label(&accessible_name)]);
                self.header_crumbs.append(&content);
            } else {
                let button = gtk::Button::builder()
                    .child(&content)
                    .valign(gtk::Align::Baseline)
                    .css_classes(["flat", "minga-wk-crumb"])
                    .focus_on_click(false)
                    .can_focus(false)
                    .build();
                button.set_cursor_from_name(Some("pointer"));
                let crumb_path_text = checked_text(&crumb.path);
                button.set_tooltip_text(Some(&format!("Back to {crumb_path_text}")));
                button.update_property(&[gtk::accessible::Property::Label(&format!(
                    "Back to {accessible_name}"
                ))]);

                let offered_panel_path = panel.path.clone();
                let target_path = crumb.path.clone();
                let active_path = Rc::clone(&self.active_path);
                let sink = self.sink.clone();
                button.connect_clicked(move |_| {
                    if active_path.borrow().as_ref() == Some(&offered_panel_path) {
                        sink.action(GuiAction::WhichKeyBack {
                            path: target_path.clone(),
                        });
                    }
                });
                self.header_crumbs.append(&button);
            }
        }

        if !panel.count.is_empty() {
            let count_text = checked_text(&panel.count);
            let count_label = gtk::Label::builder()
                .label(count_text.as_ref())
                .valign(gtk::Align::Baseline)
                .single_line_mode(true)
                .css_classes(["minga-text-caption", tone_class(panel.count_tone)])
                .build();
            self.header_crumbs.append(&count_label);
        }

        for hint in &panel.hints {
            let hint_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .valign(gtk::Align::Baseline)
                .build();
            let key = checked_text(&hint.key);
            let label = checked_text(&hint.label);
            if key.as_ref() == "⌫" {
                hint_box.append(&build_backspace_icon());
            } else {
                let key_widget = gtk::Label::builder()
                    .label(key.as_ref())
                    .valign(gtk::Align::Baseline)
                    .css_classes(["minga-wk-hint-key", "monospace", "minga-text-small"])
                    .build();
                hint_box.append(&key_widget);
            }
            let label_widget = gtk::Label::builder()
                .label(label.as_ref())
                .valign(gtk::Align::Baseline)
                .css_classes(["minga-text-caption", "minga-muted"])
                .build();
            hint_box.append(&label_widget);
            self.header_hints.append(&hint_box);
        }
    }

    fn rebuild_columns(&self, panel: &WhichKeyPanel) {
        self.flow.clear();
        let columns = build_columns(&panel.entries, MAX_ROWS_PER_COLUMN);
        let offered_path = panel.path.clone();

        for column in columns {
            let col_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .valign(gtk::Align::Start)
                .build();

            if column.has_heading {
                let heading = gtk::Label::builder()
                    .label(&column.title)
                    .xalign(0.0)
                    .single_line_mode(true)
                    .ellipsize(gtk::pango::EllipsizeMode::End)
                    .css_classes(["minga-wk-group-name", "minga-text-caption"])
                    .build();
                col_box.append(&heading);
            }

            let list_box = gtk::ListBox::builder()
                .selection_mode(gtk::SelectionMode::None)
                .activate_on_single_click(true)
                .can_focus(false)
                .css_classes(["minga-wk-list"])
                .build();
            let list_name = if column.title.is_empty() {
                "Which-key"
            } else {
                column.title.as_str()
            };
            list_box.update_property(&[gtk::accessible::Property::Label(list_name)]);

            let key_group = gtk::SizeGroup::new(gtk::SizeGroupMode::Horizontal);
            let mut row_actions: Vec<(u32, u8)> = Vec::with_capacity(column.entries.len());

            for entry in &column.entries {
                let is_group = entry.kind == minga_wire::hand::gui_which_key::EntryKind::Group;
                let key_str = checked_text(&entry.key);
                let label_str = checked_text(&entry.label);
                let count_str = checked_text(&entry.count);
                let platform_str = checked_text(&entry.platform_key);

                let row_box = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .build();

                let key_label = gtk::Label::builder()
                    .label(key_str.as_ref())
                    .xalign(0.0)
                    .valign(gtk::Align::Baseline)
                    .margin_end(metrics::spacing::MD as i32)
                    .css_classes(["minga-wk-key", "monospace", "minga-text-small"])
                    .build();
                key_group.add_widget(&key_label);
                row_box.append(&key_label);

                let detail_box = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(metrics::spacing::MD as i32)
                    .valign(gtk::Align::Baseline)
                    .build();

                let label_widget = gtk::Label::builder()
                    .label(label_str.as_ref())
                    .xalign(0.0)
                    .valign(gtk::Align::Baseline)
                    .single_line_mode(true)
                    .ellipsize(if is_group {
                        gtk::pango::EllipsizeMode::Middle
                    } else {
                        gtk::pango::EllipsizeMode::End
                    })
                    .css_classes([
                        "minga-text-body",
                        if is_group {
                            "minga-wk-label-group"
                        } else {
                            "minga-wk-label"
                        },
                    ])
                    .build();
                detail_box.append(&label_widget);

                if !count_str.is_empty() {
                    let count_widget = gtk::Label::builder()
                        .label(count_str.as_ref())
                        .valign(gtk::Align::Baseline)
                        .single_line_mode(true)
                        .css_classes(["minga-text-caption", tone_class(entry.count_tone)])
                        .build();
                    detail_box.append(&count_widget);
                }

                if !platform_str.is_empty() {
                    let plat_widget = gtk::Label::builder()
                        .label(platform_str.as_ref())
                        .valign(gtk::Align::Baseline)
                        .single_line_mode(true)
                        .css_classes(["minga-wk-platform-key", "monospace", "minga-text-body"])
                        .build();
                    detail_box.append(&plat_widget);
                }

                row_box.append(&detail_box);

                let row = gtk::ListBoxRow::builder()
                    .child(&row_box)
                    .activatable(true)
                    .focus_on_click(false)
                    .can_focus(false)
                    .build();
                row.set_cursor_from_name(Some("pointer"));
                let accessible = if count_str.is_empty() {
                    format!("{key_str} {label_str}")
                } else {
                    format!("{key_str} {label_str} {count_str}")
                };
                row.set_tooltip_text(Some(&accessible));
                row.update_property(&[gtk::accessible::Property::Label(&accessible)]);
                list_box.append(&row);
                row_actions.push((entry.codepoint, entry.modifiers));
            }

            let active_path = Rc::clone(&self.active_path);
            let panel_path = offered_path.clone();
            let sink = self.sink.clone();
            list_box.connect_row_activated(move |_, row| {
                let idx = row.index();
                if idx < 0 {
                    return;
                }
                let Some(&(codepoint, modifiers)) = row_actions.get(idx as usize) else {
                    return;
                };
                if active_path.borrow().as_ref() != Some(&panel_path) {
                    return;
                }
                if let Some(ch) = char::from_u32(codepoint) {
                    sink.action(GuiAction::WhichKeyPress {
                        path: panel_path.clone(),
                        codepoint: ch,
                        modifiers,
                    });
                }
            });

            col_box.append(&list_box);
            self.flow.append(&col_box);
        }
    }
}

impl Surface for WhichKey {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::WhichKey
    }

    fn widget(&self) -> gtk::Widget {
        self.frame.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        self.set_panel(model.chrome.which_key());
    }
}

fn clear_box(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

/// Crisp vector backspace glyph (`WhichKeyOverlay.swift:124-128`), coloured from `.minga-wk-hint-key`.
fn build_backspace_icon() -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(14)
        .content_height(11)
        .valign(gtk::Align::Center)
        .css_classes(["minga-wk-hint-key"])
        .accessible_role(gtk::AccessibleRole::Img)
        .build();
    area.update_property(&[gtk::accessible::Property::Label("Backspace")]);
    area.set_draw_func(|widget, cr, width, height| {
        let rgba = widget.color();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let _ = cr.save();
        cr.scale(f64::from(width) / 14.0, f64::from(height) / 11.0);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        cr.set_line_width(1.25);

        cr.move_to(1.2, 5.5);
        cr.line_to(4.8, 1.5);
        cr.line_to(12.6, 1.5);
        cr.line_to(12.6, 9.5);
        cr.line_to(4.8, 9.5);
        cr.close_path();
        let _ = cr.stroke();

        cr.move_to(6.8, 3.8);
        cr.line_to(10.2, 7.2);
        cr.move_to(10.2, 3.8);
        cr.line_to(6.8, 7.2);
        let _ = cr.stroke();

        let _ = cr.restore();
    });
    area
}

#[cfg(test)]
mod tests {
    use super::*;
    use minga_wire::hand::gui_which_key::EntryKind;

    fn entry(key: &str, label: &str, section: &str, kind: EntryKind) -> Entry {
        Entry {
            kind,
            key: key.as_bytes().to_vec(),
            codepoint: key.chars().next().unwrap_or(' ') as u32,
            modifiers: 0,
            label: label.as_bytes().to_vec(),
            section: section.as_bytes().to_vec(),
            count: Vec::new(),
            count_tone: 0,
            platform_key: Vec::new(),
        }
    }

    #[test]
    fn build_columns_groups_consecutive_sections_and_splits_at_max_rows() {
        let mut entries = Vec::new();
        for i in 0..14 {
            entries.push(entry("a", &format!("Cmd {i}"), "First", EntryKind::Command));
        }
        entries.push(entry("b", "Group ›", "Second", EntryKind::Group));

        let cols = build_columns(&entries, MAX_ROWS_PER_COLUMN);
        assert_eq!(cols.len(), 3);
        assert_eq!(cols[0].title, "First");
        assert!(cols[0].has_heading);
        assert_eq!(cols[0].entries.len(), 12);
        // Continuation column of the same section keeps the heading slot without repeating the title.
        assert_eq!(cols[1].title, "");
        assert!(cols[1].has_heading);
        assert_eq!(cols[1].entries.len(), 2);
        assert_eq!(cols[2].title, "Second");
        assert_eq!(cols[2].entries.len(), 1);
    }

    #[test]
    fn build_columns_omits_heading_slot_when_every_section_is_empty() {
        let entries = vec![
            entry("j", "Next", "", EntryKind::Command),
            entry("k", "Previous", "", EntryKind::Command),
        ];
        let cols = build_columns(&entries, MAX_ROWS_PER_COLUMN);
        assert_eq!(cols.len(), 1);
        assert!(!cols[0].has_heading);
        assert_eq!(cols[0].title, "");
    }

    #[test]
    fn arrange_columns_wraps_bands_when_width_is_exceeded() {
        let sizes = [(200, 100), (200, 120), (200, 80)];
        let ((total_w, total_h), rects) = arrange_columns(&sizes, 450, 24, 8);
        assert_eq!(total_w, 424);
        assert_eq!(total_h, 120 + 8 + 80);
        assert_eq!(
            rects,
            vec![
                FlowRect {
                    x: 0,
                    y: 0,
                    width: 200,
                    height: 100
                },
                FlowRect {
                    x: 224,
                    y: 0,
                    width: 200,
                    height: 120
                },
                FlowRect {
                    x: 0,
                    y: 128,
                    width: 200,
                    height: 80
                },
            ]
        );
    }

    #[test]
    fn fade_duration_is_120ms_and_zero_under_reduce_motion() {
        assert_eq!(fade_duration_ms(false), 120);
        assert_eq!(fade_duration_ms(true), 0);
    }
}
