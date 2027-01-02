//! The editor widget: one GTK widget that draws a window's rows in `snapshot()`.

use std::cell::RefCell;
use std::collections::HashSet;
use std::rc::Rc;

use gtk::{gdk, glib, graphene, gsk, pango, prelude::*, subclass::prelude::*};
use gtk4 as gtk;
use minga_wire::hand::set_cursor_shape::CursorShape;

use super::accessible::{
    AccessibleModel, InlineObjectAccessible, changed_middle, inline_object_spoken_description,
    ordered,
};
use super::authorship::{AuthorMark, AuthorRole};
use super::cache::{RowCache, RowKey};
use super::columns::RowColumns;
use super::motion::{Blink, CaretMotion, CaretPoint, InlineObjectFade};
use super::paint::{self, CapsuleIcon, CapsuleState, Twist, TwistInk, rect, rgba, rgba_alpha};
use super::source::{
    EditorSource, EmptySource, FoldMark, INLINE_OBJECT_FILE, INLINE_OBJECT_IMAGE,
    INLINE_OBJECT_PASTE, Selection, SelectionKind, Sign, annotation_kind,
};
use super::text::{
    CapsuleKind, CellMetrics, FontSpec, ShapedRow, shape_label, shape_row_with_mode,
};
use super::theme::EditorTheme;
use super::{
    GridSize, OwedRelease, PointerArea, PointerCell, PointerEvent, Preedit, ReleaseLedger,
};
use crate::assets::AssetCache;
use crate::style::{self, Rgb, metrics as tokens};

/// Breathing room left of the gutter (`gutterLeftMarginPt`, `macos/Sources/Renderer/CoreTextMetalRenderer.swift`).
pub const GUTTER_LEFT_MARGIN: f64 = 6.0;
/// The gap between the gutter and the text (`gutterRightGapPt`).
pub const GUTTER_RIGHT_GAP: f64 = 14.0;
/// The content while the window has lost focus: "hollow cursor, chrome at rest" at 0.78 opacity (`Linux_FocusLost`, `Batch8_windows_focus_lost`; the stylesheet's `.minga-content:backdrop`).
const BACKDROP_OPACITY: f64 = 0.78;
/// Indent guide alpha, the active guide and the rest (`CoreTextMetalRenderer+Passes.swift`, guide pass).
const GUIDE_ACTIVE_ALPHA: f32 = 0.4;
const GUIDE_ALPHA: f32 = 0.15;
/// The beam and underline carets are 2 points thick (`beamWidth`, `ulHeight`).
const CARET_BAR: f64 = 2.0;
/// Git added and modified bars are 3 points wide, a deleted bar 2 points tall (`renderGutterSign`).
const GIT_BAR: f64 = 3.0;
const GIT_DELETED_BAR: f64 = 2.0;
/// The Minga chip: at least 44 points wide and at most 16 tall (`CoreTextMetalRenderer+Passes.swift`, `minChipWidth`, `chipHeight`).
const MINGA_CHIP_MIN_WIDTH: f64 = 44.0;
const MINGA_CHIP_MAX_HEIGHT: f64 = 16.0;
/// Line annotations: the gap after a row's text, the gap between two, and a pill's padding and corner radius (`WindowContentRenderer.swift`, `annotationGap`, `annotationSpacing`, `pillHPad`, `pillCornerRadius`).
const ANNOTATION_GAP: f64 = 12.0;
const ANNOTATION_SPACING: f64 = 4.0;
const PILL_PAD: f64 = 5.0;
const PILL_RADIUS: f64 = 4.0;
/// Rows kept in each cache beyond those on screen.
const ROW_CACHE_CAPACITY: usize = 4096;
const GUTTER_CACHE_CAPACITY: usize = 1024;

type GridCallback = Box<dyn Fn(GridSize)>;
type WidthCallback = Box<dyn Fn(f64)>;
type PointerCallback = Box<dyn Fn(&PointerEvent)>;
type CaretCallback = Box<dyn Fn(Option<gdk::Rectangle>)>;
type InlineObjectCallback = Box<dyn Fn(&InlineObjectEvent)>;

/// Minimum pointer travel before a left press on an image capsule becomes a move drag (`Spacing.xs`).
const CAPSULE_DRAG_THRESHOLD: f64 = 4.0;

/// Hover state over an inline object capsule.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct HoveredCapsule {
    pub row: usize,
    pub object_id: u32,
    pub kind: CapsuleKind,
    pub on_remove: bool,
}

/// Presented geometry of one drawn inline object capsule, in widget coordinates.
#[derive(Clone, Debug)]
pub struct PresentedCapsule {
    pub row: usize,
    pub object_id: u32,
    pub kind: CapsuleKind,
    pub start_col: u16,
    pub end_col: u16,
    pub bounds: graphene::Rect,
    pub icon_bounds: graphene::Rect,
    pub label: String,
    pub accessibility_label: String,
}

/// Pointer interactions on an inline image capsule (`EditorNSView+InlineObjects.swift`).
#[derive(Clone, Debug, PartialEq)]
pub enum InlineObjectEvent {
    Open { object_id: u32 },
    Remove { object_id: u32 },
    Menu { object_id: u32 },
    Move { object_id: u32, cell: PointerCell },
    HoverChanged(Option<HoveredCapsule>),
}

#[derive(Clone, Copy, Debug)]
struct CapsulePress {
    object_id: u32,
    kind: CapsuleKind,
    on_remove: bool,
    dragging: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum CapsuleRelease {
    Move,
    Remove,
    Open,
}

impl CapsulePress {
    fn advance_drag(&mut self, dx: f64, dy: f64) -> bool {
        if self.kind != CapsuleKind::Image {
            return false;
        }
        if !self.dragging && dx.hypot(dy) >= CAPSULE_DRAG_THRESHOLD {
            self.dragging = true;
        }
        self.dragging
    }

    fn release_action(self) -> Option<CapsuleRelease> {
        if self.dragging && self.kind == CapsuleKind::Image {
            Some(CapsuleRelease::Move)
        } else if self.on_remove {
            Some(CapsuleRelease::Remove)
        } else if self.kind == CapsuleKind::Image {
            Some(CapsuleRelease::Open)
        } else {
            None
        }
    }
}

/// What the widget drew last, in the coordinates input uses.
#[derive(Clone, Debug, Default)]
struct Presented {
    first: usize,
    last: usize,
    text_x: f64,
    top_px: f64,
    scroll_left: u16,
    metrics: Option<CellMetrics>,
    chip: Option<(graphene::Rect, String)>,
    /// Inline object capsules drawn in the last frame, in widget coordinates, for hover, click, drag, and popover anchoring.
    capsules: Vec<PresentedCapsule>,
    /// The caret's row and the column it was drawn at, after the end-of-row clamp.
    caret: Option<(usize, u16)>,
    /// Whether this frame was laid out proportionally rather than on a fixed cell grid.
    proportional: bool,
    /// Row-local shaped maps for the drawn proportional rows (`(row_index, shaped)`). Empty for monospaced rows.
    row_maps: Vec<(usize, Rc<ShapedRow>)>,
}

impl Presented {
    fn shaped_row(&self, row: usize) -> Option<&ShapedRow> {
        self.row_maps
            .binary_search_by_key(&row, |&(r, _)| r)
            .ok()
            .map(|idx| self.row_maps[idx].1.as_ref())
    }

    fn x_at_col(&self, row: usize, col: u32, cell_w: f64) -> f64 {
        if self.proportional
            && let Some(shaped) = self.shaped_row(row)
        {
            shaped.x_at_col(col, cell_w)
        } else {
            f64::from(col) * cell_w
        }
    }

    fn insertion_x_at_col(&self, row: usize, col: u32, cell_w: f64) -> f64 {
        if self.proportional
            && let Some(shaped) = self.shaped_row(row)
        {
            shaped.insertion_x_at_col(col, cell_w)
        } else {
            f64::from(col) * cell_w
        }
    }
}

type AccessibleChildSig = (u32, u8, String, i32, i32, i32, i32);

pub(super) struct State {
    source: Rc<dyn EditorSource>,
    theme: EditorTheme,
    font: FontSpec,
    proportional: bool,
    last_width: i32,
    metrics: Option<CellMetrics>,
    scale: i32,
    shaped: RowCache<Rc<ShapedRow>>,
    nodes: RowCache<Option<gsk::RenderNode>>,
    gutter_nodes: RowCache<Option<gsk::RenderNode>>,
    local_offset: f64,
    motion: CaretMotion,
    blink: Blink,
    blink_enabled: bool,
    blink_timer: Option<glib::SourceId>,
    caret_seen: Option<(usize, u16)>,
    glide_generation: u64,
    gliding_tick: Option<gtk::TickCallbackId>,
    /// The caret cell the last draw reported to the caret callbacks, in widget coordinates.
    caret_rect: Option<gdk::Rectangle>,
    /// The input method's preedit, drawn over the text at the caret.
    preedit: Option<Preedit>,
    /// The press whose release the BEAM is still owed.
    releases: ReleaseLedger,
    /// The inline image icon, looked up once per font size and scale.
    icon: Option<gtk::IconPaintable>,
    /// The collapsed paste icon, looked up once per font size and scale.
    paste_icon: Option<gtk::IconPaintable>,
    /// The locked file-mention icon, looked up once per font size and scale.
    file_icon: Option<gtk::IconPaintable>,
    /// The inline object capsule currently under the pointer.
    hovered_capsule: Option<HoveredCapsule>,
    /// Whether `set_link_cursor` (`Effect::LinkCursor`) wants the pointing-hand cursor.
    link_cursor: bool,
    /// Last pointer position observed inside this widget (`connect_motion`), for re-evaluating hover on modifier changes.
    last_pointer: Option<(f64, f64)>,
    /// Last `(cell, hover_modifiers)` emitted as `PointerEvent::Motion`, to avoid flooding duplicate hover intents.
    last_motion_sent: Option<(PointerCell, gdk::ModifierType)>,
    /// Active left-button press on an image capsule (click vs drag-to-move).
    capsule_press: Option<CapsulePress>,
    /// Fade-in animation state for newly attached inline image capsules (160 ms).
    inline_fade: InlineObjectFade,
    fade_tick: Option<gtk::TickCallbackId>,
    /// Current presentation identity for fade-in continuity.
    presentation_id: Option<u64>,
    /// Shared asset cache and window id for inline image thumbnails and decoded dimensions.
    asset_cache: Option<(u16, AssetCache, u64)>,
    /// Active drop / move landing caret `(x, y, height)` in widget coordinates.
    drop_caret: Option<(f64, f64, f64)>,
    /// Lightweight accessible child widgets exposing each inline object capsule to Orca.
    accessible_children: Vec<(u32, gtk::Widget)>,
    accessible_children_sig: Vec<AccessibleChildSig>,
    grid: Option<GridSize>,
    presented: Presented,
    accessible: AccessibleModel,
    /// Counts the sources the widget has been given, so the accessible text is rebuilt for each new frame.
    source_generation: u64,
    accessible_key: Option<(u64, usize, usize)>,
}

impl Default for State {
    fn default() -> State {
        let roles = style::RoleColors::default();
        State {
            source: Rc::new(EmptySource),
            theme: EditorTheme::from_roles(&roles),
            font: FontSpec::default(),
            proportional: false,
            last_width: 0,
            metrics: None,
            scale: 1,
            shaped: RowCache::new(ROW_CACHE_CAPACITY),
            nodes: RowCache::new(ROW_CACHE_CAPACITY),
            gutter_nodes: RowCache::new(GUTTER_CACHE_CAPACITY),
            local_offset: 0.0,
            motion: CaretMotion::new(),
            blink: Blink::default(),
            blink_enabled: true,
            blink_timer: None,
            caret_seen: None,
            glide_generation: 0,
            gliding_tick: None,
            caret_rect: None,
            preedit: None,
            releases: ReleaseLedger::default(),
            icon: None,
            paste_icon: None,
            file_icon: None,
            hovered_capsule: None,
            link_cursor: false,
            last_pointer: None,
            last_motion_sent: None,
            capsule_press: None,
            inline_fade: InlineObjectFade::new(),
            fade_tick: None,
            presentation_id: None,
            asset_cache: None,
            drop_caret: None,
            accessible_children: Vec::new(),
            accessible_children_sig: Vec::new(),
            grid: None,
            presented: Presented::default(),
            accessible: AccessibleModel::default(),
            source_generation: 0,
            accessible_key: None,
        }
    }
}

mod imp {
    use super::*;

    #[derive(Default)]
    pub struct EditorView {
        pub(super) state: RefCell<State>,
        pub(super) grid_callbacks: RefCell<Vec<GridCallback>>,
        pub(super) width_callbacks: RefCell<Vec<WidthCallback>>,
        pub(super) pointer_callbacks: RefCell<Vec<PointerCallback>>,
        pub(super) inline_object_callbacks: RefCell<Vec<InlineObjectCallback>>,
        pub(super) drawn_callback: RefCell<Option<Box<dyn Fn()>>>,
        pub(super) caret_callbacks: RefCell<Vec<CaretCallback>>,
        pub(super) reduce_motion_handler: RefCell<Option<glib::SignalHandlerId>>,
    }

