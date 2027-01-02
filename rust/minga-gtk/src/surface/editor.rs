//! The editor panes: one [`EditorView`] per window of the published model, placed where the BEAM laid the window out.
//!
//! Each pane reads its window through a [`ModelSource`] built from the published model and the window's chrome. A window the model drops loses its pane. A window with no pane geometry is not shown, because the BEAM has not placed it.
//!
//! **Row fit** belongs to the frontend (ADR-0001). The pane area reports the rows and columns that fit it, `floor(height / row pitch)` and the columns left after the gutter's pixel margins (`GridFit.swift`, as the widget computes it for one pane), through [`EditorSurface::connect_grid`]; the shell sends them in `ready` and `resize`. The BEAM lays out windows on that grid, so a pane's pixel rectangle is its cell rectangle times the cell size, plus the gutter margins the grid left over.
//!
//! **Presentations.** Pointer hits use the last drawn source. A committed candidate can replace it only when the widget publishes matching hit geometry. The surface discards an identity only when neither source can use it.

use std::cell::RefCell;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::rc::Rc;

use gtk::prelude::*;
use gtk::{gdk, gio, glib};
use gtk4 as gtk;
use minga_wire::generated::messages::{PaneFileIcon, PaneFileIdentity, PaneReviewSource, Rect};
use minga_wire::hand::gui_split_separators::GuiSplitSeparators;
use minga_wire::outbound::{
    DropTarget, GuiAction, PresentationLifetime, ScrollBatch, TextPosition,
};

use super::agent_composer::PROMPT_WINDOW_ID;
use super::pane_header::{PaneHeaderKind, SplitPaneHeader};
use super::{IntentSink, Presented, Surface, SurfaceKind};
use crate::editor::{
    CellMetrics, EditorSource, EditorTheme, EditorView, FontSpec, GUTTER_LEFT_MARGIN,
    GUTTER_RIGHT_GAP, GridSize, PointerEvent,
};
use crate::shell::pointer::{PaneOrigin, PointerIntent, ScrollRemainder, translate};
use crate::shell::scroll::VerticalScrollState;
use crate::shell::source::ModelSource;
use crate::style::metrics as style_metrics;

type CaretCallback = dyn Fn(&EditorView, Option<gdk::Rectangle>);
pub type PixelRect = (f64, f64, f64, f64);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct ReportedPaneRowFit {
    generation: u64,
    cols: u16,
    rows: u16,
    shows_label: bool,
    measured_rows: u16,
}

/// One window's pane.
struct Pane {
    view: EditorView,
    header: SplitPaneHeader,
    source: Option<Rc<ModelSource>>,
    file_identity: Option<PaneFileIdentity>,
    file_icon: Option<PaneFileIcon>,
    review_source: Option<PaneReviewSource>,
    accessibility_generation: u64,
    origin: PaneOrigin,
    remainder: ScrollRemainder,
    vertical_scroll: VerticalScrollState,
    /// The source and pane origin paired with the widget's last drawn hit geometry.
    drawn: Option<(Rc<ModelSource>, PaneOrigin)>,
}

impl Pane {
    fn drawn_id(&self) -> Option<u64> {
        self.drawn
            .as_ref()
            .and_then(|(source, _)| source.presentation_id())
    }

    fn committed_id(&self) -> Option<u64> {
        self.source
            .as_ref()
            .and_then(|source| source.presentation_id())
    }
}

struct State {
    panes: BTreeMap<u16, Pane>,
    font: FontSpec,
    theme: Option<EditorTheme>,
    cursor_animation: Option<bool>,
    link_cursor: bool,
    grid: Option<GridSize>,
    split_separators: Option<Rc<GuiSplitSeparators>>,
    last_pane_row_fits: HashMap<u16, ReportedPaneRowFit>,
    grid_callbacks: Vec<Box<dyn Fn(GridSize)>>,
    caret_callbacks: Vec<Rc<CaretCallback>>,
    /// The window the gutter or focus owner names as active.
    active: Option<u16>,
    /// The window id currently rendered natively by `TaskReviewSurface`.
    suppressed_review_window: Option<u16>,
    /// Counter for editor pane file drops (high bit set so IDs stay disjoint from conversation drops).
    next_drop_id: u32,
}

/// The editor panes.
pub struct EditorSurface {
    root: gtk::Overlay,
    sizer: gtk::DrawingArea,
    fixed: gtk::Fixed,
    tasks_dimming: gtk::Box,
    sink: IntentSink,
    state: Rc<RefCell<State>>,
}

