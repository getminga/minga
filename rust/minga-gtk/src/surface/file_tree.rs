//! The native File Tree sidebar (`gui_file_tree` 0x93, `gui_file_tree_selection` 0x94).
//!
//! Renders the BEAM-owned project tree in the leading sidebar slot alongside the editor:
//! shared `32 px` header rail with `2 px` focus underline, resizable drag sash (`180..=560 px`,
//! yielding down to `140 px` when narrow to preserve editor width per Principle 8),
//! virtualized rows with indent guides, disclosure chevrons, Nerd Font icons, diagnostics,
//! dirty markers, git status indicators, inline editing, loading/empty/error states,
//! mouse/keyboard intents, and Orca accessibility.

use std::borrow::Cow;
use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::path::Path;
use std::rc::Rc;
use std::sync::Arc;

use gtk::prelude::*;
use gtk::subclass::prelude::*;
use gtk::{cairo, gdk, gio, glib, graphene, gsk, pango};
use gtk4 as gtk;
use minga_frontend_core::FileTreeChrome;
use minga_wire::generated::messages::{EmptyList, GuiFocusOwner};
use minga_wire::hand::gui_file_tree::{
    EditingType, FileTreeRow, GitStatus, GuiFileTree, TreeState,
};
use minga_wire::outbound::{ActMenuTarget, GuiAction, SemanticActivation};

use super::{
    IntentSink, LeadingSidebarSlot, Presented, Surface, SurfaceKind, active_leading_sidebar,
};
use crate::editor::columns::checked_text;
use crate::style::metrics::{pane_header, spacing};
use crate::style::motion::reduce_motion;

/// Default File Tree width (`SidebarSizing.defaultWidth`).
pub const DEFAULT_WIDTH_PX: i32 = 240;
/// Minimum user-dragged File Tree width (`SidebarSizing.minWidth`).
pub const MIN_WIDTH_PX: i32 = 180;
/// Minimum presented width in narrow windows (`SidebarSizing.narrowMinWidth`).
pub const NARROW_MIN_WIDTH_PX: i32 = 140;
/// Base maximum width before preferred-width expansion (`SidebarSizing.baseMaxWidth`).
pub const BASE_MAX_WIDTH_PX: i32 = 360;
/// Extra drag headroom above a wide preferred width (`SidebarSizing.maxExtraWidth`).
pub const MAX_EXTRA_WIDTH_PX: i32 = 144;
/// Absolute upper bound on sidebar width (`SidebarSizing.hardMaxWidth`).
pub const HARD_MAX_WIDTH_PX: i32 = 560;
/// Minimum editor content width preserved beside a narrowing sidebar (`SidebarSizing.contentMinWidth`).
pub const CONTENT_MIN_WIDTH_PX: i32 = 280;
const COLUMN_WIDTH_PX: i32 = 8;
const DIVIDER_WIDTH_PX: i32 = 6;
const ROW_HEIGHT_PX: i32 = 26;
const INDENT_WIDTH_PX: i32 = (spacing::LG + spacing::HAIRLINE) as i32;
const CHEVRON_WIDTH_PX: i32 = 14;
const ICON_SLOT_WIDTH_PX: i32 = 18;
const NARROW_NAME_THRESHOLD_PX: i32 = 175;
const NARROW_SECONDARY_THRESHOLD_PX: i32 = 225;

// `FileTreeRow::row_flags` bits (`docs/GUI_PROTOCOL.md`, 0x93).
const ROW_FLAG_DIR: u16 = 0x0001;
const ROW_FLAG_EXPANDED: u16 = 0x0002;
const ROW_FLAG_ACTIVE: u16 = 0x0010;
const ROW_FLAG_DIRTY: u16 = 0x0020;
const ROW_FLAG_EDITING: u16 = 0x0040;

const PROJECT_GLYPH: &str = "\u{F0256}";
const BRANCH_GLYPH: &str = "\u{E725}";

/// Computes the preferred default width in pixels from `tree_width` columns (`SidebarSizing.preferredWidth`).
pub fn preferred_width_px(tree_width_cols: u16) -> i32 {
    let cols_px = i32::from(tree_width_cols).saturating_mul(COLUMN_WIDTH_PX);
    DEFAULT_WIDTH_PX.max(cols_px).min(HARD_MAX_WIDTH_PX)
}

/// Computes the maximum allowed dragged width (`SidebarSizing.maxWidth`).
pub fn max_width_px(tree_width_cols: u16) -> i32 {
    let preferred = preferred_width_px(tree_width_cols);
    if preferred > DEFAULT_WIDTH_PX {
        BASE_MAX_WIDTH_PX
            .max(preferred + MAX_EXTRA_WIDTH_PX)
            .min(HARD_MAX_WIDTH_PX)
    } else {
        BASE_MAX_WIDTH_PX
    }
}

/// Clamps a user-dragged width into `MIN_WIDTH_PX..=max_width_px(tree_width_cols)`.
pub fn clamped_width_px(start_width: i32, delta_x: f64, tree_width_cols: u16) -> i32 {
    let max = max_width_px(tree_width_cols);
    (f64::from(start_width) + delta_x)
        .round()
        .clamp(f64::from(MIN_WIDTH_PX), f64::from(max)) as i32
}

/// Computes the presented sidebar width in a container of `available` pixels, preserving `CONTENT_MIN_WIDTH_PX`
/// for the editor down to `minimum` (`SidebarSizing.presentedLeadingWidth`).
pub fn presented_leading_width(
    available: i32,
    ideal: i32,
    minimum: i32,
    content_minimum: i32,
) -> i32 {
    let yielding = available - content_minimum;
    ideal.min(minimum.max(yielding))
}

/// Returns the character count of the stem for rename selection (everything before the final `.`,
/// or the whole string for extensionless names and dotfiles like `.gitignore`).
pub fn rename_select_end_chars(name: &str) -> i32 {
    if let Some(dot_byte) = name.rfind('.')
        && dot_byte > 0
    {
        return name[..dot_byte].chars().count() as i32;
    }
    name.chars().count() as i32
}

fn safe_text(bytes: &[u8]) -> Cow<'_, str> {
    let text = checked_text(bytes);
    if text.contains('\0') {
        Cow::Owned(text.replace('\0', "\u{FFFD}"))
    } else {
        text
    }
}

fn toggle_class(widget: &impl IsA<gtk::Widget>, class: &str, active: bool) {
    if active {
        widget.add_css_class(class);
    } else {
        widget.remove_css_class(class);
    }
}

fn widget_has_focus(root: &gtk::Widget) -> bool {
    root.root()
        .and_then(|r| r.focus())
        .is_some_and(|w| w == *root || w.is_ancestor(root))
}

fn depth_offset_px(depth: u8) -> i32 {
    let depth = i32::from(depth);
    let full = depth.min(4);
    let compact = (depth - 4).max(0);
    full * INDENT_WIDTH_PX
        + ((f64::from(compact) * f64::from(INDENT_WIDTH_PX) * 0.55).round() as i32)
}

fn row_leading_padding_px(depth: u8) -> i32 {
    spacing::LG as i32 + depth_offset_px(depth)
}

fn guide_x_px(level: usize) -> f64 {
    let offset = depth_offset_px(level.min(u8::MAX as usize) as u8);
    f64::from(spacing::LG as i32 + offset) + f64::from(CHEVRON_WIDTH_PX) / 2.0
}

fn project_name_from_root(root: &[u8]) -> String {
    let text = safe_text(root);
    let trimmed = text.trim_end_matches('/');
    if trimmed.is_empty() {
        return "Project".to_string();
    }
    Path::new(trimmed)
        .file_name()
        .and_then(|n| n.to_str())
        .filter(|s| !s.is_empty())
        .map_or_else(|| trimmed.to_string(), ToString::to_string)
}

/// Builds the Orca accessible label for one file tree row (`FileTreeRowView.accessibilityLabelText`).
pub fn row_accessible_label(row: &FileTreeRow, is_active: bool) -> String {
    let is_dir = row.row_flags & ROW_FLAG_DIR != 0;
    let is_editing = row.row_flags & ROW_FLAG_EDITING != 0;
    let is_dirty = (row.row_flags & ROW_FLAG_DIRTY != 0) && !is_dir;
    let name = safe_text(&row.name);

    let mut parts: Vec<String> = Vec::with_capacity(5);
    if is_editing {
        parts.push(format!("Editing: {name}"));
    } else if is_dir {
        parts.push(format!("Folder: {name}"));
    } else {
        parts.push(format!("File: {name}"));
    }

    if let Some((sev, count)) = highest_diagnostic(row) {
        let noun = match (sev, count == 1) {
            (DiagSeverity::Error, true) => "error",
            (DiagSeverity::Error, false) => "errors",
            (DiagSeverity::Warning, true) => "warning",
            (DiagSeverity::Warning, false) => "warnings",
            (DiagSeverity::Info, true) => "info diagnostic",
            (DiagSeverity::Info, false) => "info diagnostics",
            (DiagSeverity::Hint, true) => "hint",
            (DiagSeverity::Hint, false) => "hints",
        };
        parts.push(format!("{count} {noun}"));
    }

    if is_dirty {
        parts.push("unsaved changes".to_string());
    }

    if let Some(git) = git_accessibility_label(row.git_status) {
        parts.push(git.to_string());
    }

    if is_active {
        parts.push("current file".to_string());
    }

    parts.join(", ")
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum DiagSeverity {
    Error,
    Warning,
    Info,
    Hint,
}

fn highest_diagnostic(row: &FileTreeRow) -> Option<(DiagSeverity, u16)> {
    if row.diagnostic_error_count > 0 {
        Some((DiagSeverity::Error, row.diagnostic_error_count))
    } else if row.diagnostic_warning_count > 0 {
        Some((DiagSeverity::Warning, row.diagnostic_warning_count))
    } else if row.diagnostic_info_count > 0 {
        Some((DiagSeverity::Info, row.diagnostic_info_count))
    } else if row.diagnostic_hint_count > 0 {
        Some((DiagSeverity::Hint, row.diagnostic_hint_count))
    } else {
        None
    }
}

fn diagnostic_text(sev: DiagSeverity, count: u16) -> String {
    let glyph = match sev {
        DiagSeverity::Error => "✖",
        DiagSeverity::Warning => "⚠",
        DiagSeverity::Info => "ℹ",
        DiagSeverity::Hint => "·",
    };
    if count > 9 {
        format!("{glyph}9+")
    } else if count > 1 {
        format!("{glyph}{count}")
    } else {
        glyph.to_string()
    }
}

fn git_accessibility_label(status: GitStatus) -> Option<&'static str> {
    match status {
        GitStatus::None => None,
        GitStatus::Modified => Some("git modified"),
        GitStatus::Staged => Some("git staged"),
        GitStatus::Untracked => Some("git untracked"),
        GitStatus::Conflict => Some("git conflict"),
        GitStatus::Renamed => Some("git renamed"),
        GitStatus::Deleted => Some("git deleted"),
    }
}