    #[glib::object_subclass]
    impl ObjectSubclass for EditorView {
        const NAME: &'static str = "MingaEditorView";
        type Type = super::EditorView;
        type ParentType = gtk::Widget;
        type Interfaces = (gtk::AccessibleText,);

        fn class_init(klass: &mut Self::Class) {
            klass.set_css_name("minga-editor");
            klass.set_accessible_role(gtk::AccessibleRole::TextBox);
        }
    }

    impl ObjectImpl for EditorView {
        fn constructed(&self) {
            self.parent_constructed();
            let obj = self.obj();
            obj.set_focusable(true);
            obj.set_hexpand(true);
            obj.set_vexpand(true);
            obj.set_overflow(gtk::Overflow::Hidden);
            obj.update_property(&[gtk::accessible::Property::MultiLine(true)]);
            obj.install_input();
            obj.connect_scale_factor_notify(|view| view.font_changed());
            let weak = obj.downgrade();
            let handler = style::watch_reduce_motion(move |reduced| {
                if let Some(view) = weak.upgrade() {
                    view.reduce_motion_changed(reduced);
                }
            });
            self.reduce_motion_handler.replace(handler);
            obj.state_mut()
                .motion
                .set_reduce_motion(style::reduce_motion());
        }

        fn dispose(&self) {
            if let (Some(handler), Some(settings)) =
                (self.reduce_motion_handler.take(), gtk::Settings::default())
            {
                settings.disconnect(handler);
            }
            let mut state = self.state.borrow_mut();
            if let Some(timer) = state.blink_timer.take() {
                timer.remove();
            }
            if let Some(tick) = state.gliding_tick.take() {
                tick.remove();
            }
            if let Some(tick) = state.fade_tick.take() {
                tick.remove();
            }
            if let Some((_, cache, listener_id)) = state.asset_cache.take() {
                cache.disconnect_changed(listener_id);
            }
            for (_, child) in state.accessible_children.drain(..) {
                child.unparent();
            }
            state.accessible_children_sig.clear();
        }
    }

    impl WidgetImpl for EditorView {
        fn snapshot(&self, snapshot: &gtk::Snapshot) {
            self.obj().draw(snapshot);
        }

        fn size_allocate(&self, width: i32, height: i32, baseline: i32) {
            self.parent_size_allocate(width, height, baseline);
            let obj = self.obj();
            obj.report_grid();
            obj.report_width();
            obj.allocate_accessible_children();
        }

        fn state_flags_changed(&self, previous: &gtk::StateFlags) {
            self.parent_state_flags_changed(previous);
            let obj = self.obj();
            let was = previous.contains(gtk::StateFlags::BACKDROP)
                || !previous.contains(gtk::StateFlags::FOCUSED);
            let now = !obj.takes_keys();
            if was != now {
                if now {
                    obj.stop_blink();
                } else {
                    obj.restart_blink();
                }
                obj.queue_draw();
            }
        }

        fn realize(&self) {
            self.parent_realize();
            self.obj().font_changed();
        }
    }

    impl AccessibleTextImpl for EditorView {
        fn contents(&self, start: u32, end: u32) -> Option<glib::Bytes> {
            let state = self.state.borrow();
            Some(glib::Bytes::from(
                state.accessible.contents(start, end).as_bytes(),
            ))
        }

        fn contents_at(
            &self,
            offset: u32,
            granularity: gtk::AccessibleTextGranularity,
        ) -> Option<(u32, u32, glib::Bytes)> {
            let state = self.state.borrow();
            let (start, end) = state.accessible.contents_at(offset, granularity);
            Some((
                start,
                end,
                glib::Bytes::from(state.accessible.contents(start, end).as_bytes()),
            ))
        }

        fn caret_position(&self) -> u32 {
            self.state.borrow().accessible.caret
        }

        fn selection(&self) -> Vec<gtk::AccessibleTextRange> {
            self.state
                .borrow()
                .accessible
                .selections
                .iter()
                .map(|&(s, e)| {
                    let (s, e) = ordered(s, e);
                    gtk::AccessibleTextRange::new(s as usize, (e - s) as usize)
                })
                .collect()
        }

        fn attributes(
            &self,
            _offset: u32,
        ) -> Vec<(gtk::AccessibleTextRange, glib::GString, glib::GString)> {
            Vec::new()
        }

        fn default_attributes(&self) -> Vec<(glib::GString, glib::GString)> {
            Vec::new()
        }
    }
}

glib::wrapper! {
    /// The editor surface: a window's rows, gutter, caret, selection and guides, drawn in one widget.
    pub struct EditorView(ObjectSubclass<imp::EditorView>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::AccessibleText, gtk::Buildable, gtk::ConstraintTarget;
}

impl Default for EditorView {
    fn default() -> EditorView {
        EditorView::new()
    }
}

fn now_seconds() -> f64 {
    glib::monotonic_time() as f64 / 1e6
}

impl EditorView {
    pub fn new() -> EditorView {
        glib::Object::new()
    }

    pub(super) fn state_mut(&self) -> std::cell::RefMut<'_, State> {
        self.imp().state.borrow_mut()
    }

    fn state(&self) -> std::cell::Ref<'_, State> {
        self.imp().state.borrow()
    }

    /// Whether this widget is where keys go: its window is focused and it has the keyboard focus.
    fn takes_keys(&self) -> bool {
        let flags = self.state_flags();
        !flags.contains(gtk::StateFlags::BACKDROP) && flags.contains(gtk::StateFlags::FOCUSED)
    }

    /// Whether the window has lost focus, which turns the caret hollow and rests the content.
    fn window_lost_focus(&self) -> bool {
        self.state_flags().contains(gtk::StateFlags::BACKDROP)
    }

    /// Presents a new committed frame. The widget reads it on every draw until the next one, and redraws only the rows whose identity changed.
    pub fn set_source(&self, source: Rc<dyn EditorSource>) {
        #[cfg(feature = "visible-response")]
        crate::response::source(&source);
        let caret = source.caret().map(|c| (c.row, c.col));
        let moved = {
            let mut state = self.state_mut();
            let moved = caret.is_some() && caret != state.caret_seen;
            state.caret_seen = caret;
            state.source = source;
            state.source_generation += 1;
            moved
        };
        if moved {
            self.restart_blink();
        }
        self.report_grid();
        self.queue_draw();
        #[cfg(feature = "visible-response")]
        crate::response::queued("source");
    }

    /// Recolours the widget. Shaped text is kept; only the cheap render nodes are rebuilt.
    pub fn set_theme(&self, theme: EditorTheme) {
        {
            let mut state = self.state_mut();
            if state.theme == theme {
                return;
            }
            state.theme = theme;
            state.nodes.clear();
            state.gutter_nodes.clear();
        }
        self.queue_draw();
    }

    /// Sets the font and line spacing (`set_font`, `gui_line_spacing`). The grid is measured again and reported if it changed.
    pub fn set_font(&self, font: FontSpec) {
        {
            let mut state = self.state_mut();
            if state.font == font {
                return;
            }
            state.font = font;
        }
        self.font_changed();
    }

    /// Enables or disables proportional layout (natural Pango advances for shaping, selection, caret, and hit-testing) while keeping the code editor on its fixed cell grid when false.
    pub fn set_proportional(&self, proportional: bool) {
        {
            let mut state = self.state_mut();
            if state.proportional == proportional {
                return;
            }
            state.proportional = proportional;
            state.shaped.clear();
            state.nodes.clear();
            state.gutter_nodes.clear();
        }
        self.queue_draw();
    }

    /// Whether this view uses proportional glyph positioning instead of a fixed cell grid.
    pub fn is_proportional(&self) -> bool {
        self.state().proportional
    }

    /// The BEAM's `gui_cursor_animation` setting.
    pub fn set_caret_animation(&self, enabled: bool) {
        self.state_mut().motion.set_config_enabled(enabled);
        self.queue_draw();
    }

    /// Minga's own setting for blinking the caret.
    pub fn set_caret_blink(&self, enabled: bool) {
        self.state_mut().blink_enabled = enabled;
        if enabled {
            self.restart_blink();
        } else {
            self.stop_blink();
        }
    }

    /// Updates whether the BEAM's `set_link_cursor` wants the pointing-hand cursor on this view.
    pub fn set_link_cursor(&self, active: bool) {
        let changed = {
            let mut state = self.state_mut();
            if state.link_cursor == active {
                false
            } else {
                state.link_cursor = active;
                true
            }
        };
        if changed {
            self.sync_pointer_cursor();
        }
    }

    /// Returns whether `Effect::LinkCursor` is active on this view.
    pub fn link_cursor(&self) -> bool {
        self.state().link_cursor
    }

    fn sync_pointer_cursor(&self) {
        let wants_hand = {
            let state = self.state();
            state.link_cursor
                || state.hovered_capsule.is_some_and(|h| {
                    h.kind == CapsuleKind::Image || (h.kind == CapsuleKind::File && h.on_remove)
                })
        };
        if wants_hand {
            let cursor = gdk::Cursor::from_name("pointer", None);
            self.set_cursor(cursor.as_ref());
        } else {
            self.set_cursor(None);
        }
    }

    /// Moves the presented rows by `offset` logical pixels from the BEAM's committed top, as a local scroll does before the BEAM catches up. It changes only where rows are drawn: the source, and so what the BEAM said is visible, is untouched.
    pub fn set_local_offset(&self, offset: f64) {
        let mut state = self.state_mut();
        if state.local_offset != offset {
            state.local_offset = offset;
            drop(state);
            self.queue_draw();
            #[cfg(feature = "visible-response")]
            crate::response::queued("offset");
        }
    }

    pub fn local_offset(&self) -> f64 {
        self.state().local_offset
    }

    /// The cell grid, once the widget has measured its font.
    pub fn cell_metrics(&self) -> Option<CellMetrics> {
        self.state().metrics
    }

    /// The grid that fits the widget, as last reported.
    pub fn grid_size(&self) -> Option<GridSize> {
        self.state().grid
    }

    /// Calls `callback` whenever the rows and columns that fit the widget change (ADR-0001: the frontend owns row fit).
    pub fn connect_grid_size(&self, callback: impl Fn(GridSize) + 'static) {
        self.imp()
            .grid_callbacks
            .borrow_mut()
            .push(Box::new(callback));
    }

    /// Calls `callback` whenever the widget's allocated pixel width changes (even when integer grid columns do not).
    pub fn connect_width_changed(&self, callback: impl Fn(f64) + 'static) {
        self.imp()
            .width_callbacks
            .borrow_mut()
            .push(Box::new(callback));
    }

    /// Calls `callback` with every click, drag and scroll, as rows and columns.
    pub fn connect_pointer(&self, callback: impl Fn(&PointerEvent) + 'static) {
        self.imp()
            .pointer_callbacks
            .borrow_mut()
            .push(Box::new(callback));
    }

    /// Calls `callback` on inline image capsule hover, click (open/remove), right-click (menu), and drag move.
    pub fn connect_inline_object(&self, callback: impl Fn(&InlineObjectEvent) + 'static) {
        self.imp()
            .inline_object_callbacks
            .borrow_mut()
            .push(Box::new(callback));
    }

    /// Binds a shared [`AssetCache`] and window id so image capsules draw decoded thumbnails and report pixel dimensions to Orca.
    pub fn set_asset_cache(&self, window_id: u16, cache: AssetCache) {
        let weak = self.downgrade();
        let listener_id = cache.connect_changed(move |_| {
            if let Some(view) = weak.upgrade() {
                view.queue_draw();
            }
        });
        let old = self
            .state_mut()
            .asset_cache
            .replace((window_id, cache, listener_id));
        if let Some((_, old_cache, old_id)) = old {
            old_cache.disconnect_changed(old_id);
        }
        self.queue_draw();
    }

    /// Records the window's active text presentation id so newly attached image capsules fade in only within the same presentation.
    pub fn set_presentation_id(&self, presentation_id: Option<u64>) {
        self.state_mut().presentation_id = presentation_id;
    }

    /// Returns the drawn bounds (in widget coordinates) for the inline object `object_id`, if currently presented.
    pub fn capsule_bounds(&self, object_id: u32) -> Option<gdk::Rectangle> {
        let state = self.state();
        let cap = state
            .presented
            .capsules
            .iter()
            .find(|c| c.object_id == object_id)?;
        Some(gdk::Rectangle::new(
            cap.bounds.x().round() as i32,
            cap.bounds.y().round() as i32,
            cap.bounds.width().ceil().max(1.0) as i32,
            cap.bounds.height().ceil().max(1.0) as i32,
        ))
    }

    /// Returns the drawn inline object capsules from the last frame.
    pub fn presented_capsules(&self) -> Vec<PresentedCapsule> {
        self.state().presented.capsules.clone()
    }

    /// Returns the current spoken accessibility descriptions of presented inline object capsules.
    pub fn inline_object_accessibility(&self) -> Vec<InlineObjectAccessible> {
        self.state().accessible.inline_objects.clone()
    }

    /// Sets a synthetic hover state on an inline object capsule (used by visual captures and unit tests).
    pub fn set_hovered_capsule(&self, hover: Option<HoveredCapsule>) {
        let changed = {
            let mut state = self.state_mut();
            if state.hovered_capsule == hover {
                false
            } else {
                state.hovered_capsule = hover;
                true
            }
        };
        if changed {
            self.sync_pointer_cursor();
            self.emit_inline_object(&InlineObjectEvent::HoverChanged(hover));
            self.queue_draw();
        }
    }

