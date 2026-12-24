//! Which-key (`gui_which_key_panel`, 0xB8, with `gui_which_key`, 0x72 fallback; `V41WhichKey` board; `docs/design/surfaces.md`, "Which-key"; `docs/design/anatomy.md`, "Which-key panel").
//!
//! Full-width edge-to-edge docked tray anchored flush above the modeline: 40 px tinted header band with 24 px capsule breadcrumb chips, live counts, and clickable hint pills (`⌫ back`, `esc close`), over a balanced multi-column grid of 26 px full-row interactive pills with leading BEAM-authored semantic icons and trailing monospaced keys. Fades in and out in 120 ms (`WhichKeyOverlay.fadeDuration`, `macos/Sources/Views/Overlays/WhichKeyOverlay.swift`), or 0 ms under Reduce Motion (`style::reduce_motion()`).

use std::cell::{Cell, RefCell};
use std::f64::consts::{FRAC_PI_2, FRAC_PI_4, PI, TAU};
use std::rc::{Rc, Weak};

use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk::{cairo, glib, graphene, pango};
use gtk4 as gtk;
use minga_model::design_tokens::ColorRole;
use minga_wire::generated::messages::{GuiWhichKeyPanel, WhichKeyPanelEntry};
use minga_wire::hand::gui_which_key::WhichKeyPanel as LegacyWhichKeyPanel;
use minga_wire::outbound::GuiAction;

use super::{IntentSink, Presented, Surface, SurfaceKind};
use crate::editor::columns::checked_text;
use crate::style::{self, metrics};

/// `WhichKeyOverlay.fadeDuration` (`macos/Sources/Views/Overlays/WhichKeyOverlay.swift`): 120 ms.
pub const FADE_DURATION_MS: u32 = 120;

/// `WhichKeyMetrics.maxRowsPerColumn` (`macos/Sources/Views/Overlays/WhichKeyOverlay.swift`).
pub const MAX_ROWS_PER_COLUMN: usize = 12;

/// `WhichKeyMetrics.minColumnWidth` (`macos/Sources/Views/Overlays/WhichKeyOverlay.swift`).
pub const MIN_COLUMN_WIDTH: i32 = 185;

/// `WhichKeyMetrics.iconWidth` (`macos/Sources/Views/Overlays/WhichKeyOverlay.swift`).
const ICON_SLOT_WIDTH: i32 = 18;
const ICON_SLOT_HEIGHT: i32 = 14;
const CHEVRON_SIZE: i32 = 9;
const STATUS_HALO_SIZE: i32 = 10;

const ENTRY_KIND_GROUP: u8 = 1;
const COUNT_TONE_NEEDS_YOU: u8 = 1;
const COUNT_TONE_FAILURE: u8 = 2;

/// BEAM-authored semantic icon names (`WhichKeyIcon` in `WhichKeyOverlay.swift`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WhichKeyIcon {
    Agent,
    Search,
    Code,
    Git,
    File,
    Buffers,
    Windows,
    Open,
    Help,
    Toggles,
    Quit,
    Terminal,
    List,
    Check,
    Stop,
    Edit,
    Queue,
    Pin,
    Save,
    Trash,
    Copy,
    Spark,
    Next,
    Prev,
}

impl WhichKeyIcon {
    /// Resolves a BEAM-authored icon name (`WhichKeyPanelEntry.icon`).
    pub fn from_bytes(bytes: &[u8]) -> Option<WhichKeyIcon> {
        match bytes {
            b"agent" => Some(WhichKeyIcon::Agent),
            b"search" => Some(WhichKeyIcon::Search),
            b"code" => Some(WhichKeyIcon::Code),
            b"git" => Some(WhichKeyIcon::Git),
            b"file" => Some(WhichKeyIcon::File),
            b"buffers" => Some(WhichKeyIcon::Buffers),
            b"windows" => Some(WhichKeyIcon::Windows),
            b"open" => Some(WhichKeyIcon::Open),
            b"help" => Some(WhichKeyIcon::Help),
            b"toggles" => Some(WhichKeyIcon::Toggles),
            b"quit" => Some(WhichKeyIcon::Quit),
            b"terminal" => Some(WhichKeyIcon::Terminal),
            b"list" => Some(WhichKeyIcon::List),
            b"check" => Some(WhichKeyIcon::Check),
            b"stop" => Some(WhichKeyIcon::Stop),
            b"edit" => Some(WhichKeyIcon::Edit),
            b"queue" => Some(WhichKeyIcon::Queue),
            b"pin" => Some(WhichKeyIcon::Pin),
            b"save" => Some(WhichKeyIcon::Save),
            b"trash" => Some(WhichKeyIcon::Trash),
            b"copy" => Some(WhichKeyIcon::Copy),
            b"spark" => Some(WhichKeyIcon::Spark),
            b"next" => Some(WhichKeyIcon::Next),
            b"prev" => Some(WhichKeyIcon::Prev),
            _ => None,
        }
    }
}

/// One section of consecutive entries sharing a `section` title.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Section<'a> {
    pub title: String,
    pub entries: Vec<&'a WhichKeyPanelEntry>,
}

/// One laid-out column in the which-key tray.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Column<'a> {
    pub title: String,
    pub has_heading: bool,
    pub has_icons: bool,
    pub entries: Vec<&'a WhichKeyPanelEntry>,
}

/// Groups consecutive entries by `section`.
pub fn group_sections<'a>(entries: &'a [WhichKeyPanelEntry]) -> Vec<Section<'a>> {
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
    sections
}

/// How many grid columns fit side by side in `available_width` (`WhichKeyLayout.columnsPerBand`).
pub fn columns_per_band(
    section_count: usize,
    first_entry_count: usize,
    available_width: i32,
) -> usize {
    if available_width <= 0 {
        return 1;
    }
    let gap = metrics::spacing::PANEL as i32;
    let slot = MIN_COLUMN_WIDTH + gap;
    let by_width = ((available_width + gap) / slot).max(1) as usize;
    if section_count > 1 {
        by_width.min(section_count)
    } else {
        by_width.min(4).min(first_entry_count.max(1))
    }
}

/// Builds balanced columns for single unnamed sections or splits named sections by `max_rows` (`WhichKeyLayout.columns`).
pub fn build_columns<'a>(
    entries: &'a [WhichKeyPanelEntry],
    max_rows: usize,
    column_count: usize,
) -> Vec<Column<'a>> {
    let sections = group_sections(entries);
    let titled = sections.iter().any(|s| !s.title.is_empty());
    let has_icons = entries
        .iter()
        .any(|e| WhichKeyIcon::from_bytes(&e.icon).is_some());
    let rows = max_rows.max(1);

    if sections.len() == 1
        && let Some(only) = sections.first()
        && only.title.is_empty()
        && column_count > 1
        && only.entries.len() > 1
    {
        let cols = column_count.min(only.entries.len());
        let needed_rows = only.entries.len().div_ceil(cols);
        if needed_rows <= rows {
            return balanced_columns(&only.entries, cols, titled, has_icons);
        }
    }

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
                has_icons,
                entries: chunk.to_vec(),
            });
        }
    }
    columns
}