fn git_css_class(status: GitStatus) -> Option<&'static str> {
    match status {
        GitStatus::None => None,
        GitStatus::Modified => Some("minga-file-tree-git-modified"),
        GitStatus::Staged => Some("minga-file-tree-git-staged"),
        GitStatus::Untracked => Some("minga-file-tree-git-untracked"),
        GitStatus::Conflict => Some("minga-file-tree-git-conflict"),
        GitStatus::Renamed => Some("minga-file-tree-git-renamed"),
        GitStatus::Deleted => Some("minga-file-tree-git-deleted"),
    }
}

const ALL_GIT_CLASSES: [&str; 6] = [
    "minga-file-tree-git-modified",
    "minga-file-tree-git-staged",
    "minga-file-tree-git-untracked",
    "minga-file-tree-git-conflict",
    "minga-file-tree-git-renamed",
    "minga-file-tree-git-deleted",
];

const ALL_DIAG_CLASSES: [&str; 4] = [
    "minga-file-tree-diag-error",
    "minga-file-tree-diag-warning",
    "minga-file-tree-diag-info",
    "minga-file-tree-diag-hint",
];

const ALL_HEAT_CLASSES: [&str; 4] = [
    "minga-file-tree-heat-0",
    "minga-file-tree-heat-1",
    "minga-file-tree-heat-3",
    "minga-file-tree-heat-4",
];

mod frame_imp {
    use super::*;

    type WidthCallback = Box<dyn Fn(i32)>;

    pub struct FileTreeFrame {
        pub(super) desired_width: Cell<i32>,
        pub(super) allocated_width: Cell<i32>,
        pub(super) on_width_change: RefCell<Option<WidthCallback>>,
    }

    impl Default for FileTreeFrame {
        fn default() -> Self {
            Self {
                desired_width: Cell::new(DEFAULT_WIDTH_PX),
                allocated_width: Cell::new(0),
                on_width_change: RefCell::new(None),
            }
        }
    }

    #[glib::object_subclass]
    impl ObjectSubclass for FileTreeFrame {
        const NAME: &'static str = "MingaFileTreeFrame";
        type Type = super::FileTreeFrame;
        type ParentType = gtk::Widget;

        fn class_init(class: &mut Self::Class) {
            class.set_css_name("minga-file-tree-sidebar");
            class.set_accessible_role(gtk::AccessibleRole::Region);
        }
    }

    impl ObjectImpl for FileTreeFrame {
        fn dispose(&self) {
            if let Some(child) = self.obj().first_child() {
                child.unparent();
            }
        }
    }

    impl WidgetImpl for FileTreeFrame {
        fn measure(&self, orientation: gtk::Orientation, for_size: i32) -> (i32, i32, i32, i32) {
            let Some(child) = self.obj().first_child() else {
                return (0, 0, -1, -1);
            };
            if orientation == gtk::Orientation::Horizontal {
                // Report NARROW_MIN_WIDTH_PX as minimum and desired_width as natural so
                // internal labels never push the sidebar wider and narrow splits can yield
                // width back to the editor per Principle 8.
                let nat = self.desired_width.get().max(NARROW_MIN_WIDTH_PX);
                let min = NARROW_MIN_WIDTH_PX.min(nat);
                return (min, nat, -1, -1);
            }
            let (min_v, nat_v, _, _) = child.measure(gtk::Orientation::Vertical, for_size);
            (min_v, nat_v, -1, -1)
        }

        fn size_allocate(&self, width: i32, height: i32, _baseline: i32) {
            if let Some(child) = self.obj().first_child() {
                let (min_h, _, _, _) = child.measure(gtk::Orientation::Horizontal, -1);
                let _ = child.measure(gtk::Orientation::Vertical, width.max(min_h));
                child.size_allocate(&gtk::Allocation::new(0, 0, width, height), -1);
            }
            if width > 0
                && self.allocated_width.replace(width) != width
                && let Some(cb) = self.on_width_change.borrow().as_ref()
            {
                cb(width);
            }
        }
    }
}

glib::wrapper! {
    /// Width-owning container for the File Tree sidebar and its trailing resize sash.
    pub struct FileTreeFrame(ObjectSubclass<frame_imp::FileTreeFrame>)
        @extends gtk::Widget,
        @implements gtk::Accessible, gtk::Buildable, gtk::ConstraintTarget;
}

impl FileTreeFrame {
    fn new(child: &impl IsA<gtk::Widget>) -> Self {
        let frame: Self = glib::Object::new();
        child.set_parent(&frame);
        frame.set_overflow(gtk::Overflow::Hidden);
        frame
    }

    fn set_desired_width(&self, width: i32) {
        let clamped = width.max(NARROW_MIN_WIDTH_PX);
        if self.imp().desired_width.replace(clamped) != clamped {
            self.queue_resize();
        }
    }

    fn set_on_width_change(&self, callback: impl Fn(i32) + 'static) {
        *self.imp().on_width_change.borrow_mut() = Some(Box::new(callback));
    }
}