    /// Draws the live 2 pt focus-role drop landing caret at `(x, y)` snapped to character boundaries and inline object edges, and returns the snapped text cell.
    pub fn set_drop_caret_at_point(&self, x: f64, y: f64) -> Option<PointerCell> {
        let (cell, caret) = self.snapped_cell_at(x, y);
        let changed = {
            let mut state = self.state_mut();
            if state.drop_caret == caret {
                false
            } else {
                state.drop_caret = caret;
                true
            }
        };
        if changed {
            self.queue_draw();
        }
        Some(cell)
    }

    /// Draws a static 2 pt focus-role drop landing caret at the presented `(row, display_col)` cell (for drags over the transcript, independent of input focus).
    pub fn set_drop_caret_at_cell(&self, row: usize, col: u32) {
        let caret = {
            let state = self.state();
            let metrics = state.presented.metrics.or(state.metrics);
            metrics.map(|m| {
                let origin_x =
                    state.presented.text_x - f64::from(state.presented.scroll_left) * m.cell_w;
                let x = origin_x + state.presented.insertion_x_at_col(row, col, m.cell_w);
                let y = row as f64 * m.pitch - state.presented.top_px;
                (x, y, m.pitch)
            })
        };
        let changed = {
            let mut state = self.state_mut();
            if state.drop_caret == caret {
                false
            } else {
                state.drop_caret = caret;
                true
            }
        };
        if changed {
            self.queue_draw();
        }
    }

    /// Clears any visible drop or move landing caret.
    pub fn clear_drop_caret(&self) {
        let changed = self.state_mut().drop_caret.take().is_some();
        if changed {
            self.queue_draw();
        }
    }

    /// Returns the active drop landing caret rectangle `(x, y, height)` if one is currently shown.
    pub fn drop_caret_rect(&self) -> Option<(f64, f64, f64)> {
        self.state().drop_caret
    }

    /// Clears any in-flight inline image capsule press and any drag-move drop caret it owned.
    pub fn cancel_capsule_press(&self) {
        let had_drag = {
            let mut state = self.state_mut();
            state.capsule_press.take().is_some_and(|p| p.dragging)
        };
        if had_drag {
            self.clear_drop_caret();
        }
    }

    /// Clears transient inline capsule press, hover, and drop-caret state (for example on BEAM reconnect).
    pub fn reset_inline_interaction(&self) {
        let (cleared_hover, needs_draw) = {
            let mut state = self.state_mut();
            let had_press = state.capsule_press.take().is_some();
            let had_caret = state.drop_caret.take().is_some();
            let had_hover = state.hovered_capsule.take().is_some();
            (had_hover, had_press || had_caret || had_hover)
        };
        if cleared_hover {
            self.sync_pointer_cursor();
            self.emit_inline_object(&InlineObjectEvent::HoverChanged(None));
        }
        if needs_draw {
            self.queue_draw();
        }
    }

    /// Returns true while a primary-button press on an inline image capsule is in flight.
    #[doc(hidden)]
    pub fn has_capsule_press(&self) -> bool {
        self.state().capsule_press.is_some()
    }

    /// Drives the pointer-press handler directly (used by headless Xvfb interaction tests).
    #[doc(hidden)]
    pub fn dispatch_pointer_press(
        &self,
        button: u32,
        n_press: i32,
        x: f64,
        y: f64,
        modifiers: gdk::ModifierType,
    ) {
        self.handle_pointer_press(button, n_press, x, y, modifiers);
    }

    /// Drives the pointer-release handler directly (used by headless Xvfb interaction tests).
    #[doc(hidden)]
    pub fn dispatch_pointer_release(
        &self,
        button: u32,
        x: f64,
        y: f64,
        modifiers: gdk::ModifierType,
    ) {
        self.handle_pointer_release(button, x, y, modifiers);
    }

    /// Drives the capsule drag-update handler directly (used by headless Xvfb interaction tests).
    #[doc(hidden)]
    pub fn dispatch_capsule_drag(&self, dx: f64, dy: f64, px: f64, py: f64) -> bool {
        self.update_capsule_drag(dx, dy, px, py)
    }

    /// Snaps `(x, y)` to the nearest character boundary or nearer edge of any inline object capsule on that row.
    pub fn snapped_cell_at(&self, x: f64, y: f64) -> (PointerCell, Option<(f64, f64, f64)>) {
        let state = self.state();
        let presented = &state.presented;
        let Some(metrics) = presented.metrics.or(state.metrics) else {
            return (
                PointerCell {
                    row: 0,
                    col: 0,
                    area: PointerArea::Text,
                },
                None,
            );
        };
        let row_count = state.source.row_count();
        let max_row = row_count.saturating_sub(1);
        let row = (((y + presented.top_px) / metrics.pitch).floor().max(0.0) as usize).min(max_row);
        let origin_x = presented.text_x - f64::from(presented.scroll_left) * metrics.cell_w;
        let row_y = row as f64 * metrics.pitch - presented.top_px;

        // If horizontally over any capsule on this row, snap to its nearer edge (start_col or end_col).
        if let Some(cap) = presented.capsules.iter().find(|c| {
            c.row == row
                && x >= f64::from(c.bounds.x())
                && x < f64::from(c.bounds.x() + c.bounds.width())
        }) {
            let mid = f64::from(cap.bounds.x()) + f64::from(cap.bounds.width()) * 0.5;
            let col = if presented.proportional
                && let Some(shaped) = presented.shaped_row(row)
            {
                shaped.snap_col_at_x(x - origin_x, metrics.cell_w)
            } else if x < mid {
                u32::from(cap.start_col)
            } else {
                u32::from(cap.end_col)
            };
            let caret_x = origin_x + presented.insertion_x_at_col(row, col, metrics.cell_w);
            return (
                PointerCell {
                    row,
                    col,
                    area: PointerArea::Text,
                },
                Some((caret_x, row_y, metrics.pitch)),
            );
        }

        if presented.proportional
            && let Some(shaped) = presented.shaped_row(row)
        {
            let col = shaped.snap_col_at_x(x - origin_x, metrics.cell_w);
            let caret_x = origin_x + shaped.insertion_x_at_col(col, metrics.cell_w);
            return (
                PointerCell {
                    row,
                    col,
                    area: PointerArea::Text,
                },
                Some((caret_x, row_y, metrics.pitch)),
            );
        }

        let col_f = (x - origin_x) / metrics.cell_w;
        let col = if let Some(row_data) = state.source.row(row) {
            snap_col_to_grapheme_boundary(&RowColumns::new(row_data.text.as_ref()), col_f)
        } else {
            let row_width = state
                .source
                .row_identity(row)
                .and_then(|id| {
                    state
                        .shaped
                        .peek(&row_key(state.source.content_epoch(), id))
                        .map(|s| s.width_cols)
                })
                .unwrap_or(u32::MAX);
            (col_f.round().max(0.0) as u32).min(row_width)
        };
        let caret_x = origin_x + f64::from(col) * metrics.cell_w;
        (
            PointerCell {
                row,
                col,
                area: PointerArea::Text,
            },
            Some((caret_x, row_y, metrics.pitch)),
        )
    }

    fn allocate_accessible_children(&self) {
        let allocations: Vec<(gtk::Widget, gtk::Allocation)> = {
            let state = self.state();
            state
                .accessible_children
                .iter()
                .zip(state.accessible_children_sig.iter())
                .map(|((_, widget), &(_, _, _, x, y, w, h))| {
                    (
                        widget.clone(),
                        gtk::Allocation::new(x, y, w.max(1), h.max(1)),
                    )
                })
                .collect()
        };
        for (widget, alloc) in allocations {
            let _ = widget.measure(gtk::Orientation::Horizontal, -1);
            let _ = widget.measure(gtk::Orientation::Vertical, alloc.width());
            widget.size_allocate(&alloc, -1);
        }
    }

    fn sync_accessible_children(&self, specs: Vec<AccessibleChildSig>) {
        let same = self.state().accessible_children_sig == specs;
        if same {
            return;
        }
        let old_children: Vec<gtk::Widget> = {
            let mut state = self.state_mut();
            state.accessible_children_sig = specs.clone();
            state
                .accessible_children
                .drain(..)
                .map(|(_, w)| w)
                .collect()
        };
        for child in old_children {
            child.unparent();
        }
        let mut new_children = Vec::with_capacity(specs.len());
        for (object_id, kind, description, x, y, w, h) in &specs {
            let widget: gtk::Widget = if *kind == INLINE_OBJECT_IMAGE {
                let btn = gtk::Button::builder()
                    .can_target(false)
                    .focusable(false)
                    .opacity(0.0)
                    .build();
                btn.update_property(&[
                    gtk::accessible::Property::Label(description),
                    gtk::accessible::Property::Description("Open or remove attached image"),
                ]);
                let weak = self.downgrade();
                let oid = *object_id;
                btn.connect_clicked(move |_| {
                    if let Some(view) = weak.upgrade() {
                        view.emit_inline_object(&InlineObjectEvent::Open { object_id: oid });
                    }
                });
                btn.upcast()
            } else if *kind == INLINE_OBJECT_FILE {
                let btn = gtk::Button::builder()
                    .can_target(false)
                    .focusable(false)
                    .opacity(0.0)
                    .build();
                btn.update_property(&[
                    gtk::accessible::Property::Label(description),
                    gtk::accessible::Property::Description("Remove file mention"),
                ]);
                let weak = self.downgrade();
                let oid = *object_id;
                btn.connect_clicked(move |_| {
                    if let Some(view) = weak.upgrade() {
                        view.emit_inline_object(&InlineObjectEvent::Remove { object_id: oid });
                    }
                });
                btn.upcast()
            } else {
                let lbl = gtk::Label::builder()
                    .can_target(false)
                    .focusable(false)
                    .opacity(0.0)
                    .build();
                lbl.update_property(&[gtk::accessible::Property::Label(description)]);
                lbl.upcast()
            };
            widget.set_parent(self);
            let _ = widget.measure(gtk::Orientation::Horizontal, -1);
            let _ = widget.measure(gtk::Orientation::Vertical, (*w).max(1));
            widget.size_allocate(&gtk::Allocation::new(*x, *y, (*w).max(1), (*h).max(1)), -1);
            new_children.push((*object_id, widget));
        }
        self.state_mut().accessible_children = new_children;
    }

    /// Installs the pane's callback for publication of its drawn hit geometry.
    pub(crate) fn on_drawn(&self, callback: impl Fn() + 'static) {
        *self.imp().drawn_callback.borrow_mut() = Some(Box::new(callback));
    }

    /// Calls `callback` after a draw that moved the caret, with the caret's cell in widget coordinates, or `None` when no caret is drawn. The shell gives it to the input method, so its candidate window opens at the caret.
    pub fn connect_caret_moved(&self, callback: impl Fn(Option<gdk::Rectangle>) + 'static) {
        self.imp()
            .caret_callbacks
            .borrow_mut()
            .push(Box::new(callback));
    }

    /// Draws `preedit` at the caret until it is replaced or cleared. Presentation only: nothing reaches the BEAM until the input method commits.
    pub fn set_preedit(&self, preedit: Option<Preedit>) {
        let mut state = self.state_mut();
        if state.preedit != preedit {
            state.preedit = preedit;
            drop(state);
            self.queue_draw();
        }
    }

    /// The preedit the widget draws, if any.
    pub fn preedit(&self) -> Option<Preedit> {
        self.state().preedit.clone()
    }

    /// The caret cell the last draw placed, in widget coordinates.
    pub fn caret_rect(&self) -> Option<gdk::Rectangle> {
        self.state().caret_rect
    }

    /// How many row drawings and shapings the widget has built: `(nodes, shapes)`. A row whose identity and theme did not change is never built twice.
    pub fn build_counts(&self) -> (u64, u64) {
        let state = self.state();
        (state.nodes.builds(), state.shaped.builds())
    }

    /// The presented rows the last draw covered, `first..last`.
    pub fn presented_rows(&self) -> std::ops::Range<usize> {
        let state = self.state();
        state.presented.first..state.presented.last
    }

    /// The caret's presented row and the column it was drawn at, after a block caret past the end of its row is moved onto the last character.
    pub fn presented_caret(&self) -> Option<(usize, u16)> {
        self.state().presented.caret
    }

    /// The text the widget gives assistive technology, and the caret's character offset in it.
    pub fn accessible_text(&self) -> (String, u32) {
        let state = self.state();
        (state.accessible.text.clone(), state.accessible.caret)
    }

    fn font_changed(&self) {
        {
            let context = self.pango_context();
            let mut state = self.state_mut();
            state.metrics = Some(CellMetrics::measure(&context, &state.font));
            state.scale = self.scale_factor();
            state.icon = None;
            state.paste_icon = None;
            state.file_icon = None;
            state.shaped.clear();
            state.nodes.clear();
            state.gutter_nodes.clear();
        }
        self.report_grid();
        self.queue_draw();
    }

    fn reduce_motion_changed(&self, reduced: bool) {
        self.state_mut().motion.set_reduce_motion(reduced);
        if reduced {
            self.stop_blink();
        } else {
            self.restart_blink();
        }
        self.queue_draw();
    }