impl EditorSurface {
    pub fn new(sink: IntentSink) -> Rc<EditorSurface> {
        let sizer = gtk::DrawingArea::builder()
            .hexpand(true)
            .vexpand(true)
            .can_target(false)
            .build();
        let fixed = gtk::Fixed::builder().hexpand(true).vexpand(true).build();
        fixed.set_overflow(gtk::Overflow::Hidden);
        let tasks_dimming = gtk::Box::builder()
            .hexpand(true)
            .vexpand(true)
            .can_target(false)
            .focusable(false)
            .visible(false)
            .accessible_role(gtk::AccessibleRole::Presentation)
            .css_classes(["minga-tasks-editor-dimming"])
            .build();
        let root = gtk::Overlay::builder()
            .hexpand(true)
            .vexpand(true)
            .css_classes(["minga-editor-area"])
            .build();
        root.set_child(Some(&sizer));
        root.add_overlay(&fixed);
        root.add_overlay(&tasks_dimming);
        let surface = Rc::new(EditorSurface {
            root,
            sizer,
            fixed,
            tasks_dimming,
            sink,
            state: Rc::new(RefCell::new(State {
                panes: BTreeMap::new(),
                font: FontSpec::default(),
                theme: None,
                cursor_animation: None,
                link_cursor: false,
                grid: None,
                split_separators: None,
                last_pane_row_fits: HashMap::new(),
                grid_callbacks: Vec::new(),
                caret_callbacks: Vec::new(),
                active: None,
                suppressed_review_window: None,
                next_drop_id: 0,
            })),
        });
        let weak = Rc::downgrade(&surface);
        surface.sizer.connect_resize(move |_, _, _| {
            if let Some(surface) = weak.upgrade() {
                surface.report_grid();
                surface.place_panes();
            }
        });
        surface
    }

    /// Calls `callback` with the grid that fits the pane area, now if it is known and again whenever it changes.
    /// Calls `callback` with the active pane and its caret cell, in the pane's coordinates, whenever the caret moves or another pane becomes active.
    pub fn connect_caret(&self, callback: impl Fn(&EditorView, Option<gdk::Rectangle>) + 'static) {
        self.state
            .borrow_mut()
            .caret_callbacks
            .push(Rc::new(callback));
    }

    fn caret_moved(&self, window_id: u16, view: &EditorView, rect: Option<gdk::Rectangle>) {
        let callbacks = {
            let state = self.state.borrow();
            if state.active != Some(window_id) {
                return;
            }
            state.caret_callbacks.clone()
        };
        for callback in callbacks {
            callback(view, rect);
        }
    }

    pub fn connect_grid(&self, callback: impl Fn(GridSize) + 'static) {
        let grid = self.state.borrow().grid;
        if let Some(grid) = grid {
            callback(grid);
        }
        self.state
            .borrow_mut()
            .grid_callbacks
            .push(Box::new(callback));
    }

    pub fn grid(&self) -> Option<GridSize> {
        self.state.borrow().grid
    }

    pub fn cell_metrics(&self) -> CellMetrics {
        self.metrics()
    }

    fn metrics(&self) -> CellMetrics {
        let font = self.state.borrow().font.clone();
        CellMetrics::measure(&self.sizer.pango_context(), &font)
    }

    fn report_grid(&self) {
        let (width, height) = (
            f64::from(self.sizer.width()),
            f64::from(self.sizer.height()),
        );
        if width <= 0.0 || height <= 0.0 {
            return;
        }
        let metrics = self.metrics();
        let grid = fit(width, height, &metrics);
        let callbacks = {
            let mut state = self.state.borrow_mut();
            if state.grid == Some(grid) {
                return;
            }
            state.grid = Some(grid);
            std::mem::take(&mut state.grid_callbacks)
        };
        for callback in &callbacks {
            callback(grid);
        }
        let mut state = self.state.borrow_mut();
        let added = std::mem::take(&mut state.grid_callbacks);
        state.grid_callbacks = callbacks;
        state.grid_callbacks.extend(added);
    }

    /// The editor font from `set_font`, `set_font_fallback`, `register_font` and the line spacing.
    pub fn set_font(&self, font: FontSpec) {
        {
            let mut state = self.state.borrow_mut();
            if state.font == font {
                return;
            }
            state.font = font.clone();
            for pane in state.panes.values() {
                pane.view.set_font(font.clone());
            }
        }
        self.report_grid();
        self.place_panes();
    }

    pub fn font(&self) -> FontSpec {
        self.state.borrow().font.clone()
    }

    pub fn set_theme(&self, theme: EditorTheme) {
        let mut state = self.state.borrow_mut();
        for pane in state.panes.values() {
            pane.view.set_theme(theme.clone());
        }
        state.theme = Some(theme);
    }

    /// Updates the editor panes' pointer cursor for `Effect::LinkCursor`.
    pub fn set_link_cursor(&self, active: bool) {
        let mut state = self.state.borrow_mut();
        state.link_cursor = active;
        for pane in state.panes.values() {
            pane.view.set_link_cursor(active);
        }
    }