#[derive(Clone)]
struct TreeEntryItem {
    generation: u32,
    row: Arc<FileTreeRow>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct RowViewState {
    selected_id: Vec<u8>,
    focused: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct InlineEditState {
    token: u32,
    initial_text: String,
    lossy: bool,
}

struct EditDraft {
    token: u32,
    buffer: gtk::EntryBuffer,
    selection: Cell<(i32, i32)>,
}

type SharedEditDraft = Rc<RefCell<Option<EditDraft>>>;

struct RowWidgets {
    outer: gtk::Overlay,
    row_bg: gtk::Box,
    depth_spacer: gtk::Box,
    guides_draw: gtk::DrawingArea,
    chevron_spacer: gtk::Box,
    chevron_btn: gtk::Button,
    primary_btn: gtk::Button,
    icon_label: gtk::Label,
    name_label: gtk::Label,
    edit_entry: gtk::Entry,
    status_box: gtk::Box,
    diag_label: gtk::Label,
    dirty_label: gtk::Label,
    git_dot: gtk::Box,
    bound: RefCell<Option<TreeEntryItem>>,
    guides_state: Rc<RefCell<GuidesDrawState>>,
    edit_state: RefCell<Option<InlineEditState>>,
    edit_draft: SharedEditDraft,
}

#[derive(Default)]
struct GuidesDrawState {
    guides: Vec<u8>,
    is_selected: bool,
    is_active: bool,
}

impl RowWidgets {
    fn new(edit_draft: &SharedEditDraft) -> Self {
        let outer = gtk::Overlay::builder()
            .hexpand(true)
            .height_request(ROW_HEIGHT_PX)
            .css_classes(["minga-file-tree-row-container"])
            .build();

        let row_bg = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .hexpand(true)
            .height_request(ROW_HEIGHT_PX)
            .css_classes(["minga-file-tree-row-bg"])
            .build();

        let guides_state = Rc::new(RefCell::new(GuidesDrawState::default()));
        let guides_draw = gtk::DrawingArea::builder()
            .hexpand(true)
            .vexpand(true)
            .can_target(false)
            .focusable(false)
            .accessible_role(gtk::AccessibleRole::Presentation)
            .build();
        {
            let state = Rc::clone(&guides_state);
            guides_draw.set_draw_func(move |widget, cr, _width, height| {
                let st = state.borrow();
                if st.guides.is_empty() && !st.is_active {
                    return;
                }
                let h = f64::from(height);
                let color = widget.color();
                if st.is_active {
                    let accent_x = f64::from(spacing::XS as i32);
                    let bar_h = (h - 8.0).max(4.0);
                    let bar_y = (h - bar_h) / 2.0;
                    cr.set_source_rgba(
                        f64::from(color.red()),
                        f64::from(color.green()),
                        f64::from(color.blue()),
                        f64::from(color.alpha()),
                    );
                    rounded_rect(cr, accent_x, bar_y, 2.0, bar_h, 1.0);
                    let _ = cr.fill();
                }
                if !st.guides.is_empty() {
                    let opacity = if st.is_selected { 0.22 } else { 0.42 };
                    let guide_color = widget
                        .parent()
                        .and_then(|p| p.first_child())
                        .map_or(color, |c| c.color());
                    cr.set_source_rgba(
                        f64::from(guide_color.red()),
                        f64::from(guide_color.green()),
                        f64::from(guide_color.blue()),
                        opacity,
                    );
                    cr.set_line_width(1.0);
                    for (level, &has_guide) in st.guides.iter().enumerate() {
                        if has_guide != 0 {
                            let x = guide_x_px(level).round() + 0.5;
                            cr.move_to(x, 0.0);
                            cr.line_to(x, h);
                        }
                    }
                    let _ = cr.stroke();
                }
            });
        }

        let depth_spacer = gtk::Box::builder()
            .width_request((row_leading_padding_px(0) - spacing::XS as i32).max(0))
            .height_request(ROW_HEIGHT_PX)
            .accessible_role(gtk::AccessibleRole::Presentation)
            .build();

        let chevron_spacer = gtk::Box::builder()
            .width_request(CHEVRON_WIDTH_PX)
            .height_request(ROW_HEIGHT_PX)
            .accessible_role(gtk::AccessibleRole::Presentation)
            .build();

        let chevron_btn = gtk::Button::builder()
            .label("▸")
            .width_request(CHEVRON_WIDTH_PX)
            .height_request(ROW_HEIGHT_PX)
            .valign(gtk::Align::Center)
            .focus_on_click(false)
            .focusable(false)
            .visible(false)
            .css_classes(["minga-file-tree-chevron"])
            .build();
        chevron_btn.set_accessible_role(gtk::AccessibleRole::Presentation);

        let line = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(spacing::SM as i32)
            .margin_end((spacing::LG - spacing::XS) as i32)
            .hexpand(true)
            .valign(gtk::Align::Center)
            .build();

        let icon_label = gtk::Label::builder()
            .width_request(ICON_SLOT_WIDTH_PX)
            .xalign(0.5)
            .single_line_mode(true)
            .css_classes(["minga-file-tree-icon"])
            .build();
        icon_label.set_accessible_role(gtk::AccessibleRole::Presentation);

        let name_label = gtk::Label::builder()
            .xalign(0.0)
            .hexpand(true)
            .ellipsize(pango::EllipsizeMode::Middle)
            .single_line_mode(true)
            .css_classes(["minga-file-tree-name"])
            .build();

        let edit_entry = gtk::Entry::builder()
            .hexpand(true)
            .visible(false)
            .valign(gtk::Align::Center)
            .css_classes(["minga-file-tree-edit-entry"])
            .build();
        edit_entry.update_property(&[gtk::accessible::Property::Label("Item name")]);

        let status_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(spacing::XS as i32)
            .valign(gtk::Align::Center)
            .visible(false)
            .css_classes(["minga-file-tree-status"])
            .build();
        status_box.set_accessible_role(gtk::AccessibleRole::Presentation);

        let diag_label = gtk::Label::builder()
            .visible(false)
            .single_line_mode(true)
            .css_classes(["minga-file-tree-diag"])
            .build();
        diag_label.set_accessible_role(gtk::AccessibleRole::Presentation);

        let dirty_label = gtk::Label::builder()
            .label("●")
            .visible(false)
            .single_line_mode(true)
            .css_classes(["minga-file-tree-dirty"])
            .build();
        dirty_label.set_accessible_role(gtk::AccessibleRole::Presentation);

        let git_dot = gtk::Box::builder()
            .valign(gtk::Align::Center)
            .visible(false)
            .css_classes(["minga-file-tree-git-dot"])
            .build();
        git_dot.set_accessible_role(gtk::AccessibleRole::Presentation);

        status_box.append(&diag_label);
        status_box.append(&dirty_label);
        status_box.append(&git_dot);

        line.append(&icon_label);
        line.append(&name_label);
        line.append(&edit_entry);
        line.append(&status_box);

        let primary_btn = gtk::Button::builder()
            .child(&line)
            .hexpand(true)
            .focus_on_click(false)
            .css_classes(["minga-file-tree-row"])
            .build();

        row_bg.append(&depth_spacer);
        row_bg.append(&chevron_spacer);
        row_bg.append(&chevron_btn);
        row_bg.append(&primary_btn);

        outer.set_child(Some(&row_bg));
        outer.add_overlay(&guides_draw);

        let bound: RefCell<Option<TreeEntryItem>> = RefCell::new(None);
        let edit_state = RefCell::new(None);

        Self {
            outer,
            row_bg,
            depth_spacer,
            guides_draw,
            chevron_spacer,
            chevron_btn,
            primary_btn,
            icon_label,
            name_label,
            edit_entry,
            status_box,
            diag_label,
            dirty_label,
            git_dot,
            bound,
            guides_state,
            edit_state,
            edit_draft: Rc::clone(edit_draft),
        }
    }

    fn wire(self_rc: &Rc<Self>, sink: &IntentSink) {
        // Chevron click: always toggle directory.
        {
            let w = Rc::downgrade(self_rc);
            let sink = sink.clone();
            self_rc.chevron_btn.connect_clicked(move |_| {
                let Some(row) = w.upgrade() else { return };
                let bound = row.bound.borrow();
                let Some(item) = bound.as_ref() else { return };
                let generation = item.generation;
                sink.action(GuiAction::SemanticItemActivate {
                    activation: SemanticActivation::FileTreeToggle,
                    generation,
                    item_id: item.row.id.clone(),
                });
            });
        }

        // Primary row click: toggle directory or open file.
        {
            let w = Rc::downgrade(self_rc);
            let sink = sink.clone();
            self_rc.primary_btn.connect_clicked(move |_| {
                let Some(row) = w.upgrade() else { return };
                let bound = row.bound.borrow();
                let Some(item) = bound.as_ref() else { return };
                if item.row.row_flags & ROW_FLAG_EDITING != 0 {
                    return;
                }
                let generation = item.generation;
                let is_dir = item.row.row_flags & ROW_FLAG_DIR != 0;
                let activation = if is_dir {
                    SemanticActivation::FileTreeToggle
                } else {
                    SemanticActivation::FileTreePrimary
                };
                sink.action(GuiAction::SemanticItemActivate {
                    activation,
                    generation,
                    item_id: item.row.id.clone(),
                });
            });
        }

        for spacer in [&self_rc.depth_spacer, &self_rc.chevron_spacer] {
            let click = gtk::GestureClick::new();
            click.set_button(gdk::BUTTON_PRIMARY);
            let button = self_rc.primary_btn.downgrade();
            click.connect_released(move |gesture, count, _, _| {
                if count == 1
                    && let Some(button) = button.upgrade()
                {
                    gesture.set_state(gtk::EventSequenceState::Claimed);
                    button.emit_clicked();
                }
            });
            spacer.add_controller(click);
        }

        // Right-click opens Act Menu for the row.
        {
            let secondary = gtk::GestureClick::new();
            secondary.set_button(gdk::BUTTON_SECONDARY);
            let w = Rc::downgrade(self_rc);
            let sink = sink.clone();
            secondary.connect_pressed(move |gesture, _, _, _| {
                let Some(row) = w.upgrade() else { return };
                let bound = row.bound.borrow();
                let Some(item) = bound.as_ref() else { return };
                if item.row.row_flags & ROW_FLAG_EDITING != 0 {
                    return;
                }
                gesture.set_state(gtk::EventSequenceState::Claimed);
                let generation = item.generation;
                sink.action(GuiAction::ActMenuTarget(ActMenuTarget::FileTree {
                    generation: u64::from(generation),
                    item_id: item.row.id.clone(),
                }));
            });
            self_rc.outer.add_controller(secondary);
        }

        // Inline edit confirmation (`Return`).
        {
            let w = Rc::downgrade(self_rc);
            let sink = sink.clone();
            self_rc.edit_entry.connect_activate(move |entry| {
                let Some(row) = w.upgrade() else { return };
                let Some(st) = row.edit_state.borrow().as_ref().cloned() else {
                    return;
                };
                if !row
                    .edit_draft
                    .borrow()
                    .as_ref()
                    .is_some_and(|d| d.token == st.token)
                {
                    return;
                }
                let text = entry.text().to_string();
                let commit_text = if st.lossy && text == st.initial_text {
                    String::new()
                } else {
                    text
                };
                sink.action(GuiAction::FileTreeEditConfirm {
                    edit_token: st.token,
                    text: commit_text.into_bytes(),
                });
            });
        }

        // Inline edit Escape key.
        {
            let keys = gtk::EventControllerKey::new();
            keys.set_propagation_phase(gtk::PropagationPhase::Capture);
            let w = Rc::downgrade(self_rc);
            let sink = sink.clone();
            keys.connect_key_pressed(move |_, keyval, _, state| {
                if keyval == gdk::Key::Escape && !state.contains(gdk::ModifierType::SHIFT_MASK) {
                    if let Some(row) = w.upgrade() {
                        row.edit_draft.borrow_mut().take();
                    }
                    sink.action(GuiAction::FileTreeEditCancel);
                    return glib::Propagation::Stop;
                }
                glib::Propagation::Proceed
            });
            self_rc.edit_entry.add_controller(keys);
        }

        // Context Menu key (`Menu` / `Shift+F10`) on focused row button.
        {
            let keys = gtk::EventControllerKey::new();
            let w = Rc::downgrade(self_rc);
            let sink = sink.clone();
            keys.connect_key_pressed(move |_, keyval, _, state| {
                let is_menu_key = keyval == gdk::Key::Menu
                    || (keyval == gdk::Key::F10 && state.contains(gdk::ModifierType::SHIFT_MASK));
                if !is_menu_key {
                    return glib::Propagation::Proceed;
                }
                let Some(row) = w.upgrade() else {
                    return glib::Propagation::Proceed;
                };
                let bound = row.bound.borrow();
                let Some(item) = bound.as_ref() else {
                    return glib::Propagation::Proceed;
                };
                let generation = item.generation;
                sink.action(GuiAction::ActMenuTarget(ActMenuTarget::FileTree {
                    generation: u64::from(generation),
                    item_id: item.row.id.clone(),
                }));
                glib::Propagation::Stop
            });
            self_rc.primary_btn.add_controller(keys);
        }
    }

    fn bind(&self, item: &TreeEntryItem, view_state: &RowViewState) {
        *self.bound.borrow_mut() = Some(item.clone());
        let row = &item.row;
        let is_dir = row.row_flags & ROW_FLAG_DIR != 0;
        let is_expanded = row.row_flags & ROW_FLAG_EXPANDED != 0;
        let is_active =
            (row.row_flags & ROW_FLAG_ACTIVE != 0) && (row.row_flags & ROW_FLAG_EDITING == 0);
        let is_dirty = (row.row_flags & ROW_FLAG_DIRTY != 0) && !is_dir;
        let is_editing = row.row_flags & ROW_FLAG_EDITING != 0;

        self.depth_spacer
            .set_width_request((row_leading_padding_px(row.depth) - spacing::XS as i32).max(0));

        self.chevron_btn.set_visible(is_dir);
        self.chevron_spacer.set_visible(!is_dir);
        toggle_class(
            &self.chevron_btn,
            "minga-file-tree-chevron-animated",
            !reduce_motion(),
        );
        toggle_class(
            &self.chevron_btn,
            "minga-file-tree-chevron-expanded",
            is_expanded,
        );

        // Icon glyph + 24-bit color from BEAM theme palette.
        let icon_text = safe_text(&row.icon);
        self.icon_label.set_label(icon_text.as_ref());
        self.apply_icon_color(row.icon_color);

        if is_editing {
            let lossy = std::str::from_utf8(&row.editing_text).is_err();
            let initial_text = safe_text(&row.editing_text).into_owned();
            *self.edit_state.borrow_mut() = Some(InlineEditState {
                token: row.editing_token,
                initial_text,
                lossy,
            });
            self.name_label.set_visible(false);
            self.status_box.set_visible(false);
            self.edit_entry.set_visible(true);
            if let Some(draft) = self.edit_draft.borrow().as_ref()
                && draft.token == row.editing_token
                && self.edit_entry.buffer() != draft.buffer
            {
                self.edit_entry.set_buffer(&draft.buffer);
                let entry = self.edit_entry.downgrade();
                let draft_slot = Rc::clone(&self.edit_draft);
                let token = draft.token;
                glib::idle_add_local_once(move || {
                    let Some(entry) = entry.upgrade() else { return };
                    let selection = draft_slot
                        .borrow()
                        .as_ref()
                        .filter(|draft| draft.token == token && entry.buffer() == draft.buffer)
                        .map(|draft| draft.selection.get());
                    if let Some((start, end)) = selection
                        && entry.is_mapped()
                    {
                        let _ = entry.grab_focus();
                        entry.select_region(start, end);
                    }
                });
            }
        } else {
            *self.edit_state.borrow_mut() = None;
            self.edit_entry.set_visible(false);
            self.name_label.set_visible(true);
            self.name_label.set_label(safe_text(&row.name).as_ref());

            // Diagnostics, dirty dot, git status dot.
            for class in ALL_DIAG_CLASSES {
                self.diag_label.remove_css_class(class);
            }
            if let Some((sev, count)) = highest_diagnostic(row) {
                self.diag_label.set_label(&diagnostic_text(sev, count));
                let cls = match sev {
                    DiagSeverity::Error => "minga-file-tree-diag-error",
                    DiagSeverity::Warning => "minga-file-tree-diag-warning",
                    DiagSeverity::Info => "minga-file-tree-diag-info",
                    DiagSeverity::Hint => "minga-file-tree-diag-hint",
                };
                self.diag_label.add_css_class(cls);
                self.diag_label.set_visible(true);
            } else {
                self.diag_label.set_visible(false);
            }

            self.dirty_label.set_visible(is_dirty);

            for class in ALL_GIT_CLASSES {
                self.git_dot.remove_css_class(class);
            }
            if let Some(cls) = git_css_class(row.git_status) {
                self.git_dot.add_css_class(cls);
                toggle_class(
                    &self.git_dot,
                    "minga-file-tree-git-dot-conflict",
                    row.git_status == GitStatus::Conflict,
                );
                self.git_dot.set_visible(true);
            } else {
                self.git_dot
                    .remove_css_class("minga-file-tree-git-dot-conflict");
                self.git_dot.set_visible(false);
            }

            let show_status = self.diag_label.is_visible() || is_dirty || self.git_dot.is_visible();
            self.status_box.set_visible(show_status);
        }

        // Heat tint class.
        for class in ALL_HEAT_CLASSES {
            self.row_bg.remove_css_class(class);
        }
        match row.heat_level {
            0 => self.row_bg.add_css_class("minga-file-tree-heat-0"),
            1 => self.row_bg.add_css_class("minga-file-tree-heat-1"),
            3 => self.row_bg.add_css_class("minga-file-tree-heat-3"),
            4 => self.row_bg.add_css_class("minga-file-tree-heat-4"),
            _ => {}
        }

        toggle_class(&self.row_bg, "minga-file-tree-dir", is_dir);
        toggle_class(&self.row_bg, "minga-file-tree-active", is_active);
        toggle_class(&self.row_bg, "minga-file-tree-editing", is_editing);
        toggle_class(&self.guides_draw, "minga-file-tree-active", is_active);

        if is_dir {
            self.primary_btn
                .update_state(&[gtk::accessible::State::Expanded(Some(is_expanded))]);
        } else {
            self.primary_btn.reset_state(gtk::AccessibleState::Expanded);
        }

        let a11y_label = row_accessible_label(row, is_active);
        self.primary_btn
            .update_property(&[gtk::accessible::Property::Label(&a11y_label)]);
        let desc = if is_editing {
            "Type a name and press Enter to confirm or Escape to cancel."
        } else if is_dir {
            if is_expanded {
                "Expanded folder. Press Enter to collapse."
            } else {
                "Collapsed folder. Press Enter to expand."
            }
        } else {
            "Press Enter to open."
        };
        self.primary_btn
            .update_property(&[gtk::accessible::Property::Description(desc)]);

        self.apply_dynamic_state(view_state);
    }

    fn apply_dynamic_state(&self, view_state: &RowViewState) {
        let bound = self.bound.borrow();
        let Some(item) = bound.as_ref() else {
            return;
        };
        let row = &item.row;
        let is_selected = !view_state.selected_id.is_empty() && row.id == view_state.selected_id;
        let is_active =
            (row.row_flags & ROW_FLAG_ACTIVE != 0) && (row.row_flags & ROW_FLAG_EDITING == 0);

        toggle_class(&self.row_bg, "minga-file-tree-selected", is_selected);
        toggle_class(
            &self.row_bg,
            "minga-file-tree-focused",
            is_selected && view_state.focused,
        );
        self.primary_btn
            .update_state(&[gtk::accessible::State::Selected(Some(is_selected))]);

        // Reapply icon color (selected/active rows inherit selection/active foreground).
        if is_selected || is_active {
            self.icon_label.set_attributes(None);
        } else {
            self.apply_icon_color(row.icon_color);
        }

        {
            let mut guides = self.guides_state.borrow_mut();
            guides.guides = row.guides.clone();
            guides.is_selected = is_selected;
            guides.is_active = is_active;
        }
        self.guides_draw.queue_draw();
    }

    fn apply_icon_color(&self, rgb24: u32) {
        if rgb24 == 0 {
            self.icon_label.set_attributes(None);
            return;
        }
        let r = ((rgb24 >> 16) & 0xFF) as u16 * 257;
        let g = ((rgb24 >> 8) & 0xFF) as u16 * 257;
        let b = (rgb24 & 0xFF) as u16 * 257;
        let attrs = pango::AttrList::new();
        attrs.insert(pango::AttrColor::new_foreground(r, g, b));
        self.icon_label.set_attributes(Some(&attrs));
    }

    fn unbind(&self) {
        *self.bound.borrow_mut() = None;
        if self.edit_state.borrow_mut().take().is_some() {
            self.edit_entry
                .set_buffer(&gtk::EntryBuffer::new(None::<&str>));
        }
    }
}

fn rounded_rect(cr: &cairo::Context, x: f64, y: f64, w: f64, h: f64, r: f64) {
    let r = r.min(w / 2.0).min(h / 2.0);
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
        3.0 * std::f64::consts::FRAC_PI_2,
    );
    cr.close_path();
}

struct HeaderWidgets {
    root: gtk::Box,
    project_icon: gtk::Label,
    project_name: gtk::Label,
    branch_box: gtk::Box,
    branch_icon: gtk::Label,
    branch_label: gtk::Label,
    new_file_btn: gtk::Button,
    menu_new_file_btn: gtk::Button,
    close_hint_btn: gtk::Button,
    close_hint_key: gtk::Label,
    close_hint_label: gtk::Label,
    close_hint_id: Rc<RefCell<String>>,
    generation: Rc<Cell<u32>>,
    has_secondary: Cell<bool>,
    allocated_width: Cell<i32>,
}

impl HeaderWidgets {
    fn new(sink: &IntentSink) -> Rc<Self> {
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(spacing::XS as i32)
            .height_request(pane_header::HEIGHT_PX as i32)
            .hexpand(true)
            .css_classes(["minga-file-tree-header"])
            .build();

        let project_icon = gtk::Label::builder()
            .label(PROJECT_GLYPH)
            .single_line_mode(true)
            .css_classes([
                "minga-file-tree-nerd-icon",
                "minga-file-tree-header-icon-glyph",
            ])
            .build();
        project_icon.set_accessible_role(gtk::AccessibleRole::Presentation);

        let project_name = gtk::Label::builder()
            .label("Project")
            .xalign(0.0)
            .ellipsize(pango::EllipsizeMode::End)
            .single_line_mode(true)
            .css_classes(["minga-file-tree-header-title"])
            .build();

        let branch_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(spacing::XS as i32)
            .visible(false)
            .build();
        let branch_icon = gtk::Label::builder()
            .label(BRANCH_GLYPH)
            .single_line_mode(true)
            .css_classes([
                "minga-file-tree-nerd-icon",
                "minga-file-tree-header-branch-icon",
            ])
            .build();
        branch_icon.set_accessible_role(gtk::AccessibleRole::Presentation);
        let branch_label = gtk::Label::builder()
            .xalign(0.0)
            .ellipsize(pango::EllipsizeMode::Middle)
            .single_line_mode(true)
            .css_classes(["minga-file-tree-header-branch"])
            .build();
        branch_box.append(&branch_icon);
        branch_box.append(&branch_label);

        let spacer = gtk::Box::builder().hexpand(true).build();
        spacer.set_accessible_role(gtk::AccessibleRole::Presentation);

        let generation = Rc::new(Cell::new(0u32));

        let new_file_btn = gtk::Button::builder()
            .icon_name("document-new-symbolic")
            .valign(gtk::Align::Center)
            .focus_on_click(false)
            .tooltip_text("New File…")
            .css_classes(["minga-file-tree-header-btn"])
            .build();
        new_file_btn.update_property(&[gtk::accessible::Property::Label("New File")]);
        {
            let sink = sink.clone();
            let current_gen = Rc::clone(&generation);
            new_file_btn.connect_clicked(move |_| {
                sink.action(GuiAction::SemanticItemActivate {
                    activation: SemanticActivation::FileTreeNewFile,
                    generation: current_gen.get(),
                    item_id: Vec::new(),
                });
            });
        }

        // Overflow menu popover.
        let popover_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(spacing::HAIRLINE as i32)
            .css_classes(["minga-composer-menu", "minga-file-tree-menu"])
            .build();

        let more_btn = gtk::MenuButton::builder()
            .icon_name("view-more-symbolic")
            .valign(gtk::Align::Center)
            .focus_on_click(false)
            .tooltip_text("More file tree actions")
            .css_classes(["minga-file-tree-header-more"])
            .build();
        more_btn.update_property(&[gtk::accessible::Property::Label("More file tree actions")]);

        let popover = gtk::Popover::builder()
            .has_arrow(false)
            .child(&popover_box)
            .build();
        more_btn.set_popover(Some(&popover));

        let make_menu_item = |label: &str| {
            let lbl = gtk::Label::builder().label(label).xalign(0.0).build();
            let btn = gtk::Button::builder()
                .child(&lbl)
                .hexpand(true)
                .focus_on_click(false)
                .css_classes(["minga-composer-menu-item"])
                .build();
            btn.update_property(&[gtk::accessible::Property::Label(label)]);
            btn
        };

        let menu_new_file_btn = make_menu_item("New File…");
        menu_new_file_btn.set_visible(false);
        {
            let sink = sink.clone();
            let current_gen = Rc::clone(&generation);
            let pop = popover.downgrade();
            menu_new_file_btn.connect_clicked(move |_| {
                if let Some(p) = pop.upgrade() {
                    p.popdown();
                }
                sink.action(GuiAction::SemanticItemActivate {
                    activation: SemanticActivation::FileTreeNewFile,
                    generation: current_gen.get(),
                    item_id: Vec::new(),
                });
            });
        }

        let menu_new_folder_btn = make_menu_item("New Folder…");
        {
            let sink = sink.clone();
            let current_gen = Rc::clone(&generation);
            let pop = popover.downgrade();
            menu_new_folder_btn.connect_clicked(move |_| {
                if let Some(p) = pop.upgrade() {
                    p.popdown();
                }
                sink.action(GuiAction::SemanticItemActivate {
                    activation: SemanticActivation::FileTreeNewFolder,
                    generation: current_gen.get(),
                    item_id: Vec::new(),
                });
            });
        }

        let menu_refresh_btn = make_menu_item("Refresh");
        {
            let sink = sink.clone();
            let pop = popover.downgrade();
            menu_refresh_btn.connect_clicked(move |_| {
                if let Some(p) = pop.upgrade() {
                    p.popdown();
                }
                sink.action(GuiAction::FileTreeRefresh);
            });
        }

        let menu_collapse_btn = make_menu_item("Collapse All");
        {
            let sink = sink.clone();
            let pop = popover.downgrade();
            menu_collapse_btn.connect_clicked(move |_| {
                if let Some(p) = pop.upgrade() {
                    p.popdown();
                }
                sink.action(GuiAction::FileTreeCollapseAll);
            });
        }

        popover_box.append(&menu_new_file_btn);
        popover_box.append(&menu_new_folder_btn);
        popover_box.append(&menu_refresh_btn);
        popover_box.append(&menu_collapse_btn);

        let close_hint_key = gtk::Label::builder()
            .css_classes(["minga-structured-list-key"])
            .build();
        close_hint_key.set_accessible_role(gtk::AccessibleRole::Presentation);
        let close_hint_label = gtk::Label::builder()
            .css_classes(["minga-file-tree-close-label"])
            .build();
        let close_hint_box = gtk::Box::new(gtk::Orientation::Horizontal, spacing::XS as i32);
        close_hint_box.append(&close_hint_key);
        close_hint_box.append(&close_hint_label);
        let close_hint_btn = gtk::Button::builder()
            .child(&close_hint_box)
            .valign(gtk::Align::Center)
            .focus_on_click(false)
            .visible(false)
            .css_classes(["minga-structured-list-pill"])
            .build();
        close_hint_btn.update_property(&[gtk::accessible::Property::Label("Close file tree")]);
        let close_hint_id = Rc::new(RefCell::new(String::new()));
        {
            let sink = sink.clone();
            let id = Rc::clone(&close_hint_id);
            close_hint_btn.connect_clicked(move |_| {
                let cmd = id.borrow().clone();
                if !cmd.is_empty() {
                    sink.action(GuiAction::ExecuteCommand {
                        name: cmd.into_bytes(),
                    });
                }
            });
        }

        root.append(&project_icon);
        root.append(&project_name);
        root.append(&branch_box);
        root.append(&spacer);
        root.append(&new_file_btn);
        root.append(&more_btn);
        root.append(&close_hint_btn);

        Rc::new(Self {
            root,
            project_icon,
            project_name,
            branch_box,
            branch_icon,
            branch_label,
            new_file_btn,
            menu_new_file_btn,
            close_hint_btn,
            close_hint_key,
            close_hint_label,
            close_hint_id,
            generation,
            has_secondary: Cell::new(false),
            allocated_width: Cell::new(DEFAULT_WIDTH_PX),
        })
    }