    /// Whether the caret may blink now: focused, Minga's setting on, Reduce Motion off, and the desktop's own caret blink on (`gtk-cursor-blink`, which plays the part of macOS's zero on-period).
    fn blinking_allowed(&self) -> bool {
        let desktop = gtk::Settings::default().is_none_or(|s| s.is_gtk_cursor_blink());
        self.state().blink_enabled && !style::reduce_motion() && desktop && self.takes_keys()
    }

    /// Shows the caret and starts a new blink cycle (`resetCursorBlink`).
    pub fn restart_blink(&self) {
        let allowed = self.blinking_allowed();
        {
            let mut state = self.state_mut();
            if let Some(timer) = state.blink_timer.take() {
                timer.remove();
            }
            state
                .blink
                .set_cycle_ms(gtk::Settings::default().map(|s| s.gtk_cursor_blink_time()));
            state.blink.restart(now_seconds(), allowed);
        }
        self.schedule_blink();
        self.queue_draw();
    }

    /// Stops blinking with the caret solid (`stopCursorBlink`).
    fn stop_blink(&self) {
        let mut state = self.state_mut();
        if let Some(timer) = state.blink_timer.take() {
            timer.remove();
        }
        state.blink.stop();
        drop(state);
        self.queue_draw();
    }

    fn schedule_blink(&self) {
        let Some(wait) = self.state().blink.until_next_change(now_seconds()) else {
            return;
        };
        let weak = self.downgrade();
        // A millisecond late, so the draw lands on the new phase.
        let delay = std::time::Duration::from_secs_f64(wait + 0.001);
        let timer = glib::timeout_add_local_once(delay, move || {
            if let Some(view) = weak.upgrade() {
                view.state_mut().blink_timer = None;
                view.queue_draw();
                view.schedule_blink();
            }
        });
        self.state_mut().blink_timer = Some(timer);
    }

    fn gutter_width(metrics: &CellMetrics, cells: u16) -> f64 {
        if cells == 0 {
            0.0
        } else {
            GUTTER_LEFT_MARGIN + f64::from(cells) * metrics.cell_w + GUTTER_RIGHT_GAP
        }
    }

    /// Reports the grid that fits the widget when it changed: `floor(height / row pitch)` rows and the columns left after the gutter's pixel margins, each at least 1 (`GridFit.swift`).
    fn report_grid(&self) {
        let grid = {
            let state = self.state();
            let Some(metrics) = state.metrics else {
                return;
            };
            let (width, height) = (f64::from(self.width()), f64::from(self.height()));
            if width <= 0.0 || height <= 0.0 {
                return;
            }
            let padding = if state.source.gutter_layout().cells() > 0 {
                GUTTER_LEFT_MARGIN + GUTTER_RIGHT_GAP
            } else {
                0.0
            };
            GridSize {
                rows: (height / metrics.pitch).floor().max(1.0) as u16,
                cols: ((width - padding) / metrics.cell_w).floor().max(1.0) as u16,
            }
        };
        if self.state().grid == Some(grid) {
            return;
        }
        self.state_mut().grid = Some(grid);
        for callback in self.imp().grid_callbacks.borrow().iter() {
            callback(grid);
        }
    }

    fn report_width(&self) {
        let width = self.width();
        if width <= 0 {
            return;
        }
        {
            let mut state = self.state_mut();
            if state.last_width == width {
                return;
            }
            state.last_width = width;
        }
        let width_f = f64::from(width);
        for callback in self.imp().width_callbacks.borrow().iter() {
            callback(width_f);
        }
    }

    fn install_input(&self) {
        let keys = gtk::EventControllerKey::new();
        let weak = self.downgrade();
        keys.connect_key_pressed(move |_, keyval, _, state| {
            if let Some(view) = weak.upgrade() {
                view.restart_blink();
                view.handle_modifier_key_event(keyval, state, true);
            }
            glib::Propagation::Proceed
        });
        let weak = self.downgrade();
        keys.connect_key_released(move |_, keyval, _, state| {
            if let Some(view) = weak.upgrade() {
                view.handle_modifier_key_event(keyval, state, false);
            }
        });
        self.add_controller(keys);

        let click = gtk::GestureClick::new();
        click.set_button(0);
        // Every button, so a middle or right drag past the double-click distance still reports its release; only the primary button drags a selection.
        let drag = gtk::GestureDrag::new();
        drag.set_button(0);

        let weak = self.downgrade();
        click.connect_pressed(move |gesture, n_press, x, y| {
            let Some(view) = weak.upgrade() else { return };
            view.handle_pointer_press(
                gesture.current_button(),
                n_press,
                x,
                y,
                gesture.current_event_state(),
            );
        });
        let weak = self.downgrade();
        click.connect_released(move |gesture, _, x, y| {
            if let Some(view) = weak.upgrade() {
                view.handle_pointer_release(
                    gesture.current_button(),
                    x,
                    y,
                    gesture.current_event_state(),
                );
            }
        });
        let weak = self.downgrade();
        let drag_for_click_cancel = drag.downgrade();
        click.connect_cancel(move |_, _| {
            if let Some(view) = weak.upgrade()
                && !drag_for_click_cancel
                    .upgrade()
                    .is_some_and(|d| d.is_active())
            {
                view.cancel_capsule_press();
            }
        });
        self.add_controller(click);

        let weak = self.downgrade();
        drag.connect_drag_update(move |gesture, dx, dy| {
            if gesture.current_button() != gdk::BUTTON_PRIMARY {
                return;
            }
            if let (Some(view), Some((x, y))) = (weak.upgrade(), gesture.start_point()) {
                let (px, py) = (x + dx, y + dy);
                if view.update_capsule_drag(dx, dy, px, py) {
                    return;
                }
                let (width, height) = (f64::from(view.width()), f64::from(view.height()));
                let edge = |at: f64, end: f64| {
                    if at < 0.0 {
                        -1
                    } else if at > end {
                        1
                    } else {
                        0
                    }
                };
                let (cx, cy) = view.clamp_point(px, py);
                let event = PointerEvent::Drag {
                    cell: view.text_cell_at(cx, cy),
                    modifiers: gesture.current_event_state(),
                    edge: (edge(px, width), edge(py, height)),
                };
                view.emit_pointer(&event);
            }
        });
        // A drag past the double-click distance may stop the click gesture, so its release comes from here too; `release` sends it once, whichever gesture ends first.
        let weak = self.downgrade();
        drag.connect_drag_end(move |gesture, dx, dy| {
            if let (Some(view), Some((x, y))) = (weak.upgrade(), gesture.start_point()) {
                let (px, py) = (x + dx, y + dy);
                view.handle_pointer_release(
                    gesture.current_button(),
                    px,
                    py,
                    gesture.current_event_state(),
                );
            }
        });
        let weak = self.downgrade();
        drag.connect_cancel(move |_, _| {
            if let Some(view) = weak.upgrade() {
                view.cancel_capsule_press();
            }
        });
        self.add_controller(drag);

        let scroll = gtk::EventControllerScroll::new(gtk::EventControllerScrollFlags::BOTH_AXES);
        let weak = self.downgrade();
        scroll.connect_scroll(move |controller, dx, dy| {
            if let Some(view) = weak.upgrade() {
                let event = PointerEvent::Scroll {
                    dx,
                    dy,
                    unit: controller.unit(),
                    pitch: view.cell_metrics().map_or(0.0, |m| m.pitch),
                    cell_w: view.cell_metrics().map_or(0.0, |m| m.cell_w),
                };
                view.emit_pointer(&event);
            }
            glib::Propagation::Stop
        });
        self.add_controller(scroll);

        let motion = gtk::EventControllerMotion::new();
        let weak = self.downgrade();
        motion.connect_motion(move |controller, x, y| {
            if let Some(view) = weak.upgrade() {
                view.update_capsule_hover(Some((x, y)));
                view.handle_pointer_motion(x, y, controller.current_event_state());
            }
        });
        let weak = self.downgrade();
        motion.connect_leave(move |_| {
            if let Some(view) = weak.upgrade() {
                view.update_capsule_hover(None);
                view.handle_pointer_leave();
            }
        });
        self.add_controller(motion);
    }

    fn handle_pointer_press(
        &self,
        button: u32,
        n_press: i32,
        x: f64,
        y: f64,
        modifiers: gdk::ModifierType,
    ) {
        self.grab_focus();
        self.restart_blink();

        if let Some(cap) = self.capsule_at(x, y) {
            if cap.kind == CapsuleKind::Image && button == gdk::BUTTON_SECONDARY {
                self.cancel_capsule_press();
                let earlier = self.state_mut().releases.press(None);
                if let Some(earlier) = earlier {
                    self.send_release(earlier, x, y, modifiers);
                }
                self.emit_inline_object(&InlineObjectEvent::Menu {
                    object_id: cap.object_id,
                });
                return;
            }
            if button == gdk::BUTTON_PRIMARY && !modifiers.contains(gdk::ModifierType::SHIFT_MASK) {
                let on_remove = cap
                    .icon_bounds
                    .contains_point(&graphene::Point::new(x as f32, y as f32));
                if cap.kind == CapsuleKind::Image || (cap.kind == CapsuleKind::File && on_remove) {
                    self.cancel_capsule_press();
                    let earlier = self.state_mut().releases.press(None);
                    if let Some(earlier) = earlier {
                        self.send_release(earlier, x, y, modifiers);
                    }
                    self.state_mut().capsule_press = Some(CapsulePress {
                        object_id: cap.object_id,
                        kind: cap.kind,
                        on_remove,
                        dragging: false,
                    });
                    return;
                }
            }
        }

        if button == gdk::BUTTON_PRIMARY {
            self.cancel_capsule_press();
        }

        let event = match self.chip_at(x, y) {
            Some(target) if button == gdk::BUTTON_PRIMARY => PointerEvent::MingaChip { target },
            _ => PointerEvent::Press {
                cell: self.cell_at(x, y),
                button,
                n_press: n_press as u32,
                modifiers,
            },
        };
        let owed = match &event {
            PointerEvent::Press { cell, .. } => Some(OwedRelease {
                button,
                on_text: cell.area == PointerArea::Text,
            }),
            _ => None,
        };
        let earlier = self.state_mut().releases.press(owed);
        if let Some(earlier) = earlier {
            self.send_release(earlier, x, y, modifiers);
        }
        self.emit_pointer(&event);
    }

    fn handle_pointer_release(&self, button: u32, x: f64, y: f64, modifiers: gdk::ModifierType) {
        if button == gdk::BUTTON_PRIMARY && self.finish_capsule_press(x, y) {
            return;
        }
        self.release(button, x, y, modifiers);
    }

    fn capsule_at(&self, x: f64, y: f64) -> Option<PresentedCapsule> {
        let state = self.state();
        let p = graphene::Point::new(x as f32, y as f32);
        state
            .presented
            .capsules
            .iter()
            .rev()
            .find(|c| c.bounds.contains_point(&p))
            .cloned()
    }

    fn update_capsule_drag(&self, dx: f64, dy: f64, px: f64, py: f64) -> bool {
        let dragging = {
            let mut state = self.state_mut();
            let Some(press) = state.capsule_press.as_mut() else {
                return false;
            };
            press.advance_drag(dx, dy)
        };
        if dragging {
            let inside = px >= 0.0
                && py >= 0.0
                && px <= f64::from(self.width())
                && py <= f64::from(self.height());
            if inside {
                let _ = self.set_drop_caret_at_point(px, py);
            } else {
                self.clear_drop_caret();
            }
        }
        true
    }

    fn finish_capsule_press(&self, px: f64, py: f64) -> bool {
        let Some(press) = self.state_mut().capsule_press.take() else {
            return false;
        };
        self.clear_drop_caret();
        match press.release_action() {
            Some(CapsuleRelease::Move) => {
                let inside = px >= 0.0
                    && py >= 0.0
                    && px <= f64::from(self.width())
                    && py <= f64::from(self.height());
                if inside {
                    let (cell, _) = self.snapped_cell_at(px, py);
                    self.emit_inline_object(&InlineObjectEvent::Move {
                        object_id: press.object_id,
                        cell,
                    });
                }
            }
            Some(CapsuleRelease::Remove) => {
                self.emit_inline_object(&InlineObjectEvent::Remove {
                    object_id: press.object_id,
                });
            }
            Some(CapsuleRelease::Open) => {
                self.emit_inline_object(&InlineObjectEvent::Open {
                    object_id: press.object_id,
                });
            }
            None => {}
        }
        true
    }

    fn update_capsule_hover(&self, point: Option<(f64, f64)>) {
        let next = point.and_then(|(x, y)| {
            let state = self.state();
            let p = graphene::Point::new(x as f32, y as f32);
            state
                .presented
                .capsules
                .iter()
                .rev()
                .find(|c| c.bounds.contains_point(&p))
                .map(|c| HoveredCapsule {
                    row: c.row,
                    object_id: c.object_id,
                    kind: c.kind,
                    on_remove: matches!(c.kind, CapsuleKind::Image | CapsuleKind::File)
                        && c.icon_bounds.contains_point(&p),
                })
        });
        let changed = {
            let mut state = self.state_mut();
            if state.hovered_capsule == next {
                false
            } else {
                state.hovered_capsule = next;
                true
            }
        };
        if changed {
            self.sync_pointer_cursor();
            self.emit_inline_object(&InlineObjectEvent::HoverChanged(next));
            self.queue_draw();
        }
    }

