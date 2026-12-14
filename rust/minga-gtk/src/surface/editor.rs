//! The editor panes: one [`EditorView`] per window of the published model, placed where the BEAM laid the window out.
//!
//! Each pane reads its window through a [`ModelSource`] built from the published model and the window's chrome. A window the model drops loses its pane. A window with no pane geometry is not shown, because the BEAM has not placed it.
//!
//! **Row fit** belongs to the frontend (ADR-0001). The pane area reports the rows and columns that fit it, `floor(height / row pitch)` and the columns left after the gutter's pixel margins (`GridFit.swift`, as the widget computes it for one pane), through [`EditorSurface::connect_grid`]; the shell sends them in `ready` and `resize`. The BEAM lays out windows on that grid, so a pane's pixel rectangle is its cell rectangle times the cell size, plus the gutter margins the grid left over.
//!
//! **Presentations.** Pointer input names the presentation the user saw. When a window's `gui_text_presentation` identity changes the surface reports the new one active and the old one discarded (`text_presentation_state`), in that order, and it discards a window's identity when the window goes.

use std::cell::RefCell;
use std::collections::BTreeMap;
use std::rc::Rc;

use gtk::prelude::*;
use gtk4 as gtk;
use minga_wire::outbound::{GuiAction, PresentationLifetime};

use super::agent_composer::PROMPT_WINDOW_ID;
use super::{IntentSink, Presented, Surface, SurfaceKind};
use crate::editor::{
    CellMetrics, EditorTheme, EditorView, FontSpec, GUTTER_LEFT_MARGIN, GUTTER_RIGHT_GAP, GridSize,
    PointerEvent,
};
use crate::shell::pointer::{PaneOrigin, PointerIntent, ScrollRemainder, translate};
use crate::shell::source::ModelSource;

type CaretCallback = dyn Fn(&EditorView, Option<gtk::gdk::Rectangle>);

/// One window's pane.
struct Pane {
    view: EditorView,
    source: Option<Rc<ModelSource>>,
    origin: PaneOrigin,
    remainder: ScrollRemainder,
    /// The presentation the BEAM was last told is active.
    presentation: Option<u64>,
}

struct State {
    panes: BTreeMap<u16, Pane>,
    font: FontSpec,
    theme: Option<EditorTheme>,
    cursor_animation: Option<bool>,
    grid: Option<GridSize>,
    grid_callbacks: Vec<Box<dyn Fn(GridSize)>>,
    caret_callbacks: Vec<Rc<CaretCallback>>,
    /// The window the gutter or focus owner names as active.
    active: Option<u16>,
    /// The window id currently rendered natively by `TaskReviewSurface`.
    suppressed_review_window: Option<u16>,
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
                grid: None,
                grid_callbacks: Vec::new(),
                caret_callbacks: Vec::new(),
                active: None,
                suppressed_review_window: None,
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
    pub fn connect_caret(
        &self,
        callback: impl Fn(&EditorView, Option<gtk::gdk::Rectangle>) + 'static,
    ) {
        self.state
            .borrow_mut()
            .caret_callbacks
            .push(Rc::new(callback));
    }

    fn caret_moved(&self, window_id: u16, view: &EditorView, rect: Option<gtk::gdk::Rectangle>) {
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

    fn new_pane(self: &Rc<Self>, window_id: u16, state: &State) -> Pane {
        let view = EditorView::new();
        view.set_font(state.font.clone());
        if let Some(theme) = &state.theme {
            view.set_theme(theme.clone());
        }
        if let Some(enabled) = state.cursor_animation {
            view.set_caret_animation(enabled);
        }
        let weak = Rc::downgrade(self);
        view.connect_pointer(move |event| {
            if let Some(surface) = weak.upgrade() {
                surface.pointer(window_id, event);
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
        self.fixed.put(&view, 0.0, 0.0);
        Pane {
            view,
            source: None,
            origin: PaneOrigin::default(),
            remainder: ScrollRemainder::default(),
            presentation: None,
        }
    }

    fn pointer(&self, window_id: u16, event: &PointerEvent) {
        let intents = {
            let mut state = self.state.borrow_mut();
            let Some(pane) = state.panes.get_mut(&window_id) else {
                return;
            };
            let Some(source) = pane.source.clone() else {
                return;
            };
            translate(event, &source, pane.origin, &mut pane.remainder)
        };
        for intent in intents {
            match intent {
                PointerIntent::Text(event) => {
                    self.sink.editor_text(event);
                }
                PointerIntent::Mouse(event) => {
                    self.sink.mouse(event);
                }
                PointerIntent::Scroll { window_id, rows } => {
                    self.sink.scroll(window_id, rows);
                }
                PointerIntent::Pan { window_id, columns } => {
                    self.sink.pan(window_id, columns);
                }
                PointerIntent::Command(name) => {
                    self.sink.action(GuiAction::ExecuteCommand {
                        name: name.into_bytes(),
                    });
                }
                PointerIntent::PastePrimary => {
                    let sink = self.sink.clone();
                    let clipboard = self.root.display().primary_clipboard();
                    clipboard.read_text_async(None::<&gtk::gio::Cancellable>, move |text| {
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

    /// Puts each pane at its window's cell rectangle.
    fn place_panes(&self) {
        let metrics = self.metrics();
        let state = self.state.borrow();
        for (&window_id, pane) in &state.panes {
            if state.suppressed_review_window == Some(window_id) {
                pane.view.set_visible(false);
                continue;
            }
            let Some(geometry) = pane
                .source
                .as_ref()
                .and_then(|s| s.window().geometry().cloned())
            else {
                pane.view.set_visible(false);
                continue;
            };
            let rect = geometry.total_rect;
            let x = f64::from(rect.col) * metrics.cell_w;
            let y = f64::from(rect.row) * metrics.pitch;
            let width = (f64::from(rect.width) * metrics.cell_w + PANE_MARGINS).round();
            let height = (f64::from(rect.height) * metrics.pitch).round();
            pane.view
                .set_size_request(width.max(1.0) as i32, height.max(1.0) as i32);
            self.fixed.move_(&pane.view, x.round(), y.round());
            pane.view.set_visible(true);
        }
    }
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
        let active_changed;
        let review_focused;
        {
            let mut state = self.state.borrow_mut();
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
                    if let Some(id) = pane.presentation {
                        leases.push((window_id, id, PresentationLifetime::Discarded));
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
                if let Some(geometry) = window.geometry() {
                    pane.origin = PaneOrigin {
                        row: geometry.total_rect.row,
                        col: geometry.total_rect.col,
                    };
                }
                let presentation = source.presentation_id();
                if presentation != pane.presentation {
                    if let Some(id) = presentation {
                        leases.push((*window_id, id, PresentationLifetime::Active));
                    }
                    if let Some(old) = pane.presentation {
                        leases.push((*window_id, old, PresentationLifetime::Discarded));
                    }
                    pane.presentation = presentation;
                }
                pane.view.set_source(source.clone());
                pane.source = Some(source);
            }
            active_changed = state.active != active_window(model);
            state.active = active_window(model);
            review_focused = state.suppressed_review_window.is_some()
                && state.suppressed_review_window == state.active;
        }
        for (window_id, presentation_id, state) in leases {
            self.sink.presentation(window_id, presentation_id, state);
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