    fn apply_width(&self, width: i32) {
        self.allocated_width.set(width);
        let close_reserve = if self.close_hint_btn.is_visible() {
            48
        } else {
            0
        };
        let effective = (width - close_reserve).max(0);
        let show_name = effective >= NARROW_NAME_THRESHOLD_PX;
        let show_secondary_and_new = effective >= NARROW_SECONDARY_THRESHOLD_PX;

        self.project_name.set_visible(show_name);
        self.branch_label
            .set_max_width_chars(if width >= 280 { -1 } else { 9 });
        self.branch_box
            .set_visible(show_secondary_and_new && self.has_secondary.get());
        self.new_file_btn.set_visible(show_secondary_and_new);
        self.menu_new_file_btn.set_visible(!show_secondary_and_new);
    }

    fn update(&self, tree: &GuiFileTree, branch_name: &str) {
        self.generation.set(tree.generation);
        let name = project_name_from_root(&tree.root);
        self.project_name.set_label(&name);

        let state_label = match tree.tree_state {
            TreeState::Loading => Some(("", "Loading")),
            TreeState::Empty => Some(("", "Empty")),
            TreeState::Error => Some(("⚠", "Error")),
            TreeState::Hidden | TreeState::Ready => None,
        };

        let a11y = if !branch_name.is_empty() {
            self.branch_icon.set_label(BRANCH_GLYPH);
            self.branch_icon.set_visible(true);
            self.branch_label.set_label(branch_name);
            self.has_secondary.set(true);
            format!("File tree for {name}, branch {branch_name}")
        } else if let Some((icon, label)) = state_label {
            self.branch_icon.set_label(icon);
            self.branch_icon.set_visible(!icon.is_empty());
            self.branch_label.set_label(label);
            self.has_secondary.set(true);
            format!("File tree for {name}, {label}")
        } else {
            self.has_secondary.set(false);
            format!("File tree for {name}")
        };
        self.project_icon.set_tooltip_text(Some(&name));

        if let Some(hint) = &tree.close_hint {
            let key = safe_text(&hint.key);
            let label = safe_text(&hint.label);
            self.close_hint_key.set_label(key.as_ref());
            self.close_hint_key.set_visible(!key.is_empty());
            self.close_hint_label.set_label(label.as_ref());
            *self.close_hint_id.borrow_mut() = safe_text(&hint.id).into_owned();
            let tip = if key.is_empty() {
                "Close file tree".to_string()
            } else {
                format!("Close file tree ({key})")
            };
            self.close_hint_btn.set_tooltip_text(Some(&tip));
            self.close_hint_btn.set_visible(true);
        } else {
            self.close_hint_id.borrow_mut().clear();
            self.close_hint_btn.set_visible(false);
        }

        self.root
            .update_property(&[gtk::accessible::Property::Label(&a11y)]);
        self.apply_width(self.allocated_width.get());
    }
}

type RowSlot = Rc<RefCell<Option<TreeEntryItem>>>;
type RowWidgetMap = Rc<RefCell<HashMap<usize, (Rc<RowWidgets>, RowSlot)>>>;

/// The native GTK4 File Tree sidebar surface.
pub struct FileTree {
    sink: IntentSink,
    frame: FileTreeFrame,
    header: Rc<HeaderWidgets>,
    divider: gtk::Box,
    list_scroller: gtk::ScrolledWindow,
    list_view: gtk::ListView,
    store: gio::ListStore,
    widgets: RowWidgetMap,
    realized: Rc<RefCell<HashMap<Vec<u8>, usize>>>,
    view_state: Rc<RefCell<RowViewState>>,
    loading_box: gtk::Box,
    loading_spinner: gtk::Spinner,
    empty_scroller: gtk::ScrolledWindow,
    empty_box: gtk::Box,
    error_box: gtk::Box,
    error_subtitle: gtk::Label,
    user_width: Rc<Cell<Option<i32>>>,
    tree_width_cols: Rc<Cell<u16>>,
    edit_draft: SharedEditDraft,
    current: RefCell<Option<(Arc<FileTreeChrome>, String)>>,
    last_revealed: RefCell<Option<(u32, Vec<u8>)>>,
}

impl FileTree {
    pub fn new(sink: IntentSink) -> FileTree {
        let header = HeaderWidgets::new(&sink);

        let store = gio::ListStore::new::<glib::BoxedAnyObject>();
        let selection = gtk::NoSelection::new(Some(store.clone()));
        let factory = gtk::SignalListItemFactory::new();

        let widgets: RowWidgetMap = Rc::new(RefCell::new(HashMap::new()));
        let realized: Rc<RefCell<HashMap<Vec<u8>, usize>>> = Rc::new(RefCell::new(HashMap::new()));
        let view_state = Rc::new(RefCell::new(RowViewState::default()));
        let edit_draft = SharedEditDraft::default();

        {
            let widgets = Rc::clone(&widgets);
            let sink = sink.clone();
            let edit_draft = Rc::clone(&edit_draft);
            factory.connect_setup(move |_, object| {
                let item = object
                    .downcast_ref::<gtk::ListItem>()
                    .expect("file tree list item");
                let rw = Rc::new(RowWidgets::new(&edit_draft));
                RowWidgets::wire(&rw, &sink);
                item.set_selectable(false);
                item.set_activatable(false);
                item.set_focusable(false);
                item.set_child(Some(&rw.outer));
                let key = item.as_ptr() as usize;
                widgets
                    .borrow_mut()
                    .insert(key, (rw, Rc::new(RefCell::new(None))));
            });
        }

        {
            let widgets = Rc::clone(&widgets);
            let realized = Rc::clone(&realized);
            let view_state = Rc::clone(&view_state);
            factory.connect_bind(move |_, object| {
                let item = object
                    .downcast_ref::<gtk::ListItem>()
                    .expect("file tree list item");
                let key = item.as_ptr() as usize;
                let Some(boxed) = item
                    .item()
                    .and_then(|obj| obj.downcast::<glib::BoxedAnyObject>().ok())
                else {
                    return;
                };
                let entry = boxed.borrow::<TreeEntryItem>().clone();
                if let Some((rw, slot)) = widgets.borrow().get(&key) {
                    *slot.borrow_mut() = Some(entry.clone());
                    let vs = view_state.borrow();
                    rw.bind(&entry, &vs);
                    realized.borrow_mut().insert(entry.row.id.clone(), key);
                }
            });
        }

        {
            let widgets = Rc::clone(&widgets);
            let realized = Rc::clone(&realized);
            factory.connect_unbind(move |_, object| {
                let item = object
                    .downcast_ref::<gtk::ListItem>()
                    .expect("file tree list item");
                let key = item.as_ptr() as usize;
                let prev_id = widgets.borrow().get(&key).and_then(|(rw, slot)| {
                    *slot.borrow_mut() = None;
                    let id = rw.bound.borrow().as_ref().map(|e| e.row.id.clone());
                    rw.unbind();
                    id
                });
                if let Some(id) = prev_id {
                    let mut map = realized.borrow_mut();
                    if map.get(&id) == Some(&key) {
                        map.remove(&id);
                    }
                }
            });
        }

        {
            let widgets = Rc::clone(&widgets);
            factory.connect_teardown(move |_, object| {
                let item = object
                    .downcast_ref::<gtk::ListItem>()
                    .expect("file tree list item");
                widgets.borrow_mut().remove(&(item.as_ptr() as usize));
            });
        }

        let list_view = gtk::ListView::new(Some(selection), Some(factory));
        list_view.set_focusable(false);
        list_view.add_css_class("minga-file-tree-list");
        list_view.update_property(&[gtk::accessible::Property::Label("File tree entries")]);

        let list_scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .overlay_scrolling(true)
            .focusable(false)
            .vexpand(true)
            .hexpand(true)
            .visible(false)
            .child(&list_view)
            .build();

        // Loading state.
        let loading_spinner = gtk::Spinner::builder()
            .halign(gtk::Align::Center)
            .spinning(false)
            .build();
        let loading_title = gtk::Label::builder()
            .label("Loading files…")
            .css_classes(["minga-file-tree-state-title"])
            .build();
        let loading_subtitle = gtk::Label::builder()
            .label("Scanning the project tree.")
            .wrap(true)
            .justify(gtk::Justification::Center)
            .css_classes(["minga-file-tree-state-subtitle"])
            .build();
        let loading_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(spacing::MD as i32)
            .valign(gtk::Align::Center)
            .halign(gtk::Align::Center)
            .vexpand(true)
            .hexpand(true)
            .visible(false)
            .css_classes(["minga-file-tree-state"])
            .build();
        loading_box.append(&loading_spinner);
        loading_box.append(&loading_title);
        loading_box.append(&loading_subtitle);

        // Empty state.
        let empty_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(spacing::HAIRLINE as i32)
            .css_classes(["minga-structured-list-empty", "minga-file-tree-empty"])
            .build();
        let empty_scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .focusable(false)
            .vexpand(true)
            .hexpand(true)
            .visible(false)
            .child(&empty_box)
            .build();

        // Error state.
        let error_title = gtk::Label::builder()
            .label("Couldn’t load file tree")
            .css_classes(["minga-file-tree-state-title"])
            .build();
        let error_subtitle = gtk::Label::builder()
            .label("Check project permissions, then refresh.")
            .wrap(true)
            .justify(gtk::Justification::Center)
            .css_classes(["minga-file-tree-state-subtitle"])
            .build();
        let refresh_btn = gtk::Button::builder()
            .label("Refresh")
            .halign(gtk::Align::Center)
            .focus_on_click(false)
            .css_classes(["minga-file-tree-state-btn"])
            .build();
        refresh_btn.update_property(&[gtk::accessible::Property::Label("Refresh")]);
        {
            let sink = sink.clone();
            refresh_btn.connect_clicked(move |_| {
                sink.action(GuiAction::FileTreeRefresh);
            });
        }
        let error_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(spacing::MD as i32)
            .valign(gtk::Align::Center)
            .halign(gtk::Align::Center)
            .vexpand(true)
            .hexpand(true)
            .visible(false)
            .css_classes(["minga-file-tree-state"])
            .build();
        error_box.append(&error_title);
        error_box.append(&error_subtitle);
        error_box.append(&refresh_btn);

        let column = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .hexpand(true)
            .vexpand(true)
            .build();
        column.append(&header.root);
        column.append(&list_scroller);
        column.append(&loading_box);
        column.append(&empty_scroller);
        column.append(&error_box);

        let divider = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .width_request(DIVIDER_WIDTH_PX)
            .vexpand(true)
            .focusable(false)
            .accessible_role(gtk::AccessibleRole::Separator)
            .tooltip_text("Resize sidebar · double-click to reset")
            .css_classes(["minga-sidebar-divider"])
            .build();
        divider.set_cursor_from_name(Some("ew-resize"));
        divider.update_property(&[
            gtk::accessible::Property::Label("Sidebar width"),
            gtk::accessible::Property::Orientation(gtk::Orientation::Vertical),
        ]);

        let row_shell = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .hexpand(true)
            .vexpand(true)
            .build();
        row_shell.append(&column);
        row_shell.append(&divider);

        let frame = FileTreeFrame::new(&row_shell);
        frame.add_css_class("minga-file-tree-sidebar");
        frame.set_visible(false);
        frame.set_can_target(false);

        let user_width = Rc::new(Cell::new(None::<i32>));
        let tree_width_cols = Rc::new(Cell::new(30u16));

        {
            let h = Rc::downgrade(&header);
            frame.set_on_width_change(move |width| {
                let h = h.clone();
                glib::idle_add_local_once(move || {
                    if let Some(h) = h.upgrade() {
                        h.apply_width(width);
                    }
                });
            });
        }

        // Drag sash resize.
        {
            let drag = gtk::GestureDrag::builder().button(1).build();
            let drag_start = Rc::new(Cell::new(None::<(i32, Option<f64>)>));
            let capture = Rc::clone(&drag_start);
            let frame_weak = frame.downgrade();
            drag.connect_drag_begin(move |gesture, _, _| {
                capture.set(frame_weak.upgrade().map(|f| {
                    let start_width = f.width();
                    let surface_x = gesture
                        .current_event()
                        .and_then(|ev| ev.position())
                        .map(|(x, _)| x);
                    (start_width, surface_x)
                }));
            });
            let capture = Rc::clone(&drag_start);
            let frame_weak = frame.downgrade();
            let width_store = Rc::clone(&user_width);
            let cols = Rc::clone(&tree_width_cols);
            drag.connect_drag_update(move |gesture, dx, _| {
                if let Some((f, (start_width, start_x))) = frame_weak.upgrade().zip(capture.get()) {
                    let delta_x = start_x
                        .zip(
                            gesture
                                .current_event()
                                .and_then(|ev| ev.position())
                                .map(|(x, _)| x),
                        )
                        .map_or(dx, |(start, current)| current - start);
                    let next = clamped_width_px(start_width, delta_x, cols.get());
                    width_store.set(Some(next));
                    f.set_desired_width(next);
                }
            });
            let capture = Rc::clone(&drag_start);
            drag.connect_drag_end(move |_, _, _| {
                capture.set(None);
            });
            divider.add_controller(drag);
        }

        // Double-click sash resets to BEAM tree_width.
        {
            let double_click = gtk::GestureClick::builder().button(1).build();
            let width_reset = Rc::clone(&user_width);
            let cols = Rc::clone(&tree_width_cols);
            let frame_weak = frame.downgrade();
            double_click.connect_pressed(move |_, n_press, _, _| {
                if n_press == 2
                    && let Some(f) = frame_weak.upgrade()
                {
                    width_reset.set(None);
                    f.set_desired_width(preferred_width_px(cols.get()));
                }
            });
            divider.add_controller(double_click);
        }

        // Track native GTK focus for focus ring / header underline parity.
        {
            let focus_ctrl = gtk::EventControllerFocus::new();
            focus_ctrl.connect_contains_focus_notify(|controller| {
                if let Some(widget) = controller.widget() {
                    toggle_class(
                        &widget,
                        "minga-file-tree-native-focus",
                        controller.contains_focus(),
                    );
                }
            });
            frame.add_controller(focus_ctrl);
        }

        FileTree {
            sink,
            frame,
            header,
            divider,
            list_scroller,
            list_view,
            store,
            widgets,
            realized,
            view_state,
            loading_box,
            loading_spinner,
            empty_scroller,
            empty_box,
            error_box,
            error_subtitle,
            user_width,
            tree_width_cols,
            edit_draft,
            current: RefCell::new(None),
            last_revealed: RefCell::new(None),
        }
    }