    /// Returns whether `Effect::LinkCursor` is active on this surface.
    pub fn link_cursor(&self) -> bool {
        self.state.borrow().link_cursor
    }

    /// Re-evaluates pointer hover on mapped editor panes when a modifier key changes.
    pub fn handle_modifier_key_event(
        &self,
        keyval: gdk::Key,
        state: gdk::ModifierType,
        pressed: bool,
    ) {
        let views: Vec<EditorView> = self
            .state
            .borrow()
            .panes
            .values()
            .filter(|pane| pane.view.is_visible() && pane.view.is_mapped())
            .map(|pane| pane.view.clone())
            .collect();
        for view in views {
            view.handle_modifier_key_event(keyval, state, pressed);
        }
    }

    /// The active window's source: where the input method commits and whose selection is the primary selection.
    pub fn active_source(&self) -> Option<Rc<ModelSource>> {
        let state = self.state.borrow();
        let active = state.active?;
        state.panes.get(&active)?.source.clone()
    }

    /// The active window's widget, for the input method's cursor location.
    /// Draws the input method's preedit in the active pane and clears it from every other.
    pub fn set_preedit(&self, preedit: Option<crate::editor::Preedit>) {
        let state = self.state.borrow();
        for (window_id, pane) in &state.panes {
            let shown = if state.active == Some(*window_id) {
                preedit.clone()
            } else {
                None
            };
            pane.view.set_preedit(shown);
        }
    }

    fn view(&self, window_id: u16) -> Option<EditorView> {
        self.state
            .borrow()
            .panes
            .get(&window_id)
            .map(|p| p.view.clone())
    }

    pub fn active_view(&self) -> Option<EditorView> {
        let state = self.state.borrow();
        let active = state.active?;
        state.panes.get(&active).map(|p| p.view.clone())
    }

    /// Native Jump Bar height (in pixels) above the active pane body, or `0.0` when unlabelled.
    ///
    /// Wire grid anchors already include the pane's global grid row and column, so callers add
    /// only this native header offset rather than the active view's full widget origin.
    pub fn active_header_height(&self) -> f64 {
        let state = self.state.borrow();
        let Some(active) = state.active else {
            return 0.0;
        };
        let Some(pane) = state.panes.get(&active) else {
            return 0.0;
        };
        if pane.header.is_shown() {
            f64::from(style_metrics::pane_header::HEIGHT_PX)
        } else {
            0.0
        }
    }

    /// Asks the BEAM to return keyboard focus from chrome to the active file pane.
    pub fn request_active_focus(&self) -> bool {
        let state = self.state.borrow();
        let Some((window_id, pane)) = state
            .active
            .and_then(|id| state.panes.get(&id).map(|p| (id, p)))
        else {
            return false;
        };
        self.sink.action(GuiAction::FocusWindow {
            window_id,
            generation: pane.accessibility_generation,
        })
    }

    /// Drops local files onto editor pane `window_id` at widget point `(x, y)`, sending `drop_files`
    /// with target `0` (`DropTarget::Text`) so the BEAM opens them as buffers (#5300 AC 5).
    pub fn drop_files_on_pane(&self, window_id: u16, x: f64, y: f64, paths: &[&Path]) -> bool {
        if paths.is_empty() {
            return false;
        }
        let (drop_id, position) = {
            let mut state = self.state.borrow_mut();
            let seq = state.next_drop_id.wrapping_add(1) & 0x7FFF_FFFF;
            state.next_drop_id = seq.max(1);
            let drop_id = 0x8000_0000 | state.next_drop_id;
            let position = state.panes.get(&window_id).map_or(
                TextPosition {
                    window_id,
                    presentation_id: 0,
                    row_index: 0,
                    row_id: 0,
                    utf16_offset: 0,
                },
                |pane| {
                    let source = pane.drawn.as_ref().map(|(s, _)| s).or(pane.source.as_ref());
                    let presentation_id = source.and_then(|s| s.presentation_id()).unwrap_or(0);
                    let hit = source.and_then(|src| {
                        let cell = pane.view.cell_at(x, y);
                        let last = EditorSource::row_count(src.as_ref()).checked_sub(1)?;
                        src.hit(cell.row.min(last), cell.col)
                    });
                    match hit {
                        Some(h) => TextPosition {
                            window_id,
                            presentation_id,
                            row_index: h.store_index,
                            row_id: h.row_id,
                            utf16_offset: h.utf16_offset,
                        },
                        None => TextPosition {
                            window_id,
                            presentation_id,
                            row_index: 0,
                            row_id: 0,
                            utf16_offset: 0,
                        },
                    }
                },
            );
            (drop_id, position)
        };
        let encoded: Vec<Vec<u8>> = paths
            .iter()
            .map(|p| p.as_os_str().as_encoded_bytes().to_vec())
            .collect();
        self.sink.action(GuiAction::DropFiles {
            drop_id,
            target: DropTarget::Text(position),
            paths: encoded,
        })
    }