    fn hover_modifiers(state: gdk::ModifierType) -> gdk::ModifierType {
        state
            & (gdk::ModifierType::SHIFT_MASK
                | gdk::ModifierType::CONTROL_MASK
                | gdk::ModifierType::ALT_MASK
                | gdk::ModifierType::SUPER_MASK)
    }

    fn modifier_key_mask(keyval: gdk::Key) -> gdk::ModifierType {
        match keyval {
            gdk::Key::Control_L | gdk::Key::Control_R => gdk::ModifierType::CONTROL_MASK,
            gdk::Key::Super_L | gdk::Key::Super_R | gdk::Key::Meta_L | gdk::Key::Meta_R => {
                gdk::ModifierType::SUPER_MASK
            }
            gdk::Key::Shift_L | gdk::Key::Shift_R => gdk::ModifierType::SHIFT_MASK,
            gdk::Key::Alt_L | gdk::Key::Alt_R => gdk::ModifierType::ALT_MASK,
            _ => gdk::ModifierType::empty(),
        }
    }

    fn handle_pointer_motion(&self, x: f64, y: f64, modifiers: gdk::ModifierType) {
        self.state_mut().last_pointer = Some((x, y));
        let on_chrome = self.state().hovered_capsule.is_some() || self.chip_at(x, y).is_some();
        if on_chrome {
            if self.state_mut().last_motion_sent.take().is_some() {
                self.emit_pointer(&PointerEvent::Leave);
            }
            return;
        }
        let cell = self.cell_at(x, y);
        let mods = Self::hover_modifiers(modifiers);
        {
            let mut state = self.state_mut();
            if state.last_motion_sent == Some((cell, mods)) {
                return;
            }
            state.last_motion_sent = Some((cell, mods));
        }
        self.emit_pointer(&PointerEvent::Motion {
            cell,
            modifiers: mods,
        });
    }

    fn handle_pointer_leave(&self) {
        let should_emit = {
            let mut state = self.state_mut();
            state.last_pointer = None;
            state.last_motion_sent.take().is_some()
        };
        if should_emit {
            self.emit_pointer(&PointerEvent::Leave);
        }
    }

    /// Re-evaluates pointer hover at the last pointer position when a modifier key is pressed or released.
    pub fn handle_modifier_key_event(
        &self,
        keyval: gdk::Key,
        state: gdk::ModifierType,
        pressed: bool,
    ) {
        let mask = Self::modifier_key_mask(keyval);
        if mask.is_empty() {
            return;
        }
        let Some((x, y)) = self.state().last_pointer else {
            return;
        };
        let effective = if pressed { state | mask } else { state & !mask };
        self.handle_pointer_motion(x, y, effective);
    }

    fn emit_inline_object(&self, event: &InlineObjectEvent) {
        let count = self.imp().inline_object_callbacks.borrow().len();
        for index in 0..count {
            let callbacks = self.imp().inline_object_callbacks.borrow();
            if let Some(callback) = callbacks.get(index) {
                callback(event);
            }
        }
    }

    #[cfg(feature = "visible-response")]
    pub fn replay_pointer(&self, event: &PointerEvent) {
        self.emit_pointer(event);
    }

    fn emit_pointer(&self, event: &PointerEvent) {
        for callback in self.imp().pointer_callbacks.borrow().iter() {
            callback(event);
        }
    }

    /// A gesture reported `button`'s release: sends it if the press is still owed one (`ReleaseLedger`).
    fn release(&self, button: u32, x: f64, y: f64, modifiers: gdk::ModifierType) {
        let owed = self.state_mut().releases.release(button);
        if let Some(owed) = owed {
            self.send_release(owed, x, y, modifiers);
        }
    }

    fn send_release(&self, owed: OwedRelease, x: f64, y: f64, modifiers: gdk::ModifierType) {
        let (x, y) = self.clamp_point(x, y);
        let cell = if owed.on_text {
            self.text_cell_at(x, y)
        } else {
            self.cell_at(x, y)
        };
        self.emit_pointer(&PointerEvent::Release {
            cell,
            button: owed.button,
            modifiers,
        });
    }

    /// `(x, y)` moved inside the widget, as macOS clamps a pointer into the pane before it hit-tests.
    fn clamp_point(&self, x: f64, y: f64) -> (f64, f64) {
        let inside = |at: f64, end: i32| at.clamp(0.0, (f64::from(end) - 1.0).max(0.0));
        (inside(x, self.width()), inside(y, self.height()))
    }

    /// The text cell at `(x, y)`, with a point over the gutter taken as the first text column, for a gesture that started on text.
    fn text_cell_at(&self, x: f64, y: f64) -> PointerCell {
        let text_x = self.state().presented.text_x;
        self.cell_at(x.max(text_x), y)
    }

    /// The presented row and column under a point, through the local scroll offset, so input always names what the user sees.
    pub fn cell_at(&self, x: f64, y: f64) -> PointerCell {
        let state = self.state();
        let presented = &state.presented;
        let Some(metrics) = presented.metrics else {
            return PointerCell {
                row: 0,
                col: 0,
                area: PointerArea::Text,
            };
        };
        let row = ((y + presented.top_px) / metrics.pitch).floor().max(0.0) as usize;
        if x < presented.text_x {
            return PointerCell {
                row,
                col: 0,
                area: PointerArea::Gutter,
            };
        }
        if presented.proportional {
            let lookup_row = presented
                .shaped_row(row)
                .or_else(|| presented.row_maps.last().map(|(_, s)| s.as_ref()));
            let col = lookup_row.map_or(0, |shaped| {
                shaped.col_at_x(x - presented.text_x, metrics.cell_w)
            });
            return PointerCell {
                row,
                col,
                area: PointerArea::Text,
            };
        }
        let col = ((x - presented.text_x) / metrics.cell_w).floor().max(0.0) as u32
            + u32::from(presented.scroll_left);
        PointerCell {
            row,
            col,
            area: PointerArea::Text,
        }
    }

    fn chip_at(&self, x: f64, y: f64) -> Option<String> {
        let state = self.state();
        let (bounds, target) = state.presented.chip.as_ref()?;
        bounds
            .contains_point(&graphene::Point::new(x as f32, y as f32))
            .then(|| target.clone())
    }

    #[cfg(test)]
    pub(crate) fn draw_for_test(&self) {
        self.font_changed();
        self.allocate(640, 400, -1, None);
        self.draw(&gtk::Snapshot::new());
    }