    /// Returns the resize divider widget (for tests).
    pub fn divider(&self) -> gtk::Widget {
        self.divider.clone().upcast()
    }

    /// The focused GTK entry gets keys only while the BEAM owns the same File Tree edit.
    pub fn owns_edit_keyboard(&self, focus: Option<&GuiFocusOwner>) -> bool {
        let Some(GuiFocusOwner {
            responder: 3, // Inline edit responder.
            surface: 5,   // Inline edit surface.
            generation,
            ..
        }) = focus
        else {
            return false;
        };
        self.frame.is_visible()
            && self.widgets.borrow().values().any(|(row, _)| {
                row.edit_state
                    .borrow()
                    .as_ref()
                    .is_some_and(|edit| edit.token == *generation)
                    && WidgetExt::is_visible(&row.edit_entry)
                    && widget_has_focus(row.edit_entry.upcast_ref())
            })
    }

    /// Returns true while any widget inside the File Tree owns GTK keyboard focus.
    pub fn focus_inside(&self) -> bool {
        self.frame.is_visible() && widget_has_focus(self.frame.upcast_ref())
    }

    /// Returns true when the BEAM considers the File Tree focused.
    pub fn beam_focused(&self) -> bool {
        self.view_state.borrow().focused
    }

    /// Moves GTK focus to the first enabled interactive control inside the File Tree.
    pub fn focus_first_control(&self) -> bool {
        if !self.frame.is_visible() {
            return false;
        }
        find_first_focusable_control(self.frame.upcast_ref()).is_some_and(|w| w.grab_focus())
    }