fn balanced_columns<'a>(
    entries: &[&'a WhichKeyPanelEntry],
    column_count: usize,
    has_heading: bool,
    has_icons: bool,
) -> Vec<Column<'a>> {
    let base = entries.len() / column_count;
    let remainder = entries.len() % column_count;
    let mut columns = Vec::with_capacity(column_count);
    let mut offset = 0;
    for index in 0..column_count {
        let size = base + usize::from(index < remainder);
        let chunk = entries[offset..offset + size].to_vec();
        offset += size;
        columns.push(Column {
            title: String::new(),
            has_heading,
            has_icons,
            entries: chunk,
        });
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

/// Arranges columns into equal-width bands of `cols_per_band` columns and computes vertical divider rectangles (`WhichKeyColumnGrid`).
pub fn arrange_columns(
    col_heights_for_width: impl Fn(i32) -> Vec<i32>,
    cols_per_band: usize,
    max_width: i32,
    column_gap: i32,
    band_gap: i32,
) -> ((i32, i32), Vec<FlowRect>, Vec<FlowRect>) {
    let per_band = cols_per_band.max(1);
    let effective_width = if max_width < 0 {
        (per_band as i32) * MIN_COLUMN_WIDTH + ((per_band as i32) - 1) * column_gap
    } else {
        max_width.max(1)
    };
    let total_gap = ((per_band as i32) - 1).saturating_mul(column_gap);
    let col_w = (effective_width - total_gap).max(0) / (per_band as i32);
    let heights = col_heights_for_width(col_w);
    if heights.is_empty() {
        return ((0, 0), Vec::new(), Vec::new());
    }

    let mut rects = Vec::with_capacity(heights.len());
    let mut dividers = Vec::new();
    let mut y = 0i32;
    let mut start = 0;
    while start < heights.len() {
        let end = (start + per_band).min(heights.len());
        let band = &heights[start..end];
        let band_height = band.iter().copied().fold(0, i32::max).max(0);
        for index in 0..band.len() {
            let x = (index as i32) * (col_w + column_gap);
            rects.push(FlowRect {
                x,
                y,
                width: col_w,
                height: band_height,
            });
        }
        if band.len() > 1 {
            for index in 0..(band.len() - 1) {
                let div_x =
                    (index as i32 + 1) * col_w + (index as i32) * column_gap + (column_gap - 1) / 2;
                dividers.push(FlowRect {
                    x: div_x,
                    y,
                    width: 1,
                    height: band_height,
                });
            }
        }
        y = y.saturating_add(band_height);
        if end < heights.len() {
            y = y.saturating_add(band_gap);
        }
        start = end;
    }
    ((effective_width, y), rects, dividers)
}

/// Transition duration for the which-key fade: 120 ms, or 0 ms under Reduce Motion (`WhichKeyOverlay.fadeDuration`).
pub fn fade_duration_ms(reduce_motion: bool) -> u32 {
    if reduce_motion { 0 } else { FADE_DURATION_MS }
}

/// Whether `rgb` (`0xRRGGBB`) is a light surface (`WhichKeyOverlay.isLightTheme`).
pub fn is_light_rgb(rgb: u32) -> bool {
    let r = (rgb >> 16) & 0xFF;
    let g = (rgb >> 8) & 0xFF;
    let b = rgb & 0xFF;
    (r * 299 + g * 587 + b * 114) > 128_000
}

/// Converts a legacy `gui_which_key` (`0x72`) payload into a `GuiWhichKeyPanel`.
pub fn from_legacy_panel(legacy: &LegacyWhichKeyPanel) -> GuiWhichKeyPanel {
    GuiWhichKeyPanel {
        visible: 1,
        path: legacy.path.clone(),
        crumbs: legacy
            .crumbs
            .iter()
            .map(|c| minga_wire::generated::messages::WhichKeyCrumb {
                key: c.key.clone(),
                label: c.label.clone(),
                path: c.path.clone(),
            })
            .collect(),
        count: legacy.count.clone(),
        count_tone: legacy.count_tone,
        hints: legacy
            .hints
            .iter()
            .map(|h| minga_wire::generated::messages::WhichKeyHint {
                key: h.key.clone(),
                label: h.label.clone(),
            })
            .collect(),
        entries: legacy
            .entries
            .iter()
            .map(|e| WhichKeyPanelEntry {
                kind: e.kind.to_wire(),
                key: e.key.clone(),
                codepoint: e.codepoint,
                modifiers: e.modifiers,
                label: e.label.clone(),
                section: e.section.clone(),
                count: e.count.clone(),
                count_tone: e.count_tone,
                platform_key: e.platform_key.clone(),
                icon: Vec::new(),
            })
            .collect(),
    }
}

fn display_label(label: &str, is_group: bool) -> &str {
    if !is_group {
        return label;
    }
    label
        .strip_suffix(" ›")
        .or_else(|| label.strip_suffix('›'))
        .unwrap_or(label)
}

fn display_count(count: &str, tone: u8) -> &str {
    if tone != COUNT_TONE_NEEDS_YOU {
        return count;
    }
    count
        .trim_start_matches(|c: char| c == '·' || c.is_whitespace())
        .trim()
}

fn tone_class(tone: u8) -> &'static str {
    match tone {
        COUNT_TONE_NEEDS_YOU => "minga-tone-needs-you",
        COUNT_TONE_FAILURE => "minga-tone-failure",
        _ => "minga-muted",
    }
}

mod header_imp {
    use super::*;

    #[derive(Default)]
    pub struct WhichKeyHeader {
        pub(super) crumbs: RefCell<Option<gtk::Widget>>,
        pub(super) hints: RefCell<Option<gtk::Widget>>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for WhichKeyHeader {
        const NAME: &'static str = "MingaWhichKeyHeader";
        type Type = super::WhichKeyHeader;
        type ParentType = gtk::Widget;

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-which-key-header");
        }
    }

    impl ObjectImpl for WhichKeyHeader {
        fn dispose(&self) {
            self.crumbs.borrow_mut().take();
            self.hints.borrow_mut().take();
            while let Some(child) = self.obj().first_child() {
                child.unparent();
            }
        }
    }

    impl WidgetImpl for WhichKeyHeader {
        fn request_mode(&self) -> gtk::SizeRequestMode {
            gtk::SizeRequestMode::HeightForWidth
        }

        fn measure(&self, orientation: gtk::Orientation, for_size: i32) -> (i32, i32, i32, i32) {
            let crumbs = self.crumbs.borrow();
            let hints = self.hints.borrow();
            let (Some(crumbs), Some(hints)) = (crumbs.as_ref(), hints.as_ref()) else {
                return (0, 0, -1, -1);
            };
            let gap = metrics::spacing::XL as i32;
            let v_gap = metrics::spacing::XS as i32;
            let v_pad = metrics::spacing::SM as i32;
            let (c_min_w, c_nat_w, _, _) = crumbs.measure(gtk::Orientation::Horizontal, -1);
            let (h_min_w, h_nat_w, _, _) = hints.measure(gtk::Orientation::Horizontal, -1);
            match orientation {
                gtk::Orientation::Horizontal => {
                    let min_w = c_min_w.max(h_min_w);
                    let nat_w = c_nat_w.saturating_add(gap).saturating_add(h_nat_w);
                    (min_w, nat_w.max(min_w), -1, -1)
                }
                gtk::Orientation::Vertical => {
                    let fits_single = for_size < 0
                        || c_nat_w.saturating_add(gap).saturating_add(h_nat_w) <= for_size;
                    if fits_single {
                        let c_w = if for_size < 0 {
                            c_nat_w.max(c_min_w)
                        } else {
                            for_size.saturating_sub(h_nat_w + gap).max(c_min_w)
                        };
                        let (c_min_h, c_nat_h, _, _) =
                            crumbs.measure(gtk::Orientation::Vertical, c_w);
                        let (h_min_h, h_nat_h, _, _) =
                            hints.measure(gtk::Orientation::Vertical, h_nat_w.max(h_min_w));
                        (c_min_h.max(h_min_h), c_nat_h.max(h_nat_h), -1, -1)
                    } else {
                        let w = for_size.max(1);
                        let (c_min_h, c_nat_h, _, _) =
                            crumbs.measure(gtk::Orientation::Vertical, w.max(c_min_w));
                        let (h_min_h, h_nat_h, _, _) =
                            hints.measure(gtk::Orientation::Vertical, w.max(h_min_w));
                        let min_h = c_min_h + h_min_h + v_gap + 2 * v_pad;
                        let nat_h = c_nat_h + h_nat_h + v_gap + 2 * v_pad;
                        (min_h, nat_h, -1, -1)
                    }
                }
                _ => (0, 0, -1, -1),
            }
        }