    fn new_pane(self: &Rc<Self>, window_id: u16, state: &State) -> Pane {
        let view = EditorView::new();
        view.set_font(state.font.clone());
        if let Some(theme) = &state.theme {
            view.set_theme(theme.clone());
        }
        if let Some(enabled) = state.cursor_animation {
            view.set_caret_animation(enabled);
        }
        view.set_link_cursor(state.link_cursor);
        let weak = Rc::downgrade(self);
        view.connect_pointer(move |event| {
            if let Some(surface) = weak.upgrade() {
                surface.pointer(window_id, event);
            }
        });
        let weak = Rc::downgrade(self);
        view.on_drawn(move || {
            if let Some(surface) = weak.upgrade() {
                surface.publish_drawn(window_id);
            }
        });
        let weak = Rc::downgrade(self);
        view.connect_caret_moved(move |rect| {
            if let Some(surface) = weak.upgrade()
                && let Some(view) = surface.view(window_id)
            {
                surface.caret_moved(window_id, &view, rect);
            }
        });
        install_editor_pane_drop_target(self, window_id, &view);
        let header = SplitPaneHeader::new(self.sink.clone());
        self.fixed.put(&view, 0.0, 0.0);
        self.fixed.put(&header.widget(), 0.0, 0.0);
        Pane {
            view,
            header,
            source: None,
            file_identity: None,
            file_icon: None,
            review_source: None,
            accessibility_generation: 0,
            origin: PaneOrigin::default(),
            remainder: ScrollRemainder::default(),
            vertical_scroll: VerticalScrollState::default(),
            drawn: None,
        }
    }

    fn publish_drawn(&self, window_id: u16) {
        let (old, new) = {
            let mut state = self.state.borrow_mut();
            let Some(pane) = state.panes.get_mut(&window_id) else {
                return;
            };
            let Some(source) = &pane.source else {
                return;
            };
            if pane
                .drawn
                .as_ref()
                .is_some_and(|(drawn, _)| Rc::ptr_eq(drawn, source))
            {
                return;
            }
            let old = pane.drawn_id();
            let new = source.presentation_id();
            pane.drawn = Some((Rc::clone(source), pane.origin));
            (old, new)
        };
        if old != new {
            if let Some(id) = new {
                self.sink
                    .presentation(window_id, id, PresentationLifetime::Active);
            }
            if let Some(id) = old {
                self.sink
                    .presentation(window_id, id, PresentationLifetime::Discarded);
            }
        }
    }

    fn pointer(&self, window_id: u16, event: &PointerEvent) {
        enum ReadyIntent {
            Pointer(PointerIntent),
            ScrollBatch(ScrollBatch),
        }

        let mut immediate_offset: Option<(EditorView, f64)> = None;
        let ready: Vec<ReadyIntent> = {
            let mut state = self.state.borrow_mut();
            let Some(pane) = state.panes.get_mut(&window_id) else {
                return;
            };
            let (source, origin) = if matches!(event, PointerEvent::Scroll { .. }) {
                let Some(source) = &pane.source else {
                    return;
                };
                (Rc::clone(source), pane.origin)
            } else {
                let Some((source, origin)) = &pane.drawn else {
                    return;
                };
                (Rc::clone(source), *origin)
            };
            let translated = translate(event, &source, origin, &mut pane.remainder);
            let mut next_seq = self.sink.peek_scroll_seq();
            let mut out = Vec::with_capacity(translated.len());
            for intent in translated {
                match intent {
                    PointerIntent::Scroll {
                        window_id: target,
                        rows,
                    } => {
                        let batch = pane.vertical_scroll.prepare_intent(&source, next_seq, rows);
                        let _ = target;
                        next_seq = next_seq.wrapping_add(1).max(1);
                        out.push(ReadyIntent::ScrollBatch(batch));
                    }
                    other => out.push(ReadyIntent::Pointer(other)),
                }
            }
            if let PointerEvent::Scroll { pitch, .. } = event
                && (source.window().scroll_presentation().is_some()
                    || source.window().anchor().is_some())
            {
                let effective_pitch = if *pitch > 0.0 {
                    *pitch
                } else {
                    pane.view.cell_metrics().map_or(0.0, |m| m.pitch)
                };
                if effective_pitch > 0.0 {
                    let (offset_px, hit_edge) = pane.vertical_scroll.local_offset_px(
                        &source,
                        pane.remainder.vertical_fraction(),
                        effective_pitch,
                    );
                    if hit_edge {
                        pane.remainder.clear_vertical();
                    }
                    immediate_offset = Some((pane.view.clone(), offset_px));
                }
            }
            out
        };
        if let Some((view, offset_px)) = immediate_offset {
            view.set_local_offset(offset_px);
        }
        for intent in ready {
            match intent {
                ReadyIntent::ScrollBatch(batch) => {
                    self.sink.send_scroll_batch(batch);
                }
                ReadyIntent::Pointer(PointerIntent::Text(event)) => {
                    self.sink.editor_text(event);
                }
                ReadyIntent::Pointer(PointerIntent::Mouse(event)) => {
                    self.sink.mouse(event);
                }
                ReadyIntent::Pointer(PointerIntent::Scroll { .. }) => {}
                ReadyIntent::Pointer(PointerIntent::Pan { window_id, columns }) => {
                    self.sink.pan(window_id, columns);
                }
                ReadyIntent::Pointer(PointerIntent::Command(name)) => {
                    self.sink.action(GuiAction::ExecuteCommand {
                        name: name.into_bytes(),
                    });
                }
                ReadyIntent::Pointer(PointerIntent::PastePrimary) => {
                    let sink = self.sink.clone();
                    let clipboard = self.root.display().primary_clipboard();
                    clipboard.read_text_async(None::<&gio::Cancellable>, move |text| {
                        if let Ok(Some(text)) = text
                            && !text.is_empty()
                        {
                            sink.paste(&text);
                        }
                    });
                }
            }
        }
    }