    /// Returns true while the File Tree is visible and holds a focusable interactive control.
    pub fn has_focusable_control(&self) -> bool {
        self.frame.is_visible() && find_first_focusable_control(self.frame.upcast_ref()).is_some()
    }

    fn sync_edit_draft(&self, tree: &GuiFileTree) {
        let editing = tree
            .rows
            .iter()
            .find(|row| row.row_flags & ROW_FLAG_EDITING != 0);
        let mut draft = self.edit_draft.borrow_mut();
        match (editing, draft.as_ref()) {
            (None, _) => *draft = None,
            (Some(row), Some(draft)) if draft.token == row.editing_token => {
                // GTK may reset the selection before unbinding a recycled row.
                if let Some((row, _)) = self
                    .widgets
                    .borrow()
                    .values()
                    .find(|(row, _)| row.edit_entry.buffer() == draft.buffer)
                {
                    let cursor = row.edit_entry.position();
                    draft.selection.set(
                        row.edit_entry
                            .selection_bounds()
                            .unwrap_or((cursor, cursor)),
                    );
                }
            }
            (Some(row), _) => {
                let text = safe_text(&row.editing_text);
                let end = if row.editing_type == EditingType::Rename {
                    rename_select_end_chars(&text)
                } else {
                    text.chars().count() as i32
                };
                *draft = Some(EditDraft {
                    token: row.editing_token,
                    buffer: gtk::EntryBuffer::new(Some(text.as_ref())),
                    selection: Cell::new((0, end)),
                });
            }
        }
    }