    fn draw(&self, snapshot: &gtk::Snapshot) {
        let now = self
            .frame_clock()
            .map_or_else(now_seconds, |clock| clock.frame_time() as f64 / 1e6);
        let (width, height) = (f64::from(self.width()), f64::from(self.height()));
        let lost_focus = self.window_lost_focus();
        let context = self.pango_context();
        let mut guard = self.state_mut();
        let state = &mut *guard;
        let Some(metrics) = state.metrics else {
            return;
        };
        let source = Rc::clone(&state.source);
        let epoch = source.content_epoch();
        #[cfg(feature = "visible-response")]
        crate::response::snapshot(self, &source, state.local_offset, metrics.pitch);
        let theme = state.theme.clone();
        let font = state.font.clone();
        let proportional = state.proportional;
        let cw = metrics.cell_w;
        let pitch = metrics.pitch;
        let scale = f64::from(state.scale.max(1));
        let snap = |v: f64| (v * scale).round() / scale;

        snapshot.append_color(&rgba(theme.background), &rect(0.0, 0.0, width, height));

        let layout = source.gutter_layout();
        let gutter_w = Self::gutter_width(&metrics, layout.cells());
        let text_x = gutter_w;
        let scroll_left = if proportional {
            0
        } else {
            source.scroll_left()
        };
        let origin_x = text_x - f64::from(scroll_left) * cw;
        let top = source.top_row();
        let top_px = top as f64 * pitch + state.local_offset;
        let count = source.row_count();
        let first = ((top_px / pitch).floor().max(0.0) as usize).min(count);
        let last = (((top_px + height) / pitch).ceil().max(0.0) as usize).min(count);
        let row_y = |index: usize| index as f64 * pitch - top_px;

        state.shaped.begin_frame();
        state.nodes.begin_frame();
        state.gutter_nodes.begin_frame();

        if lost_focus {
            snapshot.push_opacity(BACKDROP_OPACITY);
        }

        // The cursor line rests with the window's focus (`Linux_FocusLost`).
        if let Some((row, bg)) = source.cursorline()
            && !lost_focus
            && (first..last).contains(&row)
        {
            snapshot.append_color(&rgba(bg), &rect(0.0, row_y(row), width, pitch));
        }

        // Text area: selection, caret block, rows, guides and underlines, clipped to the pane right of the gutter.
        snapshot.push_clip(&rect(text_x, 0.0, (width - text_x).max(0.0), height));
        if let Some(selection) = source.selection() {
            let start = selection.start_row.max(first);
            let end = selection.end_row.min(last.saturating_sub(1));
            for row in start..=end {
                if row >= last {
                    break;
                }
                // Block rows and the ends of a character selection stop at their columns; everything else runs to the pane's edges.
                let block = selection.kind == SelectionKind::Block;
                let char_end = |at: usize| selection.kind == SelectionKind::Char && row == at;
                if proportional
                    && (block || char_end(selection.start_row) || char_end(selection.end_row))
                {
                    let row_shaped = source.row_identity(row).map(|identity| {
                        state.shaped.get_or_build(row_key(epoch, identity), || {
                            let r = source.row(row).expect("a row the source just named");
                            Rc::new(shape_row_with_mode(&context, &font, &metrics, &r, true))
                        })
                    });
                    if let Some(shaped) = row_shaped {
                        let start_col = if block || char_end(selection.start_row) {
                            u32::from(selection.start_col)
                        } else {
                            0
                        };
                        let end_col = if block || char_end(selection.end_row) {
                            u32::from(selection.end_col)
                        } else {
                            shaped.width_cols
                        };
                        for (sx, sw) in shaped.x_ranges_for_cols(start_col, end_col, cw) {
                            let left = (origin_x + sx).max(text_x);
                            let right = (origin_x + sx + sw).min(width);
                            if right > left {
                                snapshot.append_color(
                                    &rgba(theme.selection),
                                    &rect(left, row_y(row), right - left, pitch),
                                );
                            }
                        }
                        if !block
                            && !char_end(selection.end_row)
                            && origin_x + shaped.width_px < width
                        {
                            let left = (origin_x + shaped.width_px).max(text_x);
                            snapshot.append_color(
                                &rgba(theme.selection),
                                &rect(left, row_y(row), width - left, pitch),
                            );
                        }
                        continue;
                    }
                }
                let left = if block || char_end(selection.start_row) {
                    (origin_x + f64::from(selection.start_col) * cw).max(text_x)
                } else {
                    text_x
                };
                let right = if block || char_end(selection.end_row) {
                    (origin_x + f64::from(selection.end_col) * cw).min(width)
                } else {
                    width
                };
                if right > left {
                    snapshot.append_color(
                        &rgba(theme.selection),
                        &rect(left, row_y(row), right - left, pitch),
                    );
                }
            }
        }

        // The caret: where the committed caret is, gliding there when it moved.
        let caret = source.caret().filter(|c| c.row < count);
        let mut resolved_caret = None;
        let mut resolved_caret_span: Option<(f64, f64)> = None;
        let mut block_cursor_fills_capsule = false;
        let target = caret.map(|c| {
            let mut col = c.col;
            let mut caret_local_x = f64::from(col) * cw;
            let mut caret_w = cw;
            // A block caret past the end of a row covers the last character, not the empty cell after it (`resolvedSemanticCursorCol`).
            // Shaped here, before the row pass, so a frame that moves the caret to a row not yet drawn still clamps it.
            // In proportional mode every caret shape needs the shaped row for its exact x offset and width.
            if (c.shape == CursorShape::Block || proportional)
                && let Some(identity) = source.row_identity(c.row)
            {
                let shaped = state.shaped.get_or_build(row_key(epoch, identity), || {
                    let row = source.row(c.row).expect("a row the source just named");
                    Rc::new(shape_row_with_mode(
                        &context,
                        &font,
                        &metrics,
                        &row,
                        proportional,
                    ))
                });
                if c.shape == CursorShape::Block {
                    let width_cols = shaped.width_cols;
                    if width_cols > 0 && u32::from(col) >= width_cols {
                        col = (width_cols - 1) as u16;
                    }
                    block_cursor_fills_capsule = shaped
                        .capsules
                        .iter()
                        .any(|cap| col >= cap.start_col && col < cap.end_col);
                }
                if proportional {
                    if c.shape == CursorShape::Beam {
                        caret_local_x = shaped.insertion_x_at_col(u32::from(col), cw);
                        caret_w = cw;
                    } else {
                        let (sx, sw) = shaped.caret_span_at_col(u32::from(col), cw);
                        caret_local_x = sx;
                        caret_w = sw;
                    }
                } else {
                    caret_local_x = f64::from(col) * cw;
                    caret_w = cw;
                }
            }
            resolved_caret = Some((c.row, col));
            resolved_caret_span = Some((caret_local_x, caret_w));
            let point = CaretPoint {
                x: caret_local_x,
                y: (c.row as f64 - top as f64) * pitch,
            };
            (point, u64::from(c.shape.to_wire()))
        });
        let caret_draw_w = resolved_caret_span.map_or(cw, |(_, w)| w);
        let presented_caret = state.motion.present(target, now, pitch);
        let glide = state.motion.generation();
        let new_glide = glide != state.glide_generation;
        state.glide_generation = glide;
        let blink_on = state.blink.visible(now);
        let caret_rect = presented_caret.zip(caret).map(|(p, c)| {
            let x = snap(origin_x + p.x);
            let y = snap(p.y - state.local_offset);
            (x, y, c.shape)
        });
        if let Some((x, y, CursorShape::Block)) = caret_rect
            && blink_on
            && !lost_focus
            && !block_cursor_fills_capsule
        {
            snapshot.append_color(
                &rgba(theme.caret),
                &rect(x, y, snap(caret_draw_w), snap(pitch)),
            );
        }

        let selection = source.selection();
        let hovered_capsule = state.hovered_capsule;
        let (capsule_y_off, capsule_h) = paint::capsule_vertical_bounds(&metrics);
        let mut presented_capsules = Vec::new();
        let mut row_maps: Vec<(usize, Rc<ShapedRow>)> = if proportional {
            Vec::with_capacity(last.saturating_sub(first))
        } else {
            Vec::new()
        };
        let mut image_object_ids = HashSet::new();
        for index in first..last {
            if let Some(identity) = source.row_identity(index) {
                let key = row_key(epoch, identity);
                let shaped = state.shaped.get_or_build(key, || {
                    let row = source.row(index).expect("a row the source just named");
                    Rc::new(shape_row_with_mode(
                        &context,
                        &font,
                        &metrics,
                        &row,
                        proportional,
                    ))
                });
                for cap in &shaped.capsules {
                    if matches!(cap.kind, CapsuleKind::Image | CapsuleKind::File) {
                        image_object_ids.insert(cap.object_id);
                    }
                }
            }
        }
        let fade_opacities = state.inline_fade.opacities(
            &image_object_ids,
            state.presentation_id,
            now,
            style::reduce_motion(),
        );
        let asset_cache = state
            .asset_cache
            .as_ref()
            .map(|(wid, cache, _)| (*wid, cache.clone()));
        snapshot.save();
        snapshot.translate(&graphene::Point::new(origin_x as f32, 0.0));
        for index in first..last {
            let Some(identity) = source.row_identity(index) else {
                continue;
            };
            let key = row_key(epoch, identity);
            let shaped = state.shaped.get_or_build(key, || {
                let row = source.row(index).expect("a row the source just named");
                Rc::new(shape_row_with_mode(
                    &context,
                    &font,
                    &metrics,
                    &row,
                    proportional,
                ))
            });
            if proportional {
                row_maps.push((index, Rc::clone(&shaped)));
            }
            let node = state.nodes.get_or_build(key, || {
                paint::row_node(&shaped, &theme, &metrics, theme.foreground)
            });
            if let Some(node) = node {
                snapshot.save();
                snapshot.translate(&graphene::Point::new(0.0, row_y(index) as f32));
                snapshot.append_node(&node);
                snapshot.restore();
            }
            // Inline object capsules (image markers and collapsed pastes): pill, 2-cell icon slot, and caption in their active state (cursor, Visual selection, hover, or rest).
            for capsule in &shaped.capsules {
                let on_cursor = !lost_focus
                    && blink_on
                    && caret.is_some_and(|c| c.shape == CursorShape::Block)
                    && resolved_caret.is_some_and(|(r, col)| {
                        r == index && col >= capsule.start_col && col < capsule.end_col
                    });
                let selected = !on_cursor
                    && selection_covers_capsule(
                        selection,
                        index,
                        capsule.start_col,
                        capsule.end_col,
                    );
                let is_hovered = hovered_capsule
                    .is_some_and(|h| h.row == index && h.object_id == capsule.object_id);
                let capsule_state = if on_cursor {
                    CapsuleState::Cursor
                } else if selected {
                    CapsuleState::Selected
                } else if is_hovered {
                    CapsuleState::Hover
                } else {
                    CapsuleState::Rest
                };
                let size = (font.size_px * 0.72).round();
                let decoded_thumb = if capsule.kind == CapsuleKind::Image && !is_hovered {
                    asset_cache
                        .as_ref()
                        .and_then(|(wid, cache)| cache.image_for_object(*wid, capsule.object_id))
                } else {
                    None
                };
                let opacity = if matches!(capsule.kind, CapsuleKind::Image | CapsuleKind::File) {
                    fade_opacities
                        .get(&capsule.object_id)
                        .copied()
                        .unwrap_or(1.0)
                } else {
                    1.0
                };
                match capsule.kind {
                    CapsuleKind::Image => {
                        if is_hovered {
                            let armed = hovered_capsule.is_some_and(|h| h.on_remove);
                            paint::draw_capsule(
                                snapshot,
                                capsule,
                                capsule_state,
                                &theme,
                                &metrics,
                                row_y(index),
                                CapsuleIcon::Remove { armed },
                                opacity,
                            );
                        } else if let Some(decoded) = decoded_thumb.as_ref() {
                            paint::draw_capsule(
                                snapshot,
                                capsule,
                                capsule_state,
                                &theme,
                                &metrics,
                                row_y(index),
                                CapsuleIcon::Thumbnail(&decoded.thumbnail),
                                opacity,
                            );
                        } else {
                            let icon = state
                                .icon
                                .get_or_insert_with(|| self.photo_icon(size))
                                .clone();
                            paint::draw_capsule(
                                snapshot,
                                capsule,
                                capsule_state,
                                &theme,
                                &metrics,
                                row_y(index),
                                CapsuleIcon::Symbolic(&icon, size),
                                opacity,
                            );
                        }
                    }
                    CapsuleKind::Paste => {
                        let icon = state
                            .paste_icon
                            .get_or_insert_with(|| self.paste_icon(size))
                            .clone();
                        paint::draw_capsule(
                            snapshot,
                            capsule,
                            capsule_state,
                            &theme,
                            &metrics,
                            row_y(index),
                            CapsuleIcon::Symbolic(&icon, size),
                            1.0,
                        );
                    }
                    CapsuleKind::File => {
                        if is_hovered {
                            let armed = hovered_capsule.is_some_and(|h| h.on_remove);
                            paint::draw_capsule(
                                snapshot,
                                capsule,
                                capsule_state,
                                &theme,
                                &metrics,
                                row_y(index),
                                CapsuleIcon::Remove { armed },
                                opacity,
                            );
                        } else {
                            let icon = state
                                .file_icon
                                .get_or_insert_with(|| self.file_icon(size))
                                .clone();
                            paint::draw_capsule(
                                snapshot,
                                capsule,
                                capsule_state,
                                &theme,
                                &metrics,
                                row_y(index),
                                CapsuleIcon::Symbolic(&icon, size),
                                opacity,
                            );
                        }
                    }
                }
                let cap_bounds = rect(
                    origin_x + capsule.x,
                    row_y(index) + capsule_y_off,
                    capsule.width,
                    capsule_h,
                );
                let icon_bounds = rect(
                    origin_x + capsule.icon_x,
                    row_y(index) + capsule_y_off,
                    capsule.icon_width,
                    capsule_h,
                );
                presented_capsules.push(PresentedCapsule {
                    row: index,
                    object_id: capsule.object_id,
                    kind: capsule.kind,
                    start_col: capsule.start_col,
                    end_col: capsule.end_col,
                    bounds: cap_bounds,
                    icon_bounds,
                    label: capsule.label.clone(),
                    accessibility_label: capsule.accessibility_label.clone(),
                });
            }
        }
        snapshot.restore();

        if let Some(press) = state.capsule_press
            && !presented_capsules
                .iter()
                .any(|c| c.object_id == press.object_id)
        {
            state.capsule_press = None;
            if press.dragging {
                state.drop_caret = None;
            }
        }

        if let Some((dx, dy, dh)) = state.drop_caret {
            paint::draw_drop_caret(snapshot, snap(dx), snap(dy), snap(dh), theme.focus);
        }

        if let Some(guides) = source.indent_guides() {
            let tab = f64::from(guides.tab_width.max(1));
            for index in first..last {
                let level = source.indent_level(index);
                for &col in &guides.cols {
                    if let Some(level) = level
                        && (f64::from(col) / tab).floor() >= f64::from(level)
                    {
                        continue;
                    }
                    let alpha = if guides.active_col == Some(col) {
                        GUIDE_ACTIVE_ALPHA
                    } else {
                        GUIDE_ALPHA
                    };
                    let x = snap(origin_x + f64::from(col) * cw);
                    snapshot.append_color(
                        &rgba_alpha(theme.gutter, alpha),
                        &rect(x, row_y(index), 1.0, pitch),
                    );
                }
            }
        }

        for diagnostic in source.diagnostics() {
            for row in diagnostic.start_row.max(first)..=diagnostic.end_row {
                if row >= last {
                    break;
                }
                let start = if row == diagnostic.start_row {
                    diagnostic.start_col
                } else {
                    0
                };
                let row_shaped = source
                    .row_identity(row)
                    .and_then(|i| state.shaped.peek(&row_key(epoch, i)));
                if proportional && let Some(shaped) = row_shaped {
                    let end_col = if row == diagnostic.end_row {
                        u32::from(diagnostic.end_col)
                    } else {
                        shaped.width_cols
                    };
                    for (dx, dw) in shaped.x_ranges_for_cols(u32::from(start), end_col, cw) {
                        paint::wavy_line(
                            snapshot,
                            origin_x + dx,
                            row_y(row) + metrics.underline_y + 1.0,
                            dw,
                            theme.diagnostic(diagnostic.severity),
                        );
                    }
                    continue;
                }
                let end = if row == diagnostic.end_row {
                    f64::from(diagnostic.end_col)
                } else {
                    row_shaped.map_or(0.0, |s| f64::from(s.width_cols))
                };
                let x = origin_x + f64::from(start) * cw;
                let w = (end - f64::from(start)) * cw;
                paint::wavy_line(
                    snapshot,
                    x,
                    row_y(row) + metrics.underline_y + 1.0,
                    w,
                    theme.diagnostic(diagnostic.severity),
                );
            }
        }

        // Line annotations after each row's text: a pill, or plain text for an inline-text annotation; gutter icons are not drawn in the text (`CoreTextMetalRenderer+Passes.swift`, line annotations).
        for index in first..last {
            let annotations = source.annotations(index);
            if annotations.is_empty() {
                continue;
            }
            let row_end_x = source
                .row_identity(index)
                .and_then(|i| state.shaped.peek(&row_key(epoch, i)))
                .map_or(0.0, |s| s.end_x(cw));
            let mut x = origin_x + row_end_x + ANNOTATION_GAP;
            let y = row_y(index);
            for annotation in &annotations {
                if annotation.kind == annotation_kind::GUTTER_ICON {
                    continue;
                }
                let layout = pango::Layout::new(&context);
                layout.set_font_description(Some(&font.description(false, false)));
                layout.set_text(&annotation.text);
                let (_, logical) = layout.pixel_extents();
                let text_w = f64::from(logical.width());
                let pill = annotation.kind != annotation_kind::INLINE_TEXT;
                let pad = if pill { PILL_PAD } else { 0.0 };
                let w = text_w + 2.0 * pad;
                if pill {
                    paint::rounded_fill(
                        snapshot,
                        x,
                        y + 1.0,
                        w,
                        (pitch - 2.0).max(1.0),
                        PILL_RADIUS,
                        annotation.bg,
                        1.0,
                    );
                }
                snapshot.save();
                snapshot.translate(&graphene::Point::new(
                    (x + pad) as f32,
                    (y + (pitch - f64::from(logical.height())) / 2.0) as f32,
                ));
                snapshot.append_layout(&layout, &rgba(annotation.fg));
                snapshot.restore();
                x += w + ANNOTATION_SPACING;
            }
        }

        if let Some((x, y, shape)) = caret_rect {
            if lost_focus {
                paint::outline(snapshot, x, y, snap(caret_draw_w), snap(pitch), theme.caret);
            } else if blink_on {
                match shape {
                    CursorShape::Block => {}
                    CursorShape::Beam => {
                        let beam_x = if proportional {
                            x.clamp(text_x, (width - CARET_BAR).max(text_x))
                        } else if x > text_x {
                            (x + 1.0).min((width - CARET_BAR).max(0.0))
                        } else {
                            x
                        };
                        snapshot.append_color(
                            &rgba(theme.caret),
                            &rect(beam_x, y, CARET_BAR, snap(pitch)),
                        );
                    }
                    CursorShape::Underline => snapshot.append_color(
                        &rgba(theme.caret),
                        &rect(
                            x,
                            y + snap(pitch) - CARET_BAR,
                            snap(caret_draw_w),
                            CARET_BAR,
                        ),
                    ),
                }
            }
        }

        // Minga's caret and its chip (`CoreTextMetalRenderer+Passes.swift`, Minga marks).
        let mut chip = None;
        if let Some(minga) = source.minga_caret()
            && (first..last).contains(&minga.row)
        {
            let y = row_y(minga.row);
            let x = snap(origin_x + f64::from(minga.col) * cw);
            snapshot.append_color(
                &rgba(theme.minga),
                &rect(x, y + 1.0, CARET_BAR, (pitch - 2.0).max(1.0)),
            );
            let row_end = source
                .row_identity(minga.row)
                .and_then(|i| state.shaped.peek(&row_key(epoch, i)))
                .map_or(x, |s| origin_x + f64::from(s.width_cols) * cw);
            let label_x = (origin_x + f64::from(minga.label_col) * cw)
                .max(row_end + f64::from(tokens::spacing::SM));
            let available = width - label_x;
            if available >= MINGA_CHIP_MIN_WIDTH {
                let text = if minga.label.is_empty() {
                    "Minga"
                } else {
                    minga.label.as_str()
                };
                let label = pango::Layout::new(&context);
                let mut desc = pango::FontDescription::new();
                desc.set_absolute_size(
                    f64::from(tokens::TypeStep::Small.px()) * f64::from(pango::SCALE),
                );
                label.set_font_description(Some(&desc));
                label.set_text(text);
                let (_, logical) = label.pixel_extents();
                let measured = f64::from(logical.width());
                let chip_w = MINGA_CHIP_MIN_WIDTH
                    .max(measured + 2.0 * f64::from(tokens::spacing::MD))
                    .min(available);
                let chip_h = pitch.min(MINGA_CHIP_MAX_HEIGHT);
                let chip_y = y + (pitch - chip_h) / 2.0;
                paint::rounded_fill(
                    snapshot,
                    label_x,
                    chip_y,
                    chip_w,
                    chip_h,
                    f64::from(tokens::radius::SM),
                    theme.minga,
                    1.0,
                );
                snapshot.save();
                snapshot.translate(&graphene::Point::new(
                    (label_x + (chip_w - measured) / 2.0) as f32,
                    (chip_y + (chip_h - f64::from(logical.height())) / 2.0) as f32,
                ));
                snapshot.append_layout(&label, &rgba(theme.background));
                snapshot.restore();
                chip = Some((rect(label_x, chip_y, chip_w, chip_h), minga.target.clone()));
            }
        }
        snapshot.pop();

        // The gutter: numbers, signs and fold marks.
        if gutter_w > 0.0 {
            let number_right =
                GUTTER_LEFT_MARGIN + f64::from(layout.line_number_width.saturating_sub(1)) * cw;
            // With a fold column the sign follows the numbers; without one it keeps the numbers' spacing cell (`CoreTextMetalRenderer+Gutter.swift`, `signX`).
            let sign_x = if layout.sign_col_width >= 3 {
                GUTTER_LEFT_MARGIN + f64::from(layout.line_number_width) * cw
            } else {
                GUTTER_LEFT_MARGIN + f64::from(layout.line_number_width.saturating_sub(1)) * cw
            };
            let fold_x = GUTTER_LEFT_MARGIN + f64::from(layout.line_number_width + 2) * cw;
            // The authorship mark sits in the gap nearest the text, centred.
            let twist_x = GUTTER_LEFT_MARGIN
                + f64::from(layout.sign_col_width + layout.line_number_width) * cw
                + (GUTTER_RIGHT_GAP - paint::TWIST_WIDTH) / 2.0;
            let mut first_source_row = true;
            // Marks below this line may paint; a pinned head moves it down one row so no later strand overpaints the sticky head (`twistClipTop`).
            let mut twist_clip_top = 0.0;
            for index in first..last {
                let cell = source.gutter(index);
                let y = row_y(index);
                // The pin goes to the first row that shows source text; virtual lines and block decorations pass it on.
                let pin = first_source_row
                    && source
                        .row(index)
                        .is_some_and(|r| !matches!(r.row_type, 2 | 3));
                if pin {
                    first_source_row = false;
                }
                if let Some(mark) = source.authorship(index, pin) {
                    twist_clip_top = self.draw_twist(
                        snapshot,
                        &theme,
                        &mark,
                        source.as_ref(),
                        index,
                        pin,
                        twist_x,
                        y,
                        pitch,
                        twist_clip_top,
                    );
                }
                if let Some(number) = cell.number {
                    let current = cell.current && !lost_focus;
                    let colour = if current {
                        theme.gutter_current
                    } else {
                        theme.gutter
                    };
                    let key = RowKey {
                        content_epoch: 0,
                        row_id: u64::from(number),
                        content_hash: u32::from(current) | u32::from(cell.bold) << 1,
                    };
                    let digits = number.checked_ilog10().unwrap_or(0) + 1;
                    let node = state.gutter_nodes.get_or_build(key, || {
                        let shaped =
                            shape_label(&context, &font, &metrics, &number.to_string(), cell.bold);
                        paint::row_node(&shaped, &theme, &metrics, colour)
                    });
                    if let Some(node) = node {
                        snapshot.save();
                        snapshot.translate(&graphene::Point::new(
                            (number_right - f64::from(digits) * cw) as f32,
                            y as f32,
                        ));
                        snapshot.append_node(&node);
                        snapshot.restore();
                    }
                }
                match &cell.sign {
                    Some(Sign::GitAdded) => snapshot
                        .append_color(&rgba(theme.git_added), &rect(sign_x, y, GIT_BAR, pitch)),
                    Some(Sign::GitModified) => snapshot
                        .append_color(&rgba(theme.git_modified), &rect(sign_x, y, GIT_BAR, pitch)),
                    Some(Sign::GitDeleted) => snapshot.append_color(
                        &rgba(theme.git_deleted),
                        &rect(
                            sign_x,
                            y + pitch - GIT_DELETED_BAR,
                            2.0 * cw,
                            GIT_DELETED_BAR,
                        ),
                    ),
                    Some(Sign::GitRemoved) => self.append_label(
                        snapshot,
                        &context,
                        &font,
                        &metrics,
                        &theme,
                        "-",
                        true,
                        theme.git_deleted,
                        sign_x,
                        y,
                    ),
                    Some(Sign::Annotation { text, fg }) => {
                        let text = if text.is_empty() {
                            "●"
                        } else {
                            text.as_str()
                        };
                        self.append_label(
                            snapshot, &context, &font, &metrics, &theme, text, false, *fg, sign_x,
                            y,
                        );
                    }
                    None => {}
                }
                if layout.sign_col_width >= 3 {
                    let mark = match cell.fold {
                        Some(FoldMark::Closed) => Some("▸"),
                        Some(FoldMark::Open) => Some("▾"),
                        None => None,
                    };
                    if let Some(mark) = mark {
                        self.append_label(
                            snapshot, &context, &font, &metrics, &theme, mark, false, theme.fold,
                            fold_x, y,
                        );
                    }
                }
            }
        }

        if lost_focus {
            snapshot.pop();
        }

        state.shaped.evict();
        state.nodes.evict();
        state.gutter_nodes.evict();
        state.presented = Presented {
            first,
            last,
            text_x,
            top_px,
            scroll_left,
            metrics: Some(metrics),
            chip,
            capsules: presented_capsules,
            caret: resolved_caret,
            proportional,
            row_maps,
        };
        let mut hover_cleared = false;
        if let Some(hover) = state.hovered_capsule
            && !state
                .presented
                .capsules
                .iter()
                .any(|c| c.row == hover.row && c.object_id == hover.object_id)
        {
            state.hovered_capsule = None;
            hover_cleared = true;
        }

        // Build inline object accessibility entries (enriched with decoded pixel dimensions when ready).
        let mut inline_a11y = Vec::with_capacity(state.presented.capsules.len());
        let mut accessible_child_specs: Vec<AccessibleChildSig> =
            Vec::with_capacity(state.presented.capsules.len());
        for cap in &state.presented.capsules {
            let wire_kind = match cap.kind {
                CapsuleKind::Image => INLINE_OBJECT_IMAGE,
                CapsuleKind::Paste => INLINE_OBJECT_PASTE,
                CapsuleKind::File => INLINE_OBJECT_FILE,
            };
            let dims = if cap.kind == CapsuleKind::Image {
                asset_cache
                    .as_ref()
                    .and_then(|(wid, cache)| cache.image_for_object(*wid, cap.object_id))
                    .map(|img| (img.pixel_width, img.pixel_height))
            } else {
                None
            };
            let description = inline_object_spoken_description(
                &cap.accessibility_label,
                &cap.label,
                wire_kind,
                dims,
            );
            inline_a11y.push(InlineObjectAccessible {
                object_id: cap.object_id,
                kind: wire_kind,
                description: description.clone(),
            });
            accessible_child_specs.push((
                cap.object_id,
                wire_kind,
                description,
                cap.bounds.x().round() as i32,
                cap.bounds.y().round() as i32,
                cap.bounds.width().ceil().max(1.0) as i32,
                cap.bounds.height().ceil().max(1.0) as i32,
            ));
        }

        // The accessible text follows what was presented.
        let accessible_key = (state.source_generation, first, last);
        let accessible_changed = state.accessible_key != Some(accessible_key);
        let mut text_change = None;
        if accessible_changed {
            let texts: Vec<String> = (first..last)
                .map(|i| {
                    source
                        .row(i)
                        .map(|r| r.text.into_owned())
                        .unwrap_or_default()
                })
                .collect();
            let mut model = AccessibleModel::new(first, &texts);
            if let Some(a11y) = source.accessibility() {
                model.label = a11y.label.clone();
                model.caret = a11y
                    .cursor
                    .and_then(|(row, utf16)| model.offset_of_utf16(row, utf16))
                    .unwrap_or(0);
                model.selections = a11y
                    .selections
                    .iter()
                    .filter_map(|&(row, s, e)| {
                        Some(ordered(
                            model.offset_of_utf16(row, s)?,
                            model.offset_of_utf16(row, e)?,
                        ))
                    })
                    .collect();
            } else if let Some(c) = caret {
                model.caret = model.offset_of_col(c.row, c.col).unwrap_or(0);
            }
            model.inline_objects = inline_a11y;
            text_change = changed_middle(&state.accessible.text, &model.text);
            state.accessible = model;
            state.accessible_key = Some(accessible_key);
        } else {
            state.accessible.inline_objects = inline_a11y;
        }
        let child_a11y_changed = state.accessible_children_sig != accessible_child_specs;

        let caret_rect = resolved_caret.map(|(row, col)| {
            let (local_x, caret_w) = resolved_caret_span.unwrap_or_else(|| {
                let x = if proportional {
                    state
                        .presented
                        .x_at_col(row, u32::from(col), metrics.cell_w)
                } else {
                    (f64::from(col) - f64::from(scroll_left)) * metrics.cell_w
                };
                (x, metrics.cell_w)
            });
            let x = if proportional {
                text_x + local_x
            } else {
                text_x + (f64::from(col) - f64::from(scroll_left)) * metrics.cell_w
            };
            let y = row as f64 * metrics.pitch - top_px;
            gdk::Rectangle::new(
                x.round() as i32,
                y.round() as i32,
                caret_w.ceil().max(1.0) as i32,
                metrics.pitch.ceil() as i32,
            )
        });
        if let (Some(preedit), Some(at)) = (&state.preedit, caret_rect) {
            draw_preedit(
                snapshot,
                &context,
                &state.font,
                &state.theme,
                &metrics,
                preedit,
                at,
            );
        }
        let caret_moved = state.caret_rect != caret_rect;
        state.caret_rect = caret_rect;

        let gliding = state.motion.is_gliding();
        let needs_tick = gliding && state.gliding_tick.is_none();
        let fading = state.inline_fade.is_animating();
        let needs_fade_tick = fading && state.fade_tick.is_none();
        let label = state.accessible.label.clone();
        drop(guard);

        if hover_cleared {
            self.sync_pointer_cursor();
            self.emit_inline_object(&InlineObjectEvent::HoverChanged(None));
        }
        if let Some(callback) = self.imp().drawn_callback.borrow().as_ref() {
            callback();
        }
        if child_a11y_changed {
            let weak = self.downgrade();
            glib::idle_add_local_once(move || {
                if let Some(view) = weak.upgrade() {
                    view.sync_accessible_children(accessible_child_specs);
                }
            });
        }
        if caret_moved {
            // Outside the draw, so a callback may touch any widget.
            let weak = self.downgrade();
            glib::idle_add_local_once(move || {
                if let Some(view) = weak.upgrade() {
                    let rect = view.caret_rect();
                    for callback in view.imp().caret_callbacks.borrow().iter() {
                        callback(rect);
                    }
                }
            });
        }
        if new_glide {
            // A glide that starts restarts the blink so the caret stays visible while it moves (`cursorAnimationGeneration`).
            let weak = self.downgrade();
            glib::idle_add_local_once(move || {
                if let Some(view) = weak.upgrade() {
                    view.restart_blink();
                }
            });
        }
        if needs_tick {
            let id = self.add_tick_callback(|view, _| {
                view.queue_draw();
                if view.state().motion.is_gliding() {
                    glib::ControlFlow::Continue
                } else {
                    view.state_mut().gliding_tick = None;
                    glib::ControlFlow::Break
                }
            });
            self.state_mut().gliding_tick = Some(id);
        }
        if needs_fade_tick {
            let id = self.add_tick_callback(|view, _| {
                view.queue_draw();
                if view.state().inline_fade.is_animating() {
                    glib::ControlFlow::Continue
                } else {
                    view.state_mut().fade_tick = None;
                    glib::ControlFlow::Break
                }
            });
            self.state_mut().fade_tick = Some(id);
        }
        if accessible_changed {
            let weak = self.downgrade();
            glib::idle_add_local_once(move || {
                if let Some(view) = weak.upgrade() {
                    if !label.is_empty() {
                        view.update_property(&[gtk::accessible::Property::Label(&label)]);
                    }
                    if let Some(change) = text_change {
                        if change.removed_end > change.start {
                            view.update_contents(
                                gtk::AccessibleTextContentChange::Remove,
                                change.start,
                                change.removed_end,
                            );
                        }
                        if change.inserted_end > change.start {
                            view.update_contents(
                                gtk::AccessibleTextContentChange::Insert,
                                change.start,
                                change.inserted_end,
                            );
                        }
                    }
                    view.update_caret_position();
                    view.update_selection_bound();
                }
            });
        }
    }