    /// Puts each pane at its window's cell rectangle, places the 32 px Jump Bar when shown, and reports per-pane row fits.
    fn place_panes(&self) {
        let metrics = self.metrics();
        let viewport_w = f64::from(self.sizer.width());
        let viewport_h = f64::from(self.sizer.height());
        let mut pending_fits: Vec<(u16, ReportedPaneRowFit)> = Vec::new();
        let mut active_fit_ids = HashSet::new();

        {
            let mut state = self.state.borrow_mut();
            let grid = state.grid;
            let separators = state.split_separators.clone();

            for (&window_id, pane) in &state.panes {
                if state.suppressed_review_window == Some(window_id) {
                    pane.view.set_visible(false);
                    pane.header.hide();
                    continue;
                }
                let Some(geometry) = pane
                    .source
                    .as_ref()
                    .and_then(|s| s.window().geometry().cloned())
                else {
                    pane.view.set_visible(false);
                    pane.header.hide();
                    continue;
                };

                let rect = geometry.total_rect;
                let (pane_x, pane_y, pane_w, pane_h) = adjusted_pane_frame(
                    &rect,
                    &metrics,
                    viewport_w,
                    viewport_h,
                    grid,
                    separators.as_deref(),
                );
                let shows_label = pane
                    .file_identity
                    .as_ref()
                    .is_some_and(|id| (id.flags & 0x04) != 0);
                let (header_frame, (cx, cy, _cw, ch)) =
                    split_header_frames(pane_x, pane_y, pane_w, pane_h, shows_label);

                if let (Some((hx, hy, hw, hh)), Some(identity)) =
                    (header_frame, pane.file_identity.as_ref())
                {
                    let hw_i32 = hw.round().max(1.0) as i32;
                    let hh_i32 = hh.round().max(1.0) as i32;
                    pane.header.update(&PaneHeaderKind::File {
                        window_id,
                        generation: pane.accessibility_generation,
                        identity: identity.clone(),
                        icon: pane.file_icon.clone(),
                        review_source: pane.review_source.clone(),
                        available_width_px: hw_i32,
                    });
                    pane.header.set_width_cap(hw_i32);
                    pane.header.widget().set_size_request(hw_i32, hh_i32);
                    self.fixed
                        .move_(&pane.header.widget(), hx.round(), hy.round());
                } else {
                    pane.header.hide();
                }

                // Preserve PANE_MARGINS allowance for the text canvas unless already clipped to the right edge.
                let view_w = {
                    let raw = (f64::from(rect.width) * metrics.cell_w + PANE_MARGINS).round();
                    if viewport_w > 0.0 && pane_x + raw > viewport_w {
                        (viewport_w - pane_x).round().max(1.0)
                    } else {
                        raw.max(pane_w.round()).max(1.0)
                    }
                };
                pane.view
                    .set_size_request(view_w as i32, ch.round().max(1.0) as i32);
                self.fixed.move_(&pane.view, cx.round(), cy.round());
                pane.view.set_visible(true);

                if window_id != PROMPT_WINDOW_ID
                    && pane.file_identity.is_some()
                    && metrics.pitch > 0.0
                {
                    active_fit_ids.insert(window_id);
                    let measured =
                        (ch / metrics.pitch).floor().clamp(0.0, f64::from(u16::MAX)) as u16;
                    if measured > 0 {
                        let allocated_cols = geometry.content_rect.width;
                        let allocated_rows = geometry.content_rect.height;
                        let previous = state.last_pane_row_fits.get(&window_id).copied();
                        let should_report = shows_label
                            || measured != allocated_rows
                            || previous.is_some_and(|p| p.shows_label);
                        if should_report {
                            let candidate = ReportedPaneRowFit {
                                generation: pane.accessibility_generation,
                                cols: allocated_cols,
                                rows: allocated_rows,
                                shows_label,
                                measured_rows: measured,
                            };
                            if previous != Some(candidate) {
                                pending_fits.push((window_id, candidate));
                            }
                        }
                    }
                }
            }

            state
                .last_pane_row_fits
                .retain(|window_id, _| active_fit_ids.contains(window_id));
        }

        let mut accepted = Vec::new();
        for (window_id, candidate) in pending_fits {
            if self.sink.action(GuiAction::PaneRowFit {
                window_id,
                generation: candidate.generation,
                rows: candidate.measured_rows,
            }) {
                accepted.push((window_id, candidate));
            }
        }
        if !accepted.is_empty() {
            let mut state = self.state.borrow_mut();
            for (window_id, candidate) in accepted {
                state.last_pane_row_fits.insert(window_id, candidate);
            }
        }
    }
}