    fn clear_empty(&self) {
        while let Some(child) = self.empty_box.first_child() {
            self.empty_box.remove(&child);
        }
    }

    fn populate_empty(&self, tree: &GuiFileTree, empty: Option<&EmptyList>) {
        self.clear_empty();
        let wrapper = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(spacing::XS as i32)
            .build();

        if let Some(empty) = empty {
            let heading = gtk::Label::builder()
                .label(safe_text(&empty.title).as_ref())
                .xalign(0.0)
                .wrap(true)
                .accessible_role(gtk::AccessibleRole::Heading)
                .css_classes(["minga-structured-list-empty-title"])
                .build();
            wrapper.append(&heading);
            if !empty.why.is_empty() {
                let why = gtk::Label::builder()
                    .label(safe_text(&empty.why).as_ref())
                    .xalign(0.0)
                    .wrap(true)
                    .css_classes(["minga-structured-list-empty-why"])
                    .build();
                wrapper.append(&why);
            }
            for (index, action) in empty.actions.iter().enumerate() {
                let selected = index == empty.selected as usize;
                let row_box = gtk::Box::new(gtk::Orientation::Horizontal, spacing::MD as i32);
                if !action.key.is_empty() {
                    let key_lbl = gtk::Label::builder()
                        .label(safe_text(&action.key).as_ref())
                        .css_classes(["minga-structured-list-key"])
                        .build();
                    key_lbl.set_accessible_role(gtk::AccessibleRole::Presentation);
                    row_box.append(&key_lbl);
                }
                let text = safe_text(&action.label).into_owned();
                let lbl = gtk::Label::builder()
                    .label(&text)
                    .xalign(0.0)
                    .hexpand(true)
                    .build();
                row_box.append(&lbl);

                let btn = gtk::Button::builder()
                    .child(&row_box)
                    .hexpand(true)
                    .focus_on_click(false)
                    .css_classes(["minga-structured-list-row"])
                    .build();
                toggle_class(&btn, "minga-structured-list-selected", selected);
                btn.update_state(&[gtk::accessible::State::Selected(Some(selected))]);
                btn.update_property(&[gtk::accessible::Property::Label(&text)]);

                let sink = self.sink.clone();
                let current_gen = tree.generation;
                let action_id = safe_text(&action.id).into_owned();
                btn.connect_clicked(move |_| {
                    sink.action(GuiAction::ExecuteCommand {
                        name: format!("tree_empty_action:{current_gen}:{action_id}").into_bytes(),
                    });
                });
                wrapper.append(&btn);
            }
        } else {
            let heading = gtk::Label::builder()
                .label("No files yet")
                .xalign(0.0)
                .accessible_role(gtk::AccessibleRole::Heading)
                .css_classes(["minga-structured-list-empty-title"])
                .build();
            let why = gtk::Label::builder()
                .label("Create a file or refresh after adding project files.")
                .xalign(0.0)
                .wrap(true)
                .css_classes(["minga-structured-list-empty-why"])
                .build();
            let new_btn = gtk::Button::builder()
                .label("New File…")
                .halign(gtk::Align::Start)
                .focus_on_click(false)
                .css_classes(["minga-file-tree-state-btn"])
                .build();
            new_btn.update_property(&[gtk::accessible::Property::Label("New File")]);
            {
                let sink = self.sink.clone();
                let current_gen = tree.generation;
                new_btn.connect_clicked(move |_| {
                    sink.action(GuiAction::SemanticItemActivate {
                        activation: SemanticActivation::FileTreeNewFile,
                        generation: current_gen,
                        item_id: Vec::new(),
                    });
                });
            }
            wrapper.append(&heading);
            wrapper.append(&why);
            wrapper.append(&new_btn);
        }

        self.empty_box.append(&wrapper);
    }

    fn update_realized_rows(&self, state: &RowViewState) {
        let widgets = self.widgets.borrow();
        let realized = self.realized.borrow();
        for key in realized.values() {
            if let Some((rw, _)) = widgets.get(key) {
                rw.apply_dynamic_state(state);
            }
        }
    }

    fn scroll_to_target(&self, tree: &GuiFileTree, selected_id: &[u8]) {
        if tree.rows.is_empty() {
            return;
        }
        // Prefer scrolling to an active inline edit row, else the selected row.
        let edit_idx = tree
            .rows
            .iter()
            .position(|r| r.row_flags & ROW_FLAG_EDITING != 0);
        let sel_idx = if selected_id.is_empty() {
            None
        } else {
            tree.rows.iter().position(|r| r.id == selected_id)
        };
        let Some(idx) = edit_idx.or(sel_idx) else {
            return;
        };
        let key = (tree.generation, tree.rows[idx].id.clone());
        if self.last_revealed.borrow().as_ref() == Some(&key) {
            return;
        }
        *self.last_revealed.borrow_mut() = Some(key);
        if idx < self.store.n_items() as usize {
            self.list_view
                .scroll_to(idx as u32, gtk::ListScrollFlags::NONE, None);
        }
    }
}

fn find_first_focusable_control(root: &gtk::Widget) -> Option<gtk::Widget> {
    if !root.is_visible() || !root.is_sensitive() {
        return None;
    }
    if (root.is::<gtk::Button>() || root.is::<gtk::MenuButton>()) && root.is_focusable() {
        return Some(root.clone());
    }
    let mut child = root.first_child();
    while let Some(widget) = child {
        if let Some(found) = find_first_focusable_control(&widget) {
            return Some(found);
        }
        child = widget.next_sibling();
    }
    None
}

impl Surface for FileTree {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::FileTree
    }