    /// One line's authorship strand (`CoreTextMetalRenderer+Gutter.swift`, lines 71 to 224), clipped below `clip_top`. A region that began above the first shown row pins its head to the pane's top: the row's own body strand draws only where the row shows below the head's band, the head gets a one-pixel shadow (black at 26%), and the returned clip line moves below the head so later rows never paint over it. Returns the clip line for the next row.
    #[allow(clippy::too_many_arguments)]
    fn draw_twist(
        &self,
        snapshot: &gtk::Snapshot,
        theme: &EditorTheme,
        mark: &AuthorMark,
        source: &dyn EditorSource,
        index: usize,
        pin: bool,
        x: f64,
        y: f64,
        pitch: f64,
        clip_top: f64,
    ) -> f64 {
        let region = mark.region;
        let line = source.source_line(index).unwrap_or(region.first_line);
        let continuation = source.row(index).is_some_and(|r| r.row_type == 4);
        let pinned = pin && mark.head && (continuation || region.first_line < line);
        let variant = |head: bool| match region.role {
            AuthorRole::You => Twist::You,
            AuthorRole::Kept => Twist::Kept,
            _ if head => Twist::Head {
                single: region.first_line == region.last_line,
            },
            _ if line == region.last_line => Twist::Last,
            _ => Twist::Body,
        };
        let ink = TwistInk {
            strand: match region.role {
                AuthorRole::You => theme.caret,
                AuthorRole::Kept => theme.minga_kept,
                _ => theme.minga,
            },
            shade: if mark.shared {
                theme.you_shade
            } else {
                theme.minga_shade
            },
            background: theme.background,
        };
        let clipped = |snapshot: &gtk::Snapshot, top: f64, twist: Twist, at: f64| {
            if at + pitch <= top {
                return;
            }
            snapshot.push_clip(&rect(x, top, paint::TWIST_WIDTH, at + pitch - top));
            paint::twist(snapshot, twist, ink, x, at, pitch);
            snapshot.pop();
        };
        if !pinned {
            clipped(snapshot, clip_top, variant(mark.head), y);
            return clip_top;
        }
        // The pane's top is 0; the head takes the first row's band there.
        if y > 0.0 {
            clipped(snapshot, pitch, variant(false), y);
        }
        clipped(snapshot, clip_top, variant(true), 0.0);
        // One device pixel, as macOS draws it; and none under the user's own strand, which `renderGutterTwist` returns before reaching the shadow.
        if region.role != AuthorRole::You {
            let device_px = 1.0 / f64::from(self.scale_factor().max(1));
            snapshot.append_color(
                &gdk::RGBA::new(0.0, 0.0, 0.0, 0.26),
                &rect(x, pitch - device_px, paint::TWIST_WIDTH, device_px),
            );
        }
        pitch
    }