/// Projects `rect` into pixel bounds, expanding top/bottom edges by half a row when adjacent to horizontal split separators (`EditorGeometry.frame`).
pub fn adjusted_pane_frame(
    rect: &Rect,
    metrics: &CellMetrics,
    viewport_w: f64,
    viewport_h: f64,
    grid: Option<GridSize>,
    separators: Option<&GuiSplitSeparators>,
) -> (f64, f64, f64, f64) {
    let end_col = u32::from(rect.col) + u32::from(rect.width);
    let end_row = u32::from(rect.row) + u32::from(rect.height);
    let left = f64::from(rect.col) * metrics.cell_w;

    let has_top_sep = separators.is_some_and(|seps| {
        seps.horizontals.iter().any(|h| {
            u32::from(h.row) + 1 == u32::from(rect.row)
                && h.col <= rect.col
                && u32::from(h.col) + u32::from(h.width) >= end_col
        })
    });
    let top = if has_top_sep {
        (f64::from(rect.row) - 0.5) * metrics.pitch
    } else {
        f64::from(rect.row) * metrics.pitch
    };

    let right = if let Some(g) = grid
        && end_col >= u32::from(g.cols)
        && viewport_w > 0.0
    {
        viewport_w
    } else {
        f64::from(end_col) * metrics.cell_w
    };

    let has_bottom_sep = separators.is_some_and(|seps| {
        seps.horizontals.iter().any(|h| {
            u32::from(h.row) == end_row
                && h.col <= rect.col
                && u32::from(h.col) + u32::from(h.width) >= end_col
        })
    });
    let bottom = if has_bottom_sep {
        (f64::from(end_row) + 0.5) * metrics.pitch
    } else if let Some(g) = grid
        && end_row >= u32::from(g.rows)
        && viewport_h > 0.0
    {
        viewport_h
    } else {
        f64::from(end_row) * metrics.pitch
    };

    let width = if viewport_w > 0.0 {
        (right.min(viewport_w) - left).max(1.0)
    } else {
        (right - left).max(1.0)
    };
    let height = if viewport_h > 0.0 {
        (bottom.min(viewport_h) - top).max(1.0)
    } else {
        (bottom - top).max(1.0)
    };
    (left, top, width, height)
}

/// Splits a pane rectangle into its optional 32 px Jump Bar frame and content frame below it.
pub fn split_header_frames(
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    shows_label: bool,
) -> (Option<PixelRect>, PixelRect) {
    if !shows_label || h <= 0.0 {
        return (None, (x, y, w, h.max(1.0)));
    }
    let header_h = f64::from(style_metrics::pane_header::HEIGHT_PX).min(h);
    let content_h = (h - header_h).max(1.0);
    (Some((x, y, w, header_h)), (x, y + header_h, w, content_h))
}

/// The pixels the gutter adds beside its cells, which the grid leaves over (`GUTTER_LEFT_MARGIN + GUTTER_RIGHT_GAP`).
const PANE_MARGINS: f64 = GUTTER_LEFT_MARGIN + GUTTER_RIGHT_GAP;

/// The grid that fits `width` by `height` pixels: `floor(height / pitch)` rows and the columns left after the gutter's margins, each at least 1.
pub fn fit(width: f64, height: f64, metrics: &CellMetrics) -> GridSize {
    GridSize {
        rows: (height / metrics.pitch)
            .floor()
            .clamp(1.0, f64::from(u16::MAX)) as u16,
        cols: ((width - PANE_MARGINS) / metrics.cell_w)
            .floor()
            .clamp(1.0, f64::from(u16::MAX)) as u16,
    }
}