        fn size_allocate(&self, width: i32, height: i32, _baseline: i32) {
            let crumbs = self.crumbs.borrow();
            let hints = self.hints.borrow();
            let (Some(crumbs), Some(hints)) = (crumbs.as_ref(), hints.as_ref()) else {
                return;
            };
            let gap = metrics::spacing::XL as i32;
            let v_gap = metrics::spacing::XS as i32;
            let v_pad = metrics::spacing::SM as i32;
            let (_, c_nat_w, _, _) = crumbs.measure(gtk::Orientation::Horizontal, -1);
            let (_, h_nat_w, _, _) = hints.measure(gtk::Orientation::Horizontal, -1);

            if c_nat_w.saturating_add(gap).saturating_add(h_nat_w) <= width {
                let h_w = h_nat_w.min(width);
                let c_w = c_nat_w.min((width - h_w - gap).max(0));
                let (_, c_h, _, _) = crumbs.measure(gtk::Orientation::Vertical, c_w);
                let (_, h_h, _, _) = hints.measure(gtk::Orientation::Vertical, h_w);
                let c_y = ((height - c_h) / 2).max(0);
                let h_y = ((height - h_h) / 2).max(0);
                crumbs.size_allocate(&gtk::Allocation::new(0, c_y, c_w, c_h), -1);
                hints.size_allocate(
                    &gtk::Allocation::new((width - h_w).max(0), h_y, h_w, h_h),
                    -1,
                );
            } else {
                let c_w = c_nat_w.min(width);
                let h_w = h_nat_w.min(width);
                let (_, c_h, _, _) = crumbs.measure(gtk::Orientation::Vertical, c_w);
                let (_, h_h, _, _) = hints.measure(gtk::Orientation::Vertical, h_w);
                crumbs.size_allocate(&gtk::Allocation::new(0, v_pad, c_w, c_h), -1);
                hints.size_allocate(
                    &gtk::Allocation::new((width - h_w).max(0), v_pad + c_h + v_gap, h_w, h_h),
                    -1,
                );
            }
        }
    }
}