    fn widget(&self) -> gtk::Widget {
        self.frame.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        let is_active_slot =
            active_leading_sidebar(model.chrome) == Some(LeadingSidebarSlot::FileTree);
        let Some(chrome) = model.chrome.file_tree().filter(|_| is_active_slot) else {
            *self.current.borrow_mut() = None;
            *self.last_revealed.borrow_mut() = None;
            self.edit_draft.borrow_mut().take();
            self.loading_spinner.set_spinning(false);
            self.store.remove_all();
            self.clear_empty();
            self.frame.set_can_target(false);
            self.frame.set_visible(false);
            return;
        };

        let branch_name = model
            .chrome
            .status_bar()
            .and_then(|sb| sb.git.as_ref())
            .map(|git| safe_text(&git.branch).into_owned())
            .unwrap_or_default();

        let prev = self.current.borrow().clone();
        if let Some((prev_chrome, prev_branch)) = &prev
            && prev_chrome.as_ref() == chrome
            && prev_branch == &branch_name
        {
            return;
        }

        let same_tree_arc = prev
            .as_ref()
            .is_some_and(|(prev_chrome, _)| Arc::ptr_eq(&prev_chrome.tree, &chrome.tree));

        let tree = &chrome.tree;
        self.tree_width_cols.set(tree.tree_width);
        let desired_width = self
            .user_width
            .get()
            .unwrap_or_else(|| preferred_width_px(tree.tree_width));
        self.frame.set_desired_width(desired_width);

        toggle_class(&self.frame, "minga-file-tree-focused", chrome.focused);
        self.header.update(tree, &branch_name);

        let next_view_state = RowViewState {
            selected_id: chrome.selected_id.clone(),
            focused: chrome.focused,
        };
        *self.view_state.borrow_mut() = next_view_state.clone();

        if !same_tree_arc || prev.is_none() {
            self.sync_edit_draft(tree);
            if tree.rows.is_empty() && tree.tree_state != TreeState::Ready {
                self.store.remove_all();
                self.list_scroller.set_visible(false);
                match tree.tree_state {
                    TreeState::Loading => {
                        self.empty_scroller.set_visible(false);
                        self.clear_empty();
                        self.error_box.set_visible(false);
                        self.loading_spinner.set_spinning(!reduce_motion());
                        self.loading_box.set_visible(true);
                    }
                    TreeState::Empty => {
                        self.loading_spinner.set_spinning(false);
                        self.loading_box.set_visible(false);
                        self.error_box.set_visible(false);
                        self.populate_empty(tree, tree.empty_list.as_ref());
                        self.empty_scroller.set_visible(true);
                    }
                    TreeState::Error => {
                        self.loading_spinner.set_spinning(false);
                        self.loading_box.set_visible(false);
                        self.empty_scroller.set_visible(false);
                        self.clear_empty();
                        let reason = safe_text(&tree.error_reason);
                        if reason.is_empty() {
                            self.error_subtitle
                                .set_label("Check project permissions, then refresh.");
                        } else {
                            self.error_subtitle.set_label(reason.as_ref());
                        }
                        self.error_box.set_visible(true);
                    }
                    TreeState::Hidden | TreeState::Ready => {}
                }
            } else {
                self.loading_spinner.set_spinning(false);
                self.loading_box.set_visible(false);
                self.empty_scroller.set_visible(false);
                self.clear_empty();
                self.error_box.set_visible(false);
                self.list_scroller.set_visible(true);

                let items: Vec<glib::BoxedAnyObject> = tree
                    .rows
                    .iter()
                    .map(|r| {
                        glib::BoxedAnyObject::new(TreeEntryItem {
                            generation: tree.generation,
                            row: Arc::new(r.clone()),
                        })
                    })
                    .collect();
                self.store.splice(0, self.store.n_items(), &items);
            }
        } else {
            // Selection/focus-only delta (`gui_file_tree_selection`): keep existing rows and re-style realized widgets.
            self.update_realized_rows(&next_view_state);
        }

        self.frame.set_can_target(true);
        self.frame.set_visible(true);
        self.scroll_to_target(tree, &chrome.selected_id);

        *self.current.borrow_mut() = Some((Arc::new(chrome.clone()), branch_name));
    }
}

impl Surface for Rc<FileTree> {
    fn kind(&self) -> SurfaceKind {
        FileTree::kind(self)
    }

    fn widget(&self) -> gtk::Widget {
        FileTree::widget(self)
    }

    fn present(&self, model: Presented<'_>) {
        FileTree::present(self, model);
    }
}

mod split_layout_imp {
    use super::*;

    #[derive(Default)]
    pub struct SidebarSplitLayout {}

    #[glib::object_subclass]
    impl ObjectSubclass for SidebarSplitLayout {
        const NAME: &'static str = "MingaSidebarSplitLayout";
        type Type = super::SidebarSplitLayout;
        type ParentType = gtk::LayoutManager;
    }

    impl ObjectImpl for SidebarSplitLayout {}

    impl LayoutManagerImpl for SidebarSplitLayout {
        fn measure(
            &self,
            widget: &gtk::Widget,
            orientation: gtk::Orientation,
            for_size: i32,
        ) -> (i32, i32, i32, i32) {
            let mut min = 0i32;
            let mut nat = 0i32;
            let mut child = widget.first_child();
            while let Some(c) = child {
                if c.should_layout() {
                    let (c_min, c_nat, _, _) = c.measure(orientation, for_size);
                    if orientation == gtk::Orientation::Horizontal {
                        min += c_min;
                        nat += c_nat;
                    } else {
                        min = min.max(c_min);
                        nat = nat.max(c_nat);
                    }
                }
                child = c.next_sibling();
            }
            (min, nat, -1, -1)
        }

        fn allocate(&self, widget: &gtk::Widget, width: i32, height: i32, _baseline: i32) {
            let mut children = Vec::new();
            let mut child = widget.first_child();
            while let Some(c) = child {
                if c.should_layout() {
                    children.push(c.clone());
                }
                child = c.next_sibling();
            }
            let Some((main, leading)) = children.split_last() else {
                return;
            };
            let mut x = 0i32;
            for sidebar in leading {
                let (s_min, s_nat, _, _) = sidebar.measure(gtk::Orientation::Horizontal, height);
                let remaining = (width - x).max(0);
                let w = presented_leading_width(remaining, s_nat, s_min, CONTENT_MIN_WIDTH_PX)
                    .clamp(0, remaining);
                let _ = sidebar.measure(gtk::Orientation::Vertical, w);
                let transform =
                    gsk::Transform::new().translate(&graphene::Point::new(x as f32, 0.0));
                sidebar.allocate(w, height, -1, Some(transform));
                x += w;
            }
            let main_w = (width - x).max(0);
            let _ = main.measure(gtk::Orientation::Vertical, main_w);
            let transform = gsk::Transform::new().translate(&graphene::Point::new(x as f32, 0.0));
            main.allocate(main_w, height, -1, Some(transform));
        }
    }
}

glib::wrapper! {
    /// Layout manager that preserves editor width (`CONTENT_MIN_WIDTH_PX`) by narrowing the leading sidebar down to its minimum.
    pub struct SidebarSplitLayout(ObjectSubclass<split_layout_imp::SidebarSplitLayout>)
        @extends gtk::LayoutManager;
}

impl SidebarSplitLayout {
    pub fn new() -> Self {
        glib::Object::new()
    }
}

impl Default for SidebarSplitLayout {
    fn default() -> Self {
        Self::new()
    }
}

/// Installs [`SidebarSplitLayout`] onto a horizontal container holding sidebars followed by the editor panes.
pub fn install_sidebar_split_layout(container: &gtk::Box) {
    container.set_layout_manager(Some(SidebarSplitLayout::new()));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn width_calculations_match_sidebar_sizing() {
        assert_eq!(preferred_width_px(0), 240);
        assert_eq!(preferred_width_px(25), 240);
        assert_eq!(preferred_width_px(30), 240);
        assert_eq!(preferred_width_px(40), 320);
        assert_eq!(preferred_width_px(100), 560);

        assert_eq!(max_width_px(30), 360);
        assert_eq!(max_width_px(40), 464);
        assert_eq!(max_width_px(60), 560);

        assert_eq!(clamped_width_px(240, -100.0, 30), 180);
        assert_eq!(clamped_width_px(240, 500.0, 30), 360);

        assert_eq!(presented_leading_width(1200, 240, 140, 280), 240);
        assert_eq!(presented_leading_width(480, 240, 140, 280), 200);
        assert_eq!(presented_leading_width(350, 240, 140, 280), 140);
    }

    #[test]
    fn rename_select_end_chars_picks_stem_and_handles_dotfiles() {
        assert_eq!(rename_select_end_chars("editor.ex"), 6);
        assert_eq!(rename_select_end_chars("foo.bar.rs"), 7);
        assert_eq!(rename_select_end_chars(".gitignore"), 10);
        assert_eq!(rename_select_end_chars("Makefile"), 8);
    }

    #[test]
    fn accessible_label_includes_kind_name_diagnostics_dirty_git_and_active() {
        let row = FileTreeRow {
            row_flags: ROW_FLAG_ACTIVE | ROW_FLAG_DIRTY,
            git_status: GitStatus::Modified,
            diagnostic_error_count: 2,
            name: b"file_tree.rs".to_vec(),
            ..Default::default()
        };
        assert_eq!(
            row_accessible_label(&row, true),
            "File: file_tree.rs, 2 errors, unsaved changes, git modified, current file"
        );

        let dir = FileTreeRow {
            row_flags: ROW_FLAG_DIR,
            git_status: GitStatus::Untracked,
            name: b"surface".to_vec(),
            ..Default::default()
        };
        assert_eq!(
            row_accessible_label(&dir, false),
            "Folder: surface, git untracked"
        );
    }
}