fn install_editor_pane_drop_target(surface: &Rc<EditorSurface>, window_id: u16, view: &EditorView) {
    let formats = gdk::ContentFormatsBuilder::new()
        .add_type(gdk::FileList::static_type())
        .add_mime_type("text/uri-list")
        .build();
    let target = gtk::DropTargetAsync::new(Some(formats), gdk::DragAction::COPY);
    target.connect_accept(|_, drop| {
        let fmts = drop.formats();
        fmts.contains_type(gdk::FileList::static_type()) || fmts.contain_mime_type("text/uri-list")
    });
    let view_enter = view.downgrade();
    target.connect_drag_enter(move |_, _, _, _| {
        if let Some(v) = view_enter.upgrade() {
            v.add_css_class("minga-editor-drop-active");
        }
        gdk::DragAction::COPY
    });
    let view_motion = view.downgrade();
    target.connect_drag_motion(move |_, _, _, _| {
        if let Some(v) = view_motion.upgrade() {
            v.add_css_class("minga-editor-drop-active");
        }
        gdk::DragAction::COPY
    });
    let view_leave = view.downgrade();
    target.connect_drag_leave(move |_, _| {
        if let Some(v) = view_leave.upgrade() {
            v.remove_css_class("minga-editor-drop-active");
        }
    });
    let view_drop = view.downgrade();
    let surface_weak = Rc::downgrade(surface);
    target.connect_drop(move |_, drop, x, y| {
        if let Some(v) = view_drop.upgrade() {
            v.remove_css_class("minga-editor-drop-active");
        }
        let Some(surface) = surface_weak.upgrade() else {
            drop.finish(gdk::DragAction::empty());
            return false;
        };
        let drop_clone = drop.clone();
        drop.read_value_async(
            gdk::FileList::static_type(),
            glib::Priority::DEFAULT,
            None::<&gio::Cancellable>,
            move |res| {
                let paths: Vec<PathBuf> = res
                    .ok()
                    .and_then(|v| v.get::<gdk::FileList>().ok())
                    .map(|l| l.files().into_iter().filter_map(|f| f.path()).collect())
                    .unwrap_or_default();
                if paths.is_empty() {
                    drop_clone.finish(gdk::DragAction::empty());
                    return;
                }
                let refs: Vec<&Path> = paths.iter().map(PathBuf::as_path).collect();
                let sent = surface.drop_files_on_pane(window_id, x, y, &refs);
                drop_clone.finish(if sent {
                    gdk::DragAction::COPY
                } else {
                    gdk::DragAction::empty()
                });
            },
        );
        true
    });
    view.add_controller(target);
}

#[cfg(test)]
mod tests;