    /// The desktop's generic image icon in its symbolic form, which recolours to the ink it is given.
    fn photo_icon(&self, size: f64) -> gtk::IconPaintable {
        let theme = gtk::IconTheme::for_display(&self.display());
        theme.lookup_icon(
            "image-x-generic-symbolic",
            &[],
            size as i32,
            self.scale_factor(),
            self.direction(),
            gtk::IconLookupFlags::FORCE_SYMBOLIC,
        )
    }

    /// The desktop's paste icon in its symbolic form, which recolours to the ink it is given.
    fn paste_icon(&self, size: f64) -> gtk::IconPaintable {
        let theme = gtk::IconTheme::for_display(&self.display());
        theme.lookup_icon(
            "edit-paste-symbolic",
            &[],
            size as i32,
            self.scale_factor(),
            self.direction(),
            gtk::IconLookupFlags::FORCE_SYMBOLIC,
        )
    }

    /// The desktop's file icon in its symbolic form, which recolours to the ink it is given.
    fn file_icon(&self, size: f64) -> gtk::IconPaintable {
        let theme = gtk::IconTheme::for_display(&self.display());
        theme.lookup_icon(
            "text-x-generic-symbolic",
            &[],
            size as i32,
            self.scale_factor(),
            self.direction(),
            gtk::IconLookupFlags::FORCE_SYMBOLIC,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn append_label(
        &self,
        snapshot: &gtk::Snapshot,
        context: &pango::Context,
        font: &FontSpec,
        metrics: &CellMetrics,
        theme: &EditorTheme,
        text: &str,
        bold: bool,
        colour: Rgb,
        x: f64,
        y: f64,
    ) {
        let shaped = shape_label(context, font, metrics, text, bold);
        if let Some(node) = paint::row_node(&shaped, theme, metrics, colour) {
            snapshot.save();
            snapshot.translate(&graphene::Point::new(x as f32, y as f32));
            snapshot.append_node(&node);
            snapshot.restore();
        }
    }
}

/// Whether `selection` touches any column of `[start_col, end_col)` on presented `row`, matching `CoreTextMetalRenderer.selectionCovers` on macOS.
fn selection_covers_capsule(
    selection: Option<Selection>,
    row: usize,
    start_col: u16,
    end_col: u16,
) -> bool {
    let Some(selection) = selection else {
        return false;
    };
    if row < selection.start_row || row > selection.end_row {
        return false;
    }
    let bounded = selection.kind == SelectionKind::Block;
    let low = if bounded || (selection.kind == SelectionKind::Char && row == selection.start_row) {
        u32::from(selection.start_col)
    } else {
        0
    };
    let high = if bounded || (selection.kind == SelectionKind::Char && row == selection.end_row) {
        u32::from(selection.end_col)
    } else {
        u32::MAX
    };
    u32::from(start_col) < high && u32::from(end_col) > low
}

fn row_key(content_epoch: u32, (row_id, content_hash): (u64, u32)) -> RowKey {
    RowKey {
        content_epoch,
        row_id,
        content_hash,
    }
}

/// The input method's preedit at the caret cell `at`: on the editor background, in the text colour, underlined as a composition is, with the input method's cursor as a thin bar in the caret colour.
fn draw_preedit(
    snapshot: &gtk::Snapshot,
    context: &pango::Context,
    font: &FontSpec,
    theme: &EditorTheme,
    metrics: &CellMetrics,
    preedit: &Preedit,
    at: gdk::Rectangle,
) {
    let layout = pango::Layout::new(context);
    layout.set_font_description(Some(&font.description(false, false)));
    layout.set_text(&preedit.text);
    let scale = f64::from(pango::SCALE);
    let width = f64::from(layout.extents().1.width()) / scale;
    let baseline = f64::from(layout.baseline()) / scale;
    let (x, y) = (f64::from(at.x()), f64::from(at.y()));
    snapshot.append_color(
        &rgba(theme.background),
        &rect(
            x,
            y,
            width.max(f64::from(at.width())).max(1.0),
            metrics.pitch,
        ),
    );
    snapshot.save();
    snapshot.translate(&graphene::Point::new(
        x as f32,
        (y + metrics.baseline - baseline) as f32,
    ));
    snapshot.append_layout(&layout, &rgba(theme.foreground));
    snapshot.restore();
    snapshot.append_color(
        &rgba(theme.foreground),
        &rect(
            x,
            y + metrics.underline_y,
            width,
            metrics.underline_thickness,
        ),
    );
    let cursor = i32::try_from(preedit.cursor.min(preedit.text.len())).unwrap_or(0);
    let cursor_x = f64::from(layout.index_to_pos(cursor).x()) / scale;
    snapshot.append_color(
        &rgba(theme.caret),
        &rect(x + cursor_x, y, 1.0, metrics.pitch),
    );
}

/// Snaps a continuous display-column coordinate to the nearest grapheme boundary in `columns` so wide characters (CJK, emoji) never split mid-glyph and pointer preview always matches release.
fn snap_col_to_grapheme_boundary(columns: &RowColumns, col_f: f64) -> u32 {
    let col_f = col_f.max(0.0);
    let width = columns.width();
    if col_f >= f64::from(width) {
        return width;
    }
    for cluster in columns.clusters() {
        if cluster.width == 0 {
            continue;
        }
        let end = cluster.col.saturating_add(u32::from(cluster.width));
        if col_f < f64::from(end) {
            let mid = f64::from(cluster.col) + f64::from(cluster.width) * 0.5;
            return if col_f < mid { cluster.col } else { end };
        }
    }
    width
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn snap_col_to_grapheme_boundary_never_splits_wide_characters() {
        // "界x": 界 occupies columns 0..2, x occupies columns 2..3.
        let cjk = RowColumns::new("界x");
        assert_eq!(snap_col_to_grapheme_boundary(&cjk, -1.0), 0);
        assert_eq!(snap_col_to_grapheme_boundary(&cjk, 0.0), 0);
        assert_eq!(snap_col_to_grapheme_boundary(&cjk, 0.6), 0);
        assert_eq!(snap_col_to_grapheme_boundary(&cjk, 0.99), 0);
        assert_eq!(snap_col_to_grapheme_boundary(&cjk, 1.0), 2);
        assert_eq!(snap_col_to_grapheme_boundary(&cjk, 1.4), 2);
        assert_eq!(snap_col_to_grapheme_boundary(&cjk, 2.3), 2);
        assert_eq!(snap_col_to_grapheme_boundary(&cjk, 2.6), 3);
        assert_eq!(snap_col_to_grapheme_boundary(&cjk, 9.0), 3);

        // Emoji and combining mark clusters snap to their exact boundaries.
        let mixed = RowColumns::new("e\u{0301}👩‍💻a");
        assert_eq!(snap_col_to_grapheme_boundary(&mixed, 0.4), 0);
        assert_eq!(snap_col_to_grapheme_boundary(&mixed, 0.6), 1);
        assert_eq!(snap_col_to_grapheme_boundary(&mixed, 1.6), 1);
        assert_eq!(snap_col_to_grapheme_boundary(&mixed, 2.1), 3);
        assert_eq!(snap_col_to_grapheme_boundary(&mixed, 3.6), 4);

        let empty = RowColumns::new("");
        assert_eq!(snap_col_to_grapheme_boundary(&empty, 0.5), 0);
    }

    #[test]
    fn selection_covers_capsule_matches_char_line_and_block_modes() {
        let char_sel = Some(Selection {
            kind: SelectionKind::Char,
            start_row: 1,
            start_col: 0,
            end_row: 1,
            end_col: 19,
        });
        assert!(selection_covers_capsule(char_sel, 1, 0, 19));
        assert!(!selection_covers_capsule(char_sel, 0, 0, 19));
        assert!(!selection_covers_capsule(char_sel, 1, 19, 25));

        let line_sel = Some(Selection {
            kind: SelectionKind::Line,
            start_row: 0,
            start_col: 5,
            end_row: 2,
            end_col: 2,
        });
        assert!(selection_covers_capsule(line_sel, 1, 0, 19));
        assert!(selection_covers_capsule(line_sel, 2, 10, 19));

        let block_sel = Some(Selection {
            kind: SelectionKind::Block,
            start_row: 0,
            start_col: 4,
            end_row: 2,
            end_col: 10,
        });
        assert!(selection_covers_capsule(block_sel, 1, 0, 19));
        assert!(!selection_covers_capsule(block_sel, 1, 10, 19));
        assert!(!selection_covers_capsule(None, 1, 0, 19));
    }

    #[test]
    fn file_mention_remove_press_never_drags_or_emits_move() {
        let mut file_press = CapsulePress {
            object_id: 0x20001,
            kind: CapsuleKind::File,
            on_remove: true,
            dragging: false,
        };
        assert!(!file_press.advance_drag(CAPSULE_DRAG_THRESHOLD + 4.0, 0.0));
        assert!(!file_press.dragging);
        assert_eq!(file_press.release_action(), Some(CapsuleRelease::Remove));

        let file_body = CapsulePress {
            object_id: 0x20001,
            kind: CapsuleKind::File,
            on_remove: false,
            dragging: false,
        };
        assert_eq!(file_body.release_action(), None);

        let mut image_press = CapsulePress {
            object_id: 1,
            kind: CapsuleKind::Image,
            on_remove: true,
            dragging: false,
        };
        assert!(image_press.advance_drag(CAPSULE_DRAG_THRESHOLD + 4.0, 0.0));
        assert!(image_press.dragging);
        assert_eq!(image_press.release_action(), Some(CapsuleRelease::Move));
    }
}