glib::wrapper! {
    pub struct WhichKeyHeader(ObjectSubclass<header_imp::WhichKeyHeader>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl WhichKeyHeader {
    pub fn new(crumbs: &impl IsA<gtk::Widget>, hints: &impl IsA<gtk::Widget>) -> WhichKeyHeader {
        let obj: WhichKeyHeader = glib::Object::new();
        obj.add_css_class("minga-wk-header");
        crumbs.set_parent(&obj);
        hints.set_parent(&obj);
        *obj.imp().crumbs.borrow_mut() = Some(crumbs.clone().upcast());
        *obj.imp().hints.borrow_mut() = Some(hints.clone().upcast());
        obj
    }
}

mod flow_imp {
    use super::*;

    type RebalanceCallback = Rc<RefCell<Option<Rc<dyn Fn(usize)>>>>;

    #[derive(Default)]
    pub struct ColumnFlow {
        pub(super) column_gap: Cell<i32>,
        pub(super) band_gap: Cell<i32>,
        pub(super) section_count: Cell<usize>,
        pub(super) entry_count: Cell<usize>,
        pub(super) single_unnamed: Cell<bool>,
        pub(super) built_cols: Cell<usize>,
        pub(super) rebalance_scheduled: Rc<Cell<bool>>,
        pub(super) on_rebalance: RebalanceCallback,
        pub(super) dividers: RefCell<Vec<FlowRect>>,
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
            self.on_rebalance.borrow_mut().take();
            self.dividers.borrow_mut().clear();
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
                    let cols_per_band = if for_size < 0 {
                        columns_per_band(
                            self.section_count.get(),
                            self.entry_count.get(),
                            i32::MAX / 2,
                        )
                    } else {
                        columns_per_band(self.section_count.get(), self.entry_count.get(), for_size)
                    };
                    let ((_, total_h), _, _) = arrange_columns(
                        |col_w| {
                            children
                                .iter()
                                .map(|child| {
                                    let (_, col_h, _, _) =
                                        child.measure(gtk::Orientation::Vertical, col_w);
                                    col_h
                                })
                                .collect()
                        },
                        cols_per_band,
                        for_size,
                        column_gap,
                        band_gap,
                    );
                    (total_h, total_h, -1, -1)
                }
                _ => (0, 0, -1, -1),
            }
        }

        fn size_allocate(&self, width: i32, _height: i32, _baseline: i32) {
            let children = self.obj().children();
            if children.is_empty() {
                self.dividers.borrow_mut().clear();
                return;
            }
            let column_gap = self.column_gap.get();
            let band_gap = self.band_gap.get();
            let cols_per_band =
                columns_per_band(self.section_count.get(), self.entry_count.get(), width);

            if self.single_unnamed.get()
                && cols_per_band != self.built_cols.get()
                && !self.rebalance_scheduled.get()
                && let Some(cb) = self.on_rebalance.borrow().as_ref().map(Rc::downgrade)
            {
                self.rebalance_scheduled.set(true);
                let flag = Rc::clone(&self.rebalance_scheduled);
                glib::idle_add_local_once(move || {
                    flag.set(false);
                    if let Some(cb) = cb.upgrade() {
                        cb(cols_per_band);
                    }
                });
            }

            let (_, rects, dividers) = arrange_columns(
                |col_w| {
                    children
                        .iter()
                        .map(|child| {
                            let (_, col_h, _, _) = child.measure(gtk::Orientation::Vertical, col_w);
                            col_h
                        })
                        .collect()
                },
                cols_per_band,
                width,
                column_gap,
                band_gap,
            );
            *self.dividers.borrow_mut() = dividers;
            for (child, rect) in children.iter().zip(rects) {
                child.size_allocate(
                    &gtk::Allocation::new(rect.x, rect.y, rect.width, rect.height),
                    -1,
                );
            }
        }

        fn snapshot(&self, snapshot: &gtk::Snapshot) {
            self.parent_snapshot(snapshot);
            let color = self.obj().color();
            for div in self.dividers.borrow().iter() {
                if div.width > 0 && div.height > 0 {
                    snapshot.append_color(
                        &color,
                        &graphene::Rect::new(
                            div.x as f32,
                            div.y as f32,
                            div.width as f32,
                            div.height as f32,
                        ),
                    );
                }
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

    pub fn set_grid_metadata(
        &self,
        section_count: usize,
        entry_count: usize,
        single_unnamed: bool,
        built_cols: usize,
    ) {
        let imp = self.imp();
        imp.section_count.set(section_count);
        imp.entry_count.set(entry_count);
        imp.single_unnamed.set(single_unnamed);
        imp.built_cols.set(built_cols);
    }

    pub fn set_rebalance_handler(&self, handler: impl Fn(usize) + 'static) {
        *self.imp().on_rebalance.borrow_mut() = Some(Rc::new(handler));
    }

    pub fn clear_rebalance_handler(&self) {
        self.imp().on_rebalance.borrow_mut().take();
    }

    pub fn clear(&self) {
        self.imp().dividers.borrow_mut().clear();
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
        pub(super) header: RefCell<Option<WhichKeyHeader>>,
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
            self.header.borrow_mut().take();
            self.flow.borrow_mut().take();
            while let Some(child) = self.obj().first_child() {
                child.unparent();
            }
        }
    }

    impl WhichKeyFrame {
        fn panel_horizontal(&self, child: &gtk::Widget) -> (i32, i32) {
            let side = (metrics::spacing::XL as i32) * 2;
            let (c_min, c_nat, _, _) = child.measure(gtk::Orientation::Horizontal, -1);
            let (h_min, h_nat) = self.header.borrow().as_ref().map_or((0, 0), |h| {
                let (a, b, _, _) = h.measure(gtk::Orientation::Horizontal, -1);
                (a, b)
            });
            let (f_min, f_nat) = self.flow.borrow().as_ref().map_or((0, 0), |f| {
                let (a, b, _, _) = f.measure(gtk::Orientation::Horizontal, -1);
                (a, b)
            });
            let min_w = c_min.min(h_min).min(f_min).max(1);
            let nat_w = c_nat.max(h_nat).max(f_nat.saturating_add(side));
            (min_w, nat_w.max(min_w))
        }

        fn panel_vertical(&self, child: &gtk::Widget, panel_w: i32) -> (i32, i32) {
            let side = (metrics::spacing::XL as i32) * 2;
            let body_pad_v = (metrics::spacing::LG as i32) + (metrics::spacing::XL as i32) + 1;
            let (c_min_w, _, _, _) = child.measure(gtk::Orientation::Horizontal, -1);
            let safe_panel_w = panel_w.max(c_min_w);
            let (c_min, _, _, _) = child.measure(gtk::Orientation::Vertical, safe_panel_w);
            let (h_min, h_nat) = self.header.borrow().as_ref().map_or((0, 0), |h| {
                let (h_min_w, _, _, _) = h.measure(gtk::Orientation::Horizontal, -1);
                let (a, b, _, _) = h.measure(gtk::Orientation::Vertical, panel_w.max(h_min_w));
                (a, b)
            });
            // `GtkScrolledWindow` with `propagate_natural_width(false)` queries its child with `for_size = -1`, so query `ColumnFlow` directly at `content_w` to preserve band-wrapped height.
            let content_w = panel_w.saturating_sub(side).max(1);
            let (_, f_nat) = self.flow.borrow().as_ref().map_or((0, 0), |f| {
                let (f_min_w, _, _, _) = f.measure(gtk::Orientation::Horizontal, -1);
                let (a, b, _, _) = f.measure(gtk::Orientation::Vertical, content_w.max(f_min_w));
                (a, b)
            });
            let wrapped_nat = h_nat.saturating_add(f_nat).saturating_add(body_pad_v);
            let wrapped_min = c_min.max(h_min.saturating_add(body_pad_v));
            (wrapped_min, wrapped_nat.max(wrapped_min))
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
            match orientation {
                gtk::Orientation::Horizontal => {
                    let (p_min, p_nat) = self.panel_horizontal(&child);
                    (p_min, p_nat, -1, -1)
                }
                gtk::Orientation::Vertical => {
                    let avail_w = if for_size < 0 {
                        let (_, nat_w) = self.panel_horizontal(&child);
                        nat_w.max(1)
                    } else {
                        for_size.max(1)
                    };
                    let (c_min_h, c_nat_h) = self.panel_vertical(&child, avail_w);
                    (c_min_h, c_nat_h, -1, -1)
                }
                _ => (0, 0, -1, -1),
            }
        }

        fn contains(&self, x: f64, y: f64) -> bool {
            let Some(child) = self.obj().first_child() else {
                return false;
            };
            child.compute_bounds(&*self.obj()).is_some_and(|bounds| {
                bounds.contains_point(&graphene::Point::new(x as f32, y as f32))
            })
        }

        fn size_allocate(&self, width: i32, height: i32, _baseline: i32) {
            let Some(child) = self.obj().first_child() else {
                return;
            };
            let panel_w = width.max(1);
            let (_, c_nat_h) = self.panel_vertical(&child, panel_w);
            let panel_h = c_nat_h.min(height.max(1));
            let y = (height - panel_h).max(0);
            child.size_allocate(&gtk::Allocation::new(0, y, panel_w, panel_h), -1);
        }
    }
}

glib::wrapper! {
    pub struct WhichKeyFrame(ObjectSubclass<frame_imp::WhichKeyFrame>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl WhichKeyFrame {
    pub fn new() -> WhichKeyFrame {
        glib::Object::new()
    }

    pub fn set_child(&self, child: &impl IsA<gtk::Widget>) {
        while let Some(existing) = self.first_child() {
            existing.unparent();
        }
        child.set_parent(self);
    }
}

impl Default for WhichKeyFrame {
    fn default() -> Self {
        Self::new()
    }
}

struct WhichKeyInner {
    frame: WhichKeyFrame,
    panel: gtk::Box,
    header_crumbs: gtk::Box,
    header_hints: gtk::Box,
    flow: ColumnFlow,
    sink: IntentSink,
    current_panel: RefCell<Option<GuiWhichKeyPanel>>,
    /// The `path` of the currently presented panel; stale click closures compare against this before sending actions.
    active_path: Rc<RefCell<Option<Vec<u8>>>>,
    open: Rc<Cell<bool>>,
    hide_timer: Rc<RefCell<Option<glib::SourceId>>>,
}

impl Drop for WhichKeyInner {
    fn drop(&mut self) {
        if let Some(timer) = self.hide_timer.borrow_mut().take() {
            timer.remove();
        }
        self.flow.clear_rebalance_handler();
    }
}

/// The GTK4 which-key surface (`SurfaceKind::WhichKey`).
pub struct WhichKey {
    inner: Rc<WhichKeyInner>,
}

impl WhichKey {
    pub fn new(sink: IntentSink) -> WhichKey {
        let frame = WhichKeyFrame::new();
        frame.set_visible(false);
        frame.set_can_target(false);

        let panel = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .overflow(gtk::Overflow::Hidden)
            .css_classes(["minga-which-key"])
            .build();
        panel.update_property(&[gtk::accessible::Property::Label("Which-key")]);

        let header_crumbs = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .valign(gtk::Align::Center)
            .build();

        let header_hints = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .valign(gtk::Align::Center)
            .build();

        let header = WhichKeyHeader::new(&header_crumbs, &header_hints);
        panel.append(&header);

        let flow = ColumnFlow::new(metrics::spacing::PANEL as i32, metrics::spacing::MD as i32);
        let body_wrap = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .css_classes(["minga-wk-body"])
            .build();
        body_wrap.append(&flow);

        let scroll = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .propagate_natural_height(true)
            .propagate_natural_width(false)
            .vexpand(true)
            .child(&body_wrap)
            .build();
        panel.append(&scroll);

        *frame.imp().header.borrow_mut() = Some(header);
        *frame.imp().flow.borrow_mut() = Some(flow.clone());
        frame.set_child(&panel);

        let inner = Rc::new(WhichKeyInner {
            frame,
            panel,
            header_crumbs,
            header_hints,
            flow,
            sink,
            current_panel: RefCell::new(None),
            active_path: Rc::new(RefCell::new(None)),
            open: Rc::new(Cell::new(false)),
            hide_timer: Rc::new(RefCell::new(None)),
        });

        let weak_inner: Weak<WhichKeyInner> = Rc::downgrade(&inner);
        inner.flow.set_rebalance_handler(move |cols| {
            let Some(inner) = weak_inner.upgrade() else {
                return;
            };
            let borrowed = inner.current_panel.borrow().clone();
            if let Some(panel) = borrowed.as_ref() {
                inner.rebuild_columns(panel, cols);
            }
        });

        WhichKey { inner }
    }

    pub fn is_open(&self) -> bool {
        self.inner.open.get()
    }

    /// Number of strong handles to the internal state (used by disposal tests to assert zero reference cycles).
    pub fn inner_strong_count(&self) -> usize {
        Rc::strong_count(&self.inner)
    }

    /// The fade duration in milliseconds for the current Reduce Motion setting (`WhichKeyOverlay.fadeDuration`).
    pub fn fade_duration_ms(&self) -> u32 {
        fade_duration_ms(style::reduce_motion())
    }

    /// Updates light-theme pill and header translucency (`WhichKeyOverlay.isLightTheme`).
    pub fn set_light_theme(&self, is_light: bool) {
        if is_light {
            self.inner.panel.add_css_class("minga-wk-light");
        } else {
            self.inner.panel.remove_css_class("minga-wk-light");
        }
    }

    /// Presents one `GuiWhichKeyPanel` directly (used by `Surface::present` and visual/unit tests).
    pub fn set_panel(&self, panel: Option<&GuiWhichKeyPanel>) {
        self.inner.set_panel(panel);
    }
}

impl WhichKeyInner {
    fn set_panel(&self, panel: Option<&GuiWhichKeyPanel>) {
        let visible_panel = panel.filter(|p| p.visible != 0 && !p.entries.is_empty());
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
                    let frame_weak = self.frame.downgrade();
                    let open_weak = Rc::downgrade(&self.open);
                    let timer_weak = Rc::downgrade(&self.hide_timer);
                    let id = glib::timeout_add_local_once(
                        std::time::Duration::from_millis(u64::from(FADE_DURATION_MS)),
                        move || {
                            if let Some(timer_slot) = timer_weak.upgrade() {
                                *timer_slot.borrow_mut() = None;
                            }
                            if let (Some(frame), Some(open)) =
                                (frame_weak.upgrade(), open_weak.upgrade())
                                && !open.get()
                            {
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
                let avail_w = self
                    .frame
                    .width()
                    .saturating_sub((metrics::spacing::XL as i32) * 2);
                let sections = group_sections(&panel.entries);
                let cols = if avail_w > 0 {
                    columns_per_band(
                        sections.len(),
                        sections.first().map_or(1, |s| s.entries.len()),
                        avail_w,
                    )
                } else {
                    columns_per_band(
                        sections.len(),
                        sections.first().map_or(1, |s| s.entries.len()),
                        1068,
                    )
                };
                self.rebuild_columns(panel, cols);
                self.frame.set_can_target(true);
                self.frame.set_visible(true);
                if reduce || was_open {
                    self.panel.add_css_class("minga-wk-open");
                } else {
                    let panel_weak = self.panel.downgrade();
                    let open_weak = Rc::downgrade(&self.open);
                    glib::idle_add_local_once(move || {
                        if let (Some(widget), Some(open)) =
                            (panel_weak.upgrade(), open_weak.upgrade())
                            && open.get()
                        {
                            widget.add_css_class("minga-wk-open");
                        }
                    });
                }
            }
        }
    }

    fn rebuild_header(&self, panel: &GuiWhichKeyPanel) {
        clear_box(&self.header_crumbs);
        clear_box(&self.header_hints);

        for (index, crumb) in panel.crumbs.iter().enumerate() {
            if index > 0 {
                let sep = gtk::Label::builder()
                    .label("›")
                    .valign(gtk::Align::Center)
                    .css_classes(["minga-text-body", "minga-muted"])
                    .build();
                self.header_crumbs.append(&sep);
            }
            let key_text = checked_text(&crumb.key);
            let label_text = checked_text(&crumb.label);

            let content = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::XS as i32)
                .valign(gtk::Align::Center)
                .build();
            let key_label = gtk::Label::builder()
                .label(key_text.as_ref())
                .valign(gtk::Align::Baseline)
                .css_classes(["minga-wk-crumb-key", "monospace", "minga-text-body"])
                .build();
            content.append(&key_label);
            if !label_text.is_empty() {
                let name_label = gtk::Label::builder()
                    .label(label_text.as_ref())
                    .valign(gtk::Align::Baseline)
                    .single_line_mode(true)
                    .ellipsize(pango::EllipsizeMode::End)
                    .css_classes(["minga-wk-crumb-label", "minga-text-emphasis"])
                    .build();
                content.append(&name_label);
            }

            let accessible_name = if label_text.is_empty() {
                key_text.to_string()
            } else {
                format!("{key_text} {label_text}")
            };

            if crumb.path == panel.path {
                content.add_css_class("minga-wk-crumb");
                content.add_css_class("minga-wk-crumb-active");
                content.set_tooltip_text(Some(&accessible_name));
                content.update_property(&[gtk::accessible::Property::Label(&accessible_name)]);
                self.header_crumbs.append(&content);
            } else {
                let button = gtk::Button::builder()
                    .child(&content)
                    .valign(gtk::Align::Center)
                    .css_classes(["minga-wk-crumb"])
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
            let widget = build_count_widget(count_text.as_ref(), panel.count_tone);
            widget.set_margin_start(metrics::spacing::XS as i32);
            self.header_crumbs.append(&widget);
        }

        let parent_path = if panel.crumbs.len() >= 2 {
            Some(panel.crumbs[panel.crumbs.len() - 2].path.clone())
        } else {
            None
        };

        for hint in &panel.hints {
            let hint_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(metrics::spacing::MD as i32)
                .valign(gtk::Align::Center)
                .build();
            let key = checked_text(&hint.key);
            let label = checked_text(&hint.label);
            let label_widget = gtk::Label::builder()
                .label(label.as_ref())
                .valign(gtk::Align::Baseline)
                .css_classes(["minga-text-body", "minga-muted"])
                .build();
            hint_box.append(&label_widget);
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

            let action = match key.as_ref() {
                "⌫" => Some(match &parent_path {
                    Some(path) => GuiAction::WhichKeyBack { path: path.clone() },
                    None => GuiAction::WhichKeyPress {
                        path: panel.path.clone(),
                        codepoint: '\x7f',
                        modifiers: 0,
                    },
                }),
                "esc" => Some(GuiAction::WhichKeyPress {
                    path: panel.path.clone(),
                    codepoint: '\x1b',
                    modifiers: 0,
                }),
                _ => None,
            };

            if let Some(action) = action {
                let button = gtk::Button::builder()
                    .child(&hint_box)
                    .valign(gtk::Align::Center)
                    .css_classes(["minga-wk-hint"])
                    .focus_on_click(false)
                    .can_focus(false)
                    .build();
                button.set_cursor_from_name(Some("pointer"));
                button.update_property(&[gtk::accessible::Property::Label(&format!(
                    "{label} {key}"
                ))]);

                let offered_path = panel.path.clone();
                let active_path = Rc::clone(&self.active_path);
                let sink = self.sink.clone();
                button.connect_clicked(move |_| {
                    if active_path.borrow().as_ref() == Some(&offered_path) {
                        sink.action(action.clone());
                    }
                });
                self.header_hints.append(&button);
            } else {
                hint_box.add_css_class("minga-wk-hint");
                self.header_hints.append(&hint_box);
            }
        }
    }

    fn rebuild_columns(&self, panel: &GuiWhichKeyPanel, cols_per_band: usize) {
        self.flow.clear();
        let sections = group_sections(&panel.entries);
        let single_unnamed =
            sections.len() == 1 && sections.first().is_some_and(|s| s.title.is_empty());
        let first_count = sections.first().map_or(1, |s| s.entries.len());
        self.flow
            .set_grid_metadata(sections.len(), first_count, single_unnamed, cols_per_band);

        let columns = build_columns(&panel.entries, MAX_ROWS_PER_COLUMN, cols_per_band);
        let offered_path = panel.path.clone();

        for column in columns {
            let col_box = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .valign(gtk::Align::Start)
                .hexpand(true)
                .build();

            if column.has_heading {
                let heading_text = if column.title.is_empty() {
                    " ".to_string()
                } else {
                    column.title.to_uppercase()
                };
                let heading = gtk::Label::builder()
                    .label(&heading_text)
                    .xalign(0.0)
                    .single_line_mode(true)
                    .ellipsize(pango::EllipsizeMode::End)
                    .css_classes(["minga-wk-group-name", "minga-text-small"])
                    .build();
                let attrs = pango::AttrList::new();
                attrs.insert(pango::AttrInt::new_letter_spacing(
                    (0.6 * f64::from(pango::SCALE)) as i32,
                ));
                heading.set_attributes(Some(&attrs));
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

            let mut row_actions: Vec<(u32, u8)> = Vec::with_capacity(column.entries.len());

            for entry in &column.entries {
                let is_group = entry.kind == ENTRY_KIND_GROUP;
                let key_str = checked_text(&entry.key);
                let label_raw = checked_text(&entry.label);
                let label_str = display_label(label_raw.as_ref(), is_group);
                let count_str = checked_text(&entry.count);
                let platform_str = checked_text(&entry.platform_key);

                let row_box = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(metrics::spacing::MD as i32)
                    .valign(gtk::Align::Center)
                    .build();

                if column.has_icons {
                    if let Some(icon) = WhichKeyIcon::from_bytes(&entry.icon) {
                        let icon_area = build_entry_icon(icon, is_group, entry.count_tone);
                        row_box.append(&icon_area);
                    } else {
                        let spacer = gtk::Box::builder()
                            .width_request(ICON_SLOT_WIDTH)
                            .height_request(ICON_SLOT_HEIGHT)
                            .valign(gtk::Align::Center)
                            .build();
                        row_box.append(&spacer);
                    }
                }

                let label_box = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(metrics::spacing::XS as i32)
                    .hexpand(true)
                    .halign(gtk::Align::Start)
                    .valign(gtk::Align::Center)
                    .build();

                let label_widget = gtk::Label::builder()
                    .label(label_str)
                    .xalign(0.0)
                    .valign(gtk::Align::Baseline)
                    .single_line_mode(true)
                    .ellipsize(if is_group {
                        pango::EllipsizeMode::Middle
                    } else {
                        pango::EllipsizeMode::End
                    })
                    .css_classes(["minga-text-emphasis", "minga-wk-label"])
                    .build();
                label_box.append(&label_widget);

                if is_group {
                    label_box.append(&build_group_chevron());
                }

                row_box.append(&label_box);

                if !count_str.is_empty() {
                    row_box.append(&build_count_widget(count_str.as_ref(), entry.count_tone));
                }

                if !platform_str.is_empty() && !platform_str.contains('\u{2318}') {
                    let plat_widget = gtk::Label::builder()
                        .label(platform_str.as_ref())
                        .valign(gtk::Align::Baseline)
                        .single_line_mode(true)
                        .css_classes(["minga-wk-platform-key", "monospace", "minga-text-small"])
                        .build();
                    row_box.append(&plat_widget);
                }

                let key_label = gtk::Label::builder()
                    .label(key_str.as_ref())
                    .xalign(1.0)
                    .valign(gtk::Align::Baseline)
                    .single_line_mode(true)
                    .css_classes(["minga-wk-key", "monospace", "minga-text-small"])
                    .build();
                row_box.append(&key_label);

                let row = gtk::ListBoxRow::builder()
                    .child(&row_box)
                    .activatable(true)
                    .focus_on_click(false)
                    .can_focus(false)
                    .css_classes(["minga-wk-row"])
                    .build();
                row.set_cursor_from_name(Some("pointer"));
                let accessible = if count_str.is_empty() {
                    format!("{key_str} {label_raw}")
                } else {
                    format!("{key_str} {label_raw} {count_str}")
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
        self.inner.frame.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        let is_light = model
            .committed
            .theme()
            .color(ColorRole::Surface.slot())
            .is_some_and(is_light_rgb);
        self.set_light_theme(is_light);

        if let Some(panel) = model.chrome.which_key_panel() {
            self.set_panel(Some(panel));
        } else if let Some(legacy) = model.chrome.which_key() {
            self.set_panel(Some(&from_legacy_panel(legacy)));
        } else {
            self.set_panel(None);
        }
    }
}

fn clear_box(container: &gtk::Box) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
}

fn build_count_widget(raw: &str, tone: u8) -> gtk::Widget {
    let text = display_count(raw, tone);
    let label = gtk::Label::builder()
        .label(text)
        .valign(gtk::Align::Baseline)
        .single_line_mode(true)
        .css_classes([
            "minga-text-body",
            tone_class(tone),
            if tone == COUNT_TONE_NEEDS_YOU {
                "minga-medium"
            } else {
                "minga-wk-count"
            },
        ])
        .build();

    if tone == COUNT_TONE_NEEDS_YOU {
        let box_row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .valign(gtk::Align::Center)
            .build();
        box_row.append(&build_status_halo_dot());
        box_row.append(&label);
        box_row.upcast()
    } else {
        label.upcast()
    }
}

/// 10 px haloed dot (`WhichKeyMetrics.statusHaloSize = 10`, `statusDotSize = 6`).
fn build_status_halo_dot() -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(STATUS_HALO_SIZE)
        .content_height(STATUS_HALO_SIZE)
        .valign(gtk::Align::Center)
        .css_classes(["minga-tone-needs-you"])
        .accessible_role(gtk::AccessibleRole::Presentation)
        .build();
    area.set_draw_func(|widget, cr, w, h| {
        let rgba = widget.color();
        let cx = f64::from(w) / 2.0;
        let cy = f64::from(h) / 2.0;
        let _ = cr.save();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()) * 0.25,
        );
        cr.arc(cx, cy, 5.0, 0.0, TAU);
        let _ = cr.fill();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        cr.arc(cx, cy, 3.0, 0.0, TAU);
        let _ = cr.fill();
        let _ = cr.restore();
    });
    area
}

/// 9 px semibold right chevron for group entries (`WhichKeyOverlay.swift:463-466`).
fn build_group_chevron() -> gtk::DrawingArea {
    let area = gtk::DrawingArea::builder()
        .content_width(CHEVRON_SIZE)
        .content_height(CHEVRON_SIZE)
        .valign(gtk::Align::Center)
        .css_classes(["minga-wk-chevron"])
        .accessible_role(gtk::AccessibleRole::Presentation)
        .build();
    area.set_draw_func(|widget, cr, w, h| {
        let rgba = widget.color();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let _ = cr.save();
        cr.scale(f64::from(w) / 9.0, f64::from(h) / 9.0);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        cr.set_line_width(1.5);
        cr.move_to(3.0, 1.8);
        cr.line_to(6.2, 4.5);
        cr.line_to(3.0, 7.2);
        let _ = cr.stroke();
        let _ = cr.restore();
    });
    area
}

/// Crisp vector backspace glyph (`WhichKeyOverlay.swift:272-276`), coloured from `.minga-wk-hint-key`.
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

/// 18x14 slot drawing a centered 12-13 px BEAM-authored semantic icon (`WhichKeyOverlay.swift:538-558`).
fn build_entry_icon(icon: WhichKeyIcon, is_group: bool, count_tone: u8) -> gtk::DrawingArea {
    let color_class = if count_tone == COUNT_TONE_NEEDS_YOU {
        "minga-tone-needs-you"
    } else if is_group {
        "minga-wk-icon-group"
    } else {
        "minga-muted"
    };
    let area = gtk::DrawingArea::builder()
        .content_width(ICON_SLOT_WIDTH)
        .content_height(ICON_SLOT_HEIGHT)
        .valign(gtk::Align::Center)
        .css_classes(["minga-wk-entry-icon", color_class])
        .accessible_role(gtk::AccessibleRole::Presentation)
        .build();
    area.set_draw_func(move |widget, cr, width, height| {
        let rgba = widget.color();
        cr.set_source_rgba(
            f64::from(rgba.red()),
            f64::from(rgba.green()),
            f64::from(rgba.blue()),
            f64::from(rgba.alpha()),
        );
        let side = f64::from(width.min(height));
        let ox = (f64::from(width) - side) / 2.0;
        let oy = (f64::from(height) - side) / 2.0;
        let _ = cr.save();
        cr.translate(ox, oy);
        cr.scale(side / 16.0, side / 16.0);
        draw_which_key_icon(cr, icon);
        let _ = cr.restore();
    });
    area
}

fn draw_sparkle(cr: &cairo::Context, cx: f64, cy: f64, r: f64) {
    let inner = r * 0.24;
    cr.move_to(cx, cy - r);
    cr.curve_to(cx + inner, cy - inner, cx + inner, cy - inner, cx + r, cy);
    cr.curve_to(cx + inner, cy + inner, cx + inner, cy + inner, cx, cy + r);
    cr.curve_to(cx - inner, cy + inner, cx - inner, cy + inner, cx - r, cy);
    cr.curve_to(cx - inner, cy - inner, cx - inner, cy - inner, cx, cy - r);
    cr.close_path();
    let _ = cr.fill();
}

fn rounded_rect(cr: &cairo::Context, x: f64, y: f64, w: f64, h: f64, r: f64) {
    let r = r.min(w / 2.0).min(h / 2.0);
    cr.new_sub_path();
    cr.arc(x + w - r, y + r, r, -FRAC_PI_2, 0.0);
    cr.arc(x + w - r, y + h - r, r, 0.0, FRAC_PI_2);
    cr.arc(x + r, y + h - r, r, FRAC_PI_2, PI);
    cr.arc(x + r, y + r, r, PI, 3.0 * FRAC_PI_2);
    cr.close_path();
}

fn draw_which_key_icon(cr: &cairo::Context, icon: WhichKeyIcon) {
    cr.set_line_cap(cairo::LineCap::Round);
    cr.set_line_join(cairo::LineJoin::Round);
    cr.set_line_width(1.4);

    match icon {
        WhichKeyIcon::Agent => {
            draw_sparkle(cr, 7.0, 7.2, 5.4);
            draw_sparkle(cr, 12.6, 12.2, 2.4);
        }
        WhichKeyIcon::Search => {
            cr.arc(6.8, 6.8, 4.4, 0.0, TAU);
            let _ = cr.stroke();
            cr.move_to(10.0, 10.0);
            cr.line_to(14.0, 14.0);
            let _ = cr.stroke();
        }
        WhichKeyIcon::Code => {
            cr.move_to(4.8, 4.6);
            cr.line_to(1.8, 8.0);
            cr.line_to(4.8, 11.4);
            let _ = cr.stroke();
            cr.move_to(11.2, 4.6);
            cr.line_to(14.2, 8.0);
            cr.line_to(11.2, 11.4);
            let _ = cr.stroke();
            cr.move_to(9.2, 3.2);
            cr.line_to(6.8, 12.8);
            let _ = cr.stroke();
        }
        WhichKeyIcon::Git => {
            cr.arc(4.2, 3.6, 1.9, 0.0, TAU);
            let _ = cr.stroke();
            cr.arc(4.2, 12.4, 1.9, 0.0, TAU);
            let _ = cr.stroke();
            cr.arc(11.8, 5.6, 1.9, 0.0, TAU);
            let _ = cr.stroke();
            cr.move_to(4.2, 5.5);
            cr.line_to(4.2, 10.5);
            let _ = cr.stroke();
            cr.move_to(11.8, 7.5);
            cr.curve_to(11.8, 10.0, 4.2, 9.0, 4.2, 10.5);
            let _ = cr.stroke();
        }
        WhichKeyIcon::File => {
            cr.move_to(3.6, 1.6);
            cr.line_to(9.4, 1.6);
            cr.line_to(12.4, 4.6);
            cr.line_to(12.4, 14.4);
            cr.line_to(3.6, 14.4);
            cr.close_path();
            let _ = cr.stroke();
            cr.move_to(9.4, 1.6);
            cr.line_to(9.4, 4.6);
            cr.line_to(12.4, 4.6);
            let _ = cr.stroke();
        }
        WhichKeyIcon::Buffers => {
            rounded_rect(cr, 5.2, 5.2, 8.8, 8.8, 1.6);
            let _ = cr.stroke();
            cr.move_to(2.2, 10.5);
            cr.line_to(2.2, 2.2);
            cr.line_to(10.5, 2.2);
            let _ = cr.stroke();
        }
        WhichKeyIcon::Windows => {
            rounded_rect(cr, 1.8, 2.6, 12.4, 10.8, 1.8);
            let _ = cr.stroke();
            cr.move_to(1.8, 5.6);
            cr.line_to(14.2, 5.6);
            let _ = cr.stroke();
            cr.move_to(8.0, 5.6);
            cr.line_to(8.0, 13.4);
            let _ = cr.stroke();
        }
        WhichKeyIcon::Open => {
            rounded_rect(cr, 1.8, 2.6, 12.4, 10.8, 1.8);
            let _ = cr.stroke();
            cr.move_to(6.2, 2.6);
            cr.line_to(6.2, 13.4);
            let _ = cr.stroke();
            cr.move_to(3.4, 5.6);
            cr.line_to(4.6, 5.6);
            cr.move_to(3.4, 8.0);
            cr.line_to(4.6, 8.0);
            let _ = cr.stroke();
        }
        WhichKeyIcon::Help => {
            cr.arc(8.0, 8.0, 6.2, 0.0, TAU);
            let _ = cr.stroke();
            cr.move_to(6.2, 5.8);
            cr.curve_to(6.2, 4.1, 9.8, 4.1, 9.8, 5.9);
            cr.curve_to(9.8, 7.2, 8.0, 7.4, 8.0, 9.1);
            let _ = cr.stroke();
            cr.arc(8.0, 11.4, 0.85, 0.0, TAU);
            let _ = cr.fill();
        }
        WhichKeyIcon::Toggles => {
            rounded_rect(cr, 2.0, 2.8, 12.0, 4.4, 2.2);
            let _ = cr.stroke();
            cr.arc(11.6, 5.0, 1.2, 0.0, TAU);
            let _ = cr.fill();
            rounded_rect(cr, 2.0, 8.8, 12.0, 4.4, 2.2);
            let _ = cr.stroke();
            cr.arc(4.4, 11.0, 1.2, 0.0, TAU);
            let _ = cr.fill();
        }
        WhichKeyIcon::Quit => {
            cr.arc(8.0, 8.6, 5.4, -FRAC_PI_4, PI + FRAC_PI_4);
            let _ = cr.stroke();
            cr.move_to(8.0, 2.0);
            cr.line_to(8.0, 7.6);
            let _ = cr.stroke();
        }
        WhichKeyIcon::Terminal => {
            rounded_rect(cr, 1.8, 2.6, 12.4, 10.8, 1.8);
            let _ = cr.stroke();
            cr.move_to(4.6, 6.0);
            cr.line_to(7.0, 8.0);
            cr.line_to(4.6, 10.0);
            let _ = cr.stroke();
            cr.move_to(8.4, 10.2);
            cr.line_to(11.6, 10.2);
            let _ = cr.stroke();
        }
        WhichKeyIcon::List => {
            for y in [4.0, 8.0, 12.0] {
                cr.arc(2.8, y, 0.9, 0.0, TAU);
                let _ = cr.fill();
                cr.move_to(5.8, y);
                cr.line_to(14.0, y);
                let _ = cr.stroke();
            }
        }
        WhichKeyIcon::Check => {
            cr.arc(8.0, 8.0, 6.2, 0.0, TAU);
            let _ = cr.stroke();
            cr.move_to(5.2, 8.2);
            cr.line_to(7.2, 10.2);
            cr.line_to(11.0, 5.8);
            let _ = cr.stroke();
        }
        WhichKeyIcon::Stop => {
            cr.arc(8.0, 8.0, 6.2, 0.0, TAU);
            let _ = cr.stroke();
            rounded_rect(cr, 5.6, 5.6, 4.8, 4.8, 0.9);
            let _ = cr.fill();
        }
        WhichKeyIcon::Edit => {
            cr.move_to(10.6, 2.4);
            cr.line_to(13.6, 5.4);
            cr.line_to(6.0, 13.0);
            cr.line_to(3.0, 13.0);
            cr.line_to(3.0, 10.0);
            cr.close_path();
            let _ = cr.stroke();
        }
        WhichKeyIcon::Queue => {
            rounded_rect(cr, 2.2, 8.6, 11.6, 5.0, 1.4);
            let _ = cr.stroke();
            cr.move_to(4.2, 6.0);
            cr.line_to(11.8, 6.0);
            cr.move_to(4.2, 3.4);
            cr.line_to(11.8, 3.4);
            let _ = cr.stroke();
        }
        WhichKeyIcon::Pin => {
            cr.move_to(5.4, 2.6);
            cr.line_to(10.6, 2.6);
            cr.line_to(9.8, 6.4);
            cr.line_to(12.2, 8.8);
            cr.line_to(3.8, 8.8);
            cr.line_to(6.2, 6.4);
            cr.close_path();
            let _ = cr.stroke();
            cr.move_to(8.0, 8.8);
            cr.line_to(8.0, 14.2);
            let _ = cr.stroke();
        }
        WhichKeyIcon::Save => {
            cr.move_to(8.0, 2.0);
            cr.line_to(8.0, 9.6);
            let _ = cr.stroke();
            cr.move_to(5.2, 7.0);
            cr.line_to(8.0, 9.8);
            cr.line_to(10.8, 7.0);
            let _ = cr.stroke();
            cr.move_to(2.4, 10.2);
            cr.line_to(2.4, 13.4);
            cr.line_to(13.6, 13.4);
            cr.line_to(13.6, 10.2);
            let _ = cr.stroke();
        }
        WhichKeyIcon::Trash => {
            cr.move_to(2.6, 4.4);
            cr.line_to(13.4, 4.4);
            cr.move_to(6.0, 2.2);
            cr.line_to(10.0, 2.2);
            cr.move_to(4.2, 4.4);
            cr.line_to(5.0, 13.8);
            cr.line_to(11.0, 13.8);
            cr.line_to(11.8, 4.4);
            cr.move_to(6.8, 7.0);
            cr.line_to(6.8, 11.4);
            cr.move_to(9.2, 7.0);
            cr.line_to(9.2, 11.4);
            let _ = cr.stroke();
        }
        WhichKeyIcon::Copy => {
            rounded_rect(cr, 5.4, 4.6, 8.0, 9.4, 1.2);
            let _ = cr.stroke();
            cr.move_to(3.0, 11.0);
            cr.line_to(3.0, 2.4);
            cr.line_to(10.4, 2.4);
            let _ = cr.stroke();
        }
        WhichKeyIcon::Spark => {
            cr.move_to(2.6, 13.4);
            cr.line_to(11.6, 4.4);
            let _ = cr.stroke();
            draw_sparkle(cr, 12.2, 3.8, 2.2);
            draw_sparkle(cr, 5.2, 4.0, 1.8);
        }
        WhichKeyIcon::Next => {
            cr.move_to(2.4, 8.0);
            cr.line_to(13.4, 8.0);
            let _ = cr.stroke();
            cr.move_to(9.2, 4.0);
            cr.line_to(13.4, 8.0);
            cr.line_to(9.2, 12.0);
            let _ = cr.stroke();
        }
        WhichKeyIcon::Prev => {
            cr.move_to(13.6, 8.0);
            cr.line_to(2.6, 8.0);
            let _ = cr.stroke();
            cr.move_to(6.8, 4.0);
            cr.line_to(2.6, 8.0);
            cr.line_to(6.8, 12.0);
            let _ = cr.stroke();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(key: &str, label: &str, section: &str, kind: u8, icon: &str) -> WhichKeyPanelEntry {
        WhichKeyPanelEntry {
            kind,
            key: key.as_bytes().to_vec(),
            codepoint: key.chars().next().unwrap_or(' ') as u32,
            modifiers: 0,
            label: label.as_bytes().to_vec(),
            section: section.as_bytes().to_vec(),
            count: Vec::new(),
            count_tone: 0,
            platform_key: Vec::new(),
            icon: icon.as_bytes().to_vec(),
        }
    }

    #[test]
    fn build_columns_groups_consecutive_sections_and_splits_at_max_rows() {
        let mut entries = Vec::new();
        for i in 0..14 {
            entries.push(entry("a", &format!("Cmd {i}"), "First", 0, "file"));
        }
        entries.push(entry("b", "Group ›", "Second", 1, "agent"));

        let cols = build_columns(&entries, MAX_ROWS_PER_COLUMN, 2);
        assert_eq!(cols.len(), 3);
        assert_eq!(cols[0].title, "First");
        assert!(cols[0].has_heading);
        assert!(cols[0].has_icons);
        assert_eq!(cols[0].entries.len(), 12);
        // Continuation column of the same section keeps the heading slot without repeating the title.
        assert_eq!(cols[1].title, "");
        assert!(cols[1].has_heading);
        assert_eq!(cols[1].entries.len(), 2);
        assert_eq!(cols[2].title, "Second");
        assert_eq!(cols[2].entries.len(), 1);
    }

    #[test]
    fn build_columns_balances_single_unnamed_section_across_columns() {
        let entries = vec![
            entry("f", "Find file", "", 0, "file"),
            entry("s", "Save", "", 0, "save"),
            entry("r", "Recent", "", 0, "list"),
            entry("c", "Open config", "", 0, "edit"),
            entry("n", "New file", "", 0, "file"),
            entry("d", "Delete file", "", 0, "trash"),
            entry("y", "Copy path", "", 0, "copy"),
        ];
        let cols = build_columns(&entries, MAX_ROWS_PER_COLUMN, 4);
        assert_eq!(cols.len(), 4);
        assert!(!cols[0].has_heading);
        assert_eq!(cols[0].entries.len(), 2);
        assert_eq!(cols[1].entries.len(), 2);
        assert_eq!(cols[2].entries.len(), 2);
        assert_eq!(cols[3].entries.len(), 1);
    }

    #[test]
    fn build_columns_omits_icons_when_none_provided() {
        let entries = vec![
            entry("j", "Next", "", 0, ""),
            entry("k", "Previous", "", 0, ""),
        ];
        let cols = build_columns(&entries, MAX_ROWS_PER_COLUMN, 2);
        assert_eq!(cols.len(), 2);
        assert!(!cols[0].has_icons);
    }

    #[test]
    fn columns_per_band_respects_min_column_width_and_caps() {
        // 1068 px available -> (1068 + 24) / 209 = 5
        assert_eq!(columns_per_band(4, 17, 1068), 4);
        assert_eq!(columns_per_band(1, 8, 1068), 4);
        assert_eq!(columns_per_band(1, 2, 1068), 2);
        // 488 px available -> (488 + 24) / 209 = 2
        assert_eq!(columns_per_band(4, 17, 488), 2);
        assert_eq!(columns_per_band(1, 8, 488), 2);
        // 180 px available -> 1
        assert_eq!(columns_per_band(4, 17, 180), 1);
    }

    #[test]
    fn arrange_columns_builds_equal_width_bands_with_centered_dividers() {
        let ((total_w, total_h), rects, dividers) =
            arrange_columns(|_| vec![100, 120, 80, 90], 2, 424, 24, 8);
        assert_eq!(total_w, 424);
        assert_eq!(total_h, 120 + 8 + 90);
        assert_eq!(
            rects,
            vec![
                FlowRect {
                    x: 0,
                    y: 0,
                    width: 200,
                    height: 120,
                },
                FlowRect {
                    x: 224,
                    y: 0,
                    width: 200,
                    height: 120,
                },
                FlowRect {
                    x: 0,
                    y: 128,
                    width: 200,
                    height: 90,
                },
                FlowRect {
                    x: 224,
                    y: 128,
                    width: 200,
                    height: 90,
                },
            ]
        );
        assert_eq!(
            dividers,
            vec![
                FlowRect {
                    x: 211,
                    y: 0,
                    width: 1,
                    height: 120,
                },
                FlowRect {
                    x: 211,
                    y: 128,
                    width: 1,
                    height: 90,
                },
            ]
        );
    }

    #[test]
    fn all_24_semantic_icons_resolve_and_unknown_returns_none() {
        for name in [
            "agent", "search", "code", "git", "file", "buffers", "windows", "open", "help",
            "toggles", "quit", "terminal", "list", "check", "stop", "edit", "queue", "pin", "save",
            "trash", "copy", "spark", "next", "prev",
        ] {
            assert!(
                WhichKeyIcon::from_bytes(name.as_bytes()).is_some(),
                "icon `{name}` must resolve"
            );
        }
        assert_eq!(WhichKeyIcon::from_bytes(b""), None);
        assert_eq!(WhichKeyIcon::from_bytes(b"unknown"), None);
    }

    #[test]
    fn display_helpers_strip_group_chevron_and_needs_you_dot() {
        assert_eq!(display_label("Queue ›", true), "Queue");
        assert_eq!(display_label("Queue›", true), "Queue");
        assert_eq!(display_label("Queue ›", false), "Queue ›");
        assert_eq!(
            display_count("· 1 needs you", COUNT_TONE_NEEDS_YOU),
            "1 needs you"
        );
        assert_eq!(display_count("· 2", 0), "· 2");
    }

    #[test]
    fn fade_duration_is_120ms_and_zero_under_reduce_motion() {
        assert_eq!(fade_duration_ms(false), 120);
        assert_eq!(fade_duration_ms(true), 0);
    }
}