impl Surface for Rc<EditorSurface> {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::Editor
    }

    fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        let committed = model.committed;
        let chrome = model.chrome;
        let mut leases = Vec::new();
        let mut acks = Vec::new();
        let mut offset_updates: Vec<(EditorView, f64)> = Vec::new();
        let active_changed;
        let review_focused;
        {
            let mut state = self.state.borrow_mut();
            state.split_separators = chrome.split_separators().map(|s| Rc::new(s.clone()));
            state.suppressed_review_window = chrome
                .task_review()
                .filter(|r| r.generation != 0)
                .map(|r| r.window_id);
            if let Some(enabled) = chrome.cursor_animation()
                && state.cursor_animation != Some(enabled)
            {
                state.cursor_animation = Some(enabled);
                for pane in state.panes.values() {
                    pane.view.set_caret_animation(enabled);
                }
            }
            // Panes for windows the model no longer holds go, with their presentations.
            let gone: Vec<u16> = state
                .panes
                .keys()
                .filter(|id| **id == PROMPT_WINDOW_ID || committed.window(**id).is_none())
                .copied()
                .collect();
            for window_id in gone {
                if let Some(pane) = state.panes.remove(&window_id) {
                    self.fixed.remove(&pane.view);
                    self.fixed.remove(&pane.header.widget());
                    state.last_pane_row_fits.remove(&window_id);
                    let drawn = pane.drawn_id();
                    if let Some(id) = drawn {
                        leases.push((window_id, id));
                    }
                    if let Some(id) = pane.committed_id().filter(|id| Some(*id) != drawn) {
                        leases.push((window_id, id));
                    }
                }
            }
            for (window_id, window) in committed.windows() {
                if *window_id == PROMPT_WINDOW_ID {
                    continue;
                }
                if !state.panes.contains_key(window_id) {
                    let pane = self.new_pane(*window_id, &state);
                    state.panes.insert(*window_id, pane);
                }
                let window_chrome = chrome.window(*window_id);
                let source = Rc::new(ModelSource::new(window, window_chrome));
                let pane = state.panes.get_mut(window_id).expect("inserted above");
                let outcome = pane
                    .vertical_scroll
                    .reconcile(&source, pane.source.as_deref());
                if outcome.reset_remainder {
                    pane.remainder.clear_vertical();
                }
                if outcome.scroll_ack > 0 || outcome.horizontal_pan_ack > 0 {
                    acks.push((outcome.scroll_ack, outcome.horizontal_pan_ack));
                }
                let pitch = pane.view.cell_metrics().map_or(0.0, |m| m.pitch);
                let (offset_px, hit_edge) = pane.vertical_scroll.local_offset_px(
                    &source,
                    pane.remainder.vertical_fraction(),
                    pitch,
                );
                if hit_edge {
                    pane.remainder.clear_vertical();
                }
                offset_updates.push((pane.view.clone(), offset_px));
                pane.file_identity = window_chrome.and_then(|wc| wc.file_identity.clone());
                pane.file_icon = window_chrome.and_then(|wc| wc.file_icon.clone());
                pane.review_source = window_chrome.and_then(|wc| wc.review_source.clone());
                pane.accessibility_generation =
                    window_chrome.map_or(0, |wc| wc.accessibility_generation);
                if let Some(geometry) = window.geometry() {
                    pane.origin = PaneOrigin {
                        row: geometry.total_rect.row,
                        col: geometry.total_rect.col,
                    };
                }
                if let Some(id) = pane.committed_id()
                    && Some(id) != pane.drawn_id()
                    && Some(id) != source.presentation_id()
                {
                    leases.push((*window_id, id));
                }
                pane.view.set_source(source.clone());
                pane.source = Some(source);
            }
            active_changed = state.active != active_window(model);
            state.active = active_window(model);
            review_focused = state.suppressed_review_window.is_some()
                && state.suppressed_review_window == state.active;
        }
        for (window_id, id) in leases {
            self.sink
                .presentation(window_id, id, PresentationLifetime::Discarded);
        }
        for (scroll_ack, pan_ack) in acks {
            if scroll_ack > 0 {
                self.sink.acknowledge_scroll(scroll_ack);
            }
            if pan_ack > 0 {
                self.sink.acknowledge_pan(pan_ack);
            }
        }
        for (view, offset_px) in offset_updates {
            view.set_local_offset(offset_px);
        }
        self.place_panes();
        let tasks_focused = !chrome.is_open(SurfaceKind::Picker)
            && chrome
                .tasks_drawer()
                .is_some_and(|d| d.visible != 0 && d.focused != 0);
        if self.tasks_dimming.is_visible() != tasks_focused {
            self.tasks_dimming.set_visible(tasks_focused);
        }
        // The active pane takes the keyboard focus, so Orca reads it, unless another surface or non-editor widget owns focus.
        // TaskReview yields focus back to the active editor pane when focus switches panes or TaskReview closes.
        if chrome.focus().is_none_or(|f| f.surface == 0)
            && !review_focused
            && let Some(view) = self.active_view()
            && let Some(root) = view.root()
            && root.focus().is_none_or(|f| is_editor_or_review_focus(&f))
            && !view.has_focus()
        {
            view.grab_focus();
        }
        if active_changed
            && let Some(window_id) = self.state.borrow().active
            && let Some(view) = self.view(window_id)
        {
            self.caret_moved(window_id, &view, view.caret_rect());
        }
    }
}

fn is_editor_or_review_focus(widget: &gtk::Widget) -> bool {
    if widget.is::<EditorView>() {
        return true;
    }
    let mut cur = Some(widget.clone());
    while let Some(w) = cur {
        if w.has_css_class("minga-task-review") {
            return true;
        }
        cur = w.parent();
    }
    false
}

/// The window keys and the primary selection belong to: the focus owner's window when it names one, else the window whose gutter says it is active, else the only window.
pub fn active_window(model: Presented<'_>) -> Option<u16> {
    if let Some(owner) = model.chrome.focus()
        && let Ok(window_id) = u16::try_from(owner.window_id)
        && window_id != PROMPT_WINDOW_ID
        && model.committed.window(window_id).is_some()
    {
        return Some(window_id);
    }
    let windows = model.committed.windows();
    windows
        .keys()
        .find(|id| {
            **id != PROMPT_WINDOW_ID
                && model
                    .chrome
                    .window(**id)
                    .and_then(|c| c.gutter.as_ref())
                    .is_some_and(|g| g.window.is_active != 0)
        })
        .copied()
        .or_else(|| {
            windows
                .iter()
                .find(|(id, w)| **id != PROMPT_WINDOW_ID && w.geometry().is_some())
                .map(|(id, _)| *id)
        })
}
