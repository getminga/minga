//! What the shell keeps beside the committed model: the chrome commands `minga_model::Committed` does not hold, staged with the same frame and published with it.
//!
//! The model holds the windows' rows, the theme and the fonts. A frame also carries each window's gutter, indent guides and text presentation identity, the focus owner, cursor animation, line spacing and the surfaces' payloads. [`Chrome::stage`] builds the chrome a frame leaves from the chrome before it, as `minga_model::frame::validate` builds the model, and refuses the frame when a retained gutter does not match what it retains (`docs/GUI_PROTOCOL.md`, 0x7B). The shell runs it inside `Model::handle_checked`, so a refusal publishes neither the text nor the chrome.
//!
//! A keyframe starts from empty retained chrome, as it starts from no windows; the cursor animation and line spacing, which are settings rather than retained state, are kept until a frame changes them.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::hash::{Hash, Hasher};
use std::sync::Arc;

use minga_model::frame::Fault;
use minga_model::limits::{
    FrameLimits, checked_budget_add, command_staged_bytes, task_review_nodes_staged_bytes,
};
use minga_model::model::{Font, Theme};
use minga_model::{Committed, Frame, FrameEnd};
pub use minga_model::{MAX_FRAME_COMMANDS, MAX_STAGING_BYTES, MAX_WINDOW_ROWS};
use minga_wire::Command;
use minga_wire::generated::enums::{
    AgentQueueAction, BriefMarkdownBlockKind, FrameRejectionReason, GuiPickerLabelStyle,
    GuiPickerRowLayout, StructuredListPlacement, StructuredListSurface, SubagentSettingSource,
};
use minga_wire::generated::messages::{
    AssetPut, AssetRelease, GuiActMenu, GuiAgentChatPaneTarget, GuiAgentQueue, GuiCompletion,
    GuiExtensionOverlay, GuiFocusOwner, GuiGutter, GuiGutterSep, GuiGutterWindow,
    GuiInlineObjectAssets, GuiInlineObjectPreview, GuiMessageImages, GuiNewProjectModal,
    GuiOnboarding, GuiPickerEmpty, GuiPickerHeader, GuiPickerLoadStatus, GuiPickerQuery,
    GuiSearchState, GuiSubagentPeek, GuiSubagentPeekDetails, GuiSurfaceLayout, GuiTaskReview,
    GuiTasksDrawer, GuiWhichKeyPanel, GuiWindowContentAccessibility, GutterDiagnosticMark,
    GutterEntry, GutterReviewMark, KeyHint, NotificationCard, PaneFileIcon, PaneFileIdentity,
    PaneMingaCursor, PaneReviewSource, PickerGroupNotice, PickerItem, PickerItemColumns, PickerKey,
    Rect,
};
use minga_wire::hand::agent_desktop_notification::AgentDesktopNotification;
use minga_wire::hand::application_quit_response::ApplicationQuitResponse;
use minga_wire::hand::clipboard_write::ClipboardTarget;
use minga_wire::hand::gui_agent_chat::AgentChatSection;
use minga_wire::hand::gui_agent_help::GuiAgentHelp;
use minga_wire::hand::gui_config_state::GuiConfigState;
use minga_wire::hand::gui_drop_result::GuiDropResult;
use minga_wire::hand::gui_empty_state::GuiEmptyState;
use minga_wire::hand::gui_extension_runtime::GuiExtensionRuntime;
use minga_wire::hand::gui_file_location_action::GuiFileLocationAction;
use minga_wire::hand::gui_file_tree::TreeState;
use minga_wire::hand::gui_file_tree_selection::GuiFileTreeSelection;
use minga_wire::hand::gui_indent_guides::GuiIndentGuides;
use minga_wire::hand::gui_menu_bar::GuiMenuBar;
use minga_wire::hand::gui_minibuffer::{GuiMinibuffer, MinibufferMode, MinibufferPanel};
use minga_wire::hand::gui_picker_preview::{GuiPickerPreview, PreviewLine};
use minga_wire::hand::gui_picker_selection::GuiPickerSelection;
use minga_wire::hand::gui_request::GuiRequest;
use minga_wire::hand::gui_split_separators::GuiSplitSeparators;
use minga_wire::hand::gui_status_bar::GuiStatusBar;
use minga_wire::hand::presentation_operation::PresentationOperation;
use minga_wire::hand::presentation_target::PresentationTarget;
use minga_wire::hand::rich_lines::{self, Line, SegmentStyle};
use minga_wire::hand::set_cursor_shape::CursorShape;
use minga_wire::hand::set_font::SetFont;
use minga_wire::hand::window_rows::WindowSections;

use crate::authorship::{Authorship, AuthorshipError};
use crate::columns::checked_text;
use crate::gutter::{GutterLayout, LineNumberStyle};
use crate::keys::CommitOwner;
use crate::surface::SurfaceKind;

mod drawers;
mod extensions;
mod popover_cards;
mod shell;
pub use popover_cards::PopoverCardChrome;
use popover_cards::{check_extension_panel_offers, stage_popover_card};
pub use shell::NOTIFICATIONS_VERSION;
mod sidebar;

pub use drawers::StructuredListChrome;
use drawers::{check_structured_list, stage_structured_list};
use shell::{check_config_state, check_empty_state, check_menu_bar, check_notifications, held};
pub use sidebar::FileTreeChrome;
use sidebar::check_file_tree;

const INVALID_ROWS: FrameRejectionReason = FrameRejectionReason::InvalidRetainedRows;

/// One window's committed gutter.
#[derive(Clone, Debug)]
pub struct Gutter {
    pub window: GuiGutterWindow,
    pub layout: GutterLayout,
    /// The source line of the cursor, from the config section; `None` when the gutter sent no config.
    pub cursor_line: Option<u32>,
    pub number_style: LineNumberStyle,
    /// The dense entries or the resident exceptions, by source line. A dense gutter keeps its first entry for each line here.
    pub entries: Arc<HashMap<u32, GutterEntry>>,
    /// A dense gutter's entries in the order sent, one for each of the window's rows, including the blank entries of wrap continuations, virtual lines and blocks; empty for a resident gutter.
    pub dense_entries: Arc<[GutterEntry]>,
    /// `(content_epoch, line_count)` of a resident gutter.
    pub resident: Option<(u32, u32)>,
    pub authorship: Option<Arc<Authorship>>,
    /// The revision of the committed diagnostic overview, which a later retain must name.
    pub overview_revision: Option<u64>,
    /// The committed diagnostic overview's marks, ascending by line: the ones the overview that set `overview_revision` sent, kept by a retain. Empty when there is no overview.
    pub overview_marks: Arc<[GutterDiagnosticMark]>,
    /// The cursor line's diagnostic message (section 0x09), as the BEAM sent it; `None` when the command carried none.
    pub cursor_diagnostic: Option<Box<[u8]>>,
    /// The number-column marks of signed review rows (section 0x0C), keyed by exact row id, in the order sent.
    pub review_marks: Arc<[GutterReviewMark]>,
}

/// What the shell keeps for one window beside its committed content.
#[derive(Clone, Debug, Default)]
pub struct WindowChrome {
    pub gutter: Option<Arc<Gutter>>,
    pub guides: Option<Arc<GuiIndentGuides>>,
    /// The last `gui_text_presentation` identity, which pointer and input method intents name.
    pub presentation_id: Option<u64>,
    /// The local publication that last supplied or removed the model's scroll presentation.
    pub scroll_presentation_revision: u64,
    pub file_identity: Option<PaneFileIdentity>,
    pub file_icon: Option<PaneFileIcon>,
    pub review_source: Option<PaneReviewSource>,
    /// Generation of the last `accessibility` section (0x0C), mirrored in `PaneRowFit` / geometry tracking.
    pub accessibility_generation: u64,
    /// The last whole window command's `accessibility` section (0x0C): its label as sent, its selection ranges and its generation. `None` when that command carried none. An overlay delta (0xA0) changes only [`Self::accessibility_cursor`].
    pub accessibility: Option<Arc<GuiWindowContentAccessibility>>,
    /// The row-local UTF-16 accessibility cursor `(row, utf16)`: the accessibility section's, replaced by each overlay delta. `None` for no accessible cursor.
    pub accessibility_cursor: Option<(u16, u32)>,
    /// The task cursors the pane draws (sections 0x11 and 0x12), primary first. A window content command sets them; a row or viewport delta keeps them unless it carries a cursor section, and an all-zero primary with no list clears them.
    pub minga_cursors: Arc<[PaneMingaCursor]>,
}

/// Default filter placeholder when section `0x0B` (`picker_presentation`) is omitted.
pub const DEFAULT_PICKER_PLACEHOLDER: &str = "Filter…";

/// The committed picker payload retained across deltas until closed or replaced by a keyframe.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PickerChrome {
    pub header: GuiPickerHeader,
    pub query: GuiPickerQuery,
    pub items: Vec<PickerItem>,
    pub mode_prefix: Vec<u8>,
    pub load_status: GuiPickerLoadStatus,
    pub empty: Option<GuiPickerEmpty>,
    pub keys: Vec<PickerKey>,
    pub enter_selects: bool,
    pub hints: Vec<KeyHint>,
    pub selected_item_id: u32,
    pub row_layout: GuiPickerRowLayout,
    pub label_style: GuiPickerLabelStyle,
    pub placeholder: Vec<u8>,
    pub item_columns: Vec<PickerItemColumns>,
    pub group_notices: Vec<PickerGroupNotice>,
}

impl Default for PickerChrome {
    fn default() -> Self {
        Self {
            header: GuiPickerHeader::default(),
            query: GuiPickerQuery::default(),
            items: Vec::new(),
            mode_prefix: Vec::new(),
            load_status: GuiPickerLoadStatus::default(),
            empty: None,
            keys: Vec::new(),
            enter_selects: false,
            hints: Vec::new(),
            selected_item_id: 0,
            row_layout: GuiPickerRowLayout::Inline,
            label_style: GuiPickerLabelStyle::Proportional,
            placeholder: DEFAULT_PICKER_PLACEHOLDER.as_bytes().to_vec(),
            item_columns: Vec::new(),
            group_notices: Vec::new(),
        }
    }
}

/// The committed completion popup, with the selection merged into it since its `gui_completion` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct CompletionChrome {
    /// The command as sent, its `selected_item_id` replaced by a selection merged since.
    pub completion: GuiCompletion,
    /// The documentation of the selected item, from the last selection merged; empty until one is.
    pub documentation: Vec<Line>,
}

/// A `gui_completion_selection` as sent, its documentation decoded.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct CompletionSelection {
    pub generation: u32,
    pub selected_item_id: Vec<u8>,
    pub documentation: Vec<Line>,
}

/// The chrome a published frame left.
#[derive(Clone, Debug, Default)]
pub struct Chrome {
    windows: BTreeMap<u16, WindowChrome>,
    /// Unlike the wire identity, this also advances across a reset probe that keeps the old panes visible.
    publication_revision: u64,
    focus: Option<Arc<GuiFocusOwner>>,
    cursor_animation: Option<bool>,
    /// Line spacing times 100.
    line_spacing: Option<u16>,
    /// The editor cursor shape from `set_cursor_shape`, a setting kept across keyframes until a frame sends it again.
    cursor_shape: Option<CursorShape>,
    /// The last `gui_gutter_sep`: the active gutter's column count and the separator colour.
    gutter_separator: Option<GuiGutterSep>,
    /// The `presentation_target` this frame sent. It names only the frame that carries it, so every frame starts without one.
    presentation_target: Option<PresentationTarget>,
    status_bar: Option<Arc<GuiStatusBar>>,
    search_state: Option<Arc<GuiSearchState>>,
    /// Which surfaces the BEAM last said are open.
    open: BTreeMap<SurfaceKind, bool>,
    which_key_panel: Option<Arc<GuiWhichKeyPanel>>,
    minibuffer: Option<Arc<MinibufferPanel>>,
    picker: Option<Arc<PickerChrome>>,
    /// Identifies the `gui_picker` command `picker` came from: a selection merged into the picker keeps it, a new picker command replaces it.
    picker_command: Option<Arc<()>>,
    /// The `gui_picker_selection` the BEAM sent since the last picker command, whether or not it named a row the picker holds.
    picker_selection: Option<Arc<GuiPickerSelection>>,
    picker_preview: Option<Arc<Vec<PreviewLine>>>,
    last_input_seq: u32,
    tasks_drawer: Option<Arc<GuiTasksDrawer>>,
    surface_layout: Option<Arc<GuiSurfaceLayout>>,
    agent_queue: Option<Arc<GuiAgentQueue>>,
    agent_help: Option<Arc<GuiAgentHelp>>,
    subagent_peek: Option<Arc<GuiSubagentPeek>>,
    subagent_peek_details: Option<Arc<GuiSubagentPeekDetails>>,
    task_review: Option<Arc<GuiTaskReview>>,
    /// Identifies the `gui_task_review` command that sent `task_review`'s nodes: a metadata update merged onto them keeps it, a command that replaces the nodes replaces it.
    task_review_nodes: Option<Arc<()>>,
    agent_pane_target: Option<GuiAgentChatPaneTarget>,
    split_separators: Option<Arc<GuiSplitSeparators>>,
    act_menu: Option<Arc<GuiActMenu>>,
    completion: Option<Arc<CompletionChrome>>,
    /// Identifies the `gui_completion` command `completion` came from: a selection merged into it keeps it, a new completion command replaces it.
    completion_command: Option<Arc<()>>,
    /// The `gui_completion_selection` the BEAM sent since the last completion command, whether or not it landed.
    completion_selection: Option<Arc<CompletionSelection>>,
    file_tree: Option<Arc<FileTreeChrome>>,
    /// The `gui_file_tree_selection` the BEAM sent since the last file tree command, whether or not it landed.
    file_tree_selection: Option<Arc<GuiFileTreeSelection>>,
    sidebar_context: Option<(u64, u64)>,
    structured_lists: BTreeMap<(u8, u64), Arc<StructuredListChrome>>,
    popover_cards: BTreeMap<(u8, u64), Arc<PopoverCardChrome>>,
    /// The cards of the last notification list a frame sent since the last keyframe, oldest first.
    notifications: Option<Arc<[NotificationCard]>>,
    empty_state: Option<Arc<GuiEmptyState>>,
    new_project_modal: Option<Arc<GuiNewProjectModal>>,
    onboarding: Option<Arc<GuiOnboarding>>,
    /// A setting, kept across keyframes until a frame sends it again.
    config_state: Option<Arc<GuiConfigState>>,
    /// A setting, kept across keyframes until a frame sends it again.
    menu_bar: Option<Arc<GuiMenuBar>>,
    extension_overlay: Option<Arc<GuiExtensionOverlay>>,
    /// The committed model's theme, shared with it.
    theme: Theme,
}

/// A command whose effect is outside the model: the window title, the clipboard, the font and so on. One inside a frame runs after the frame is published; one outside a frame runs at once (`CommandDispatcher.swift`, the sanctioned out-of-band commands).
#[derive(Clone, Debug, PartialEq)]
pub enum Effect {
    Title(String),
    WindowBackground(u32),
    Clipboard {
        target: ClipboardTarget,
        text: String,
    },
    Font(SetFont),
    FontFallback(Vec<String>),
    ProtocolError(String),
    QuitResponse(ApplicationQuitResponse),
    AgentDesktopNotification(AgentDesktopNotification),
    NeedsYouCount(u16),
    ResetProbe {
        epoch: u32,
    },
    Shutdown,
    /// A `gui_extension_runtime` message for a frontend extension runtime. Only a published frame delivers one, in the frame's wire order; one outside a frame is ignored, as it always was.
    ExtensionRuntime(GuiExtensionRuntime),
    /// `set_link_cursor`: whether a navigable symbol is under the pointer, so the shell shows the pointing-hand cursor.
    LinkCursor(bool),
    /// `register_font`: a secondary font family under its id, as the committed model holds it (`Font::registered`), so the shell draws spans that name it. One inside a frame is also model state (`Committed::fonts`); one outside a frame is only this effect.
    RegisterFont(Font),
    /// `presentation_operation`: an operation that waits until the shell has presented its target.
    PresentationOperation(PresentationOperation),
    /// `gui_request`: open the native file dialog, whose result echoes `request_id`. The suggested path is outside content, held as sent (`crate::effects::suggested_path`).
    FileDialog(GuiRequest),
    /// `gui_file_location_action`: reveal a path in the file manager or open a terminal there. The path is held as sent; the shell acts only on `crate::effects::file_location_path`.
    FileLocation(GuiFileLocationAction),
    /// `gui_drop_result`: the BEAM's answer to a `drop_files` action. The announcement is display text, held as sent.
    DropResult(GuiDropResult),
    /// `asset_put`: one chunk of a content-addressed binary asset (#5298).
    AssetPut(AssetPut),
    /// `asset_release`: release a content-addressed binary asset from frontend caches (#5298).
    AssetRelease(AssetRelease),
    /// `gui_inline_object_assets`: binds inline objects in one window to their asset hashes and metadata (#5298, #5299).
    InlineObjectAssets(GuiInlineObjectAssets),
    /// `gui_inline_object_preview`: opens (object_id > 0, with focus) or dismisses (object_id == 0) an inline object preview popover (#5298).
    InlineObjectPreview(GuiInlineObjectPreview),
    /// `gui_message_images`: replaces inline image attachment spans and availability for sent transcript (0) or queued (1) messages (#5299).
    MessageImages(GuiMessageImages),
}

/// What a frame leaves: its chrome, and the effects to run once it is published.
#[derive(Clone, Debug, Default)]
pub struct Staged {
    pub chrome: Chrome,
    pub effects: Vec<Effect>,
}

impl Chrome {
    pub fn window(&self, window_id: u16) -> Option<&WindowChrome> {
        self.windows.get(&window_id)
    }

    /// Only the committed shell context may authorize a geometry observation.
    pub fn sidebar_context(&self) -> Option<(u64, u64)> {
        self.sidebar_context
    }

    fn check_sidebar_slots(&self) -> Result<(), FrameRejectionReason> {
        let mut slots = [None; 2];
        let mut focused = false;
        for list in self.structured_lists_for(StructuredListSurface::ExtensionSidebar) {
            if !list.visible() {
                continue;
            }
            let right = list.drawer.placement == StructuredListPlacement::SidebarRight;
            let index = usize::from(right);
            if slots[index].is_some()
                || slots[1 - index] == Some(list.drawer.offer)
                || (focused && list.drawer.focused != 0)
            {
                return Err(FrameRejectionReason::DecodeFailure);
            }
            slots[index] = Some(list.drawer.offer);
            focused |= list.drawer.focused != 0;
        }
        Ok(())
    }

    pub fn focus(&self) -> Option<&GuiFocusOwner> {
        self.focus.as_deref()
    }

    /// Whether `self` and `other` hold the very focus owner one frame committed: a later frame that names the owner again, even unchanged, holds a new one.
    pub fn same_focus_command(&self, other: &Chrome) -> bool {
        same_arc(self.focus.as_ref(), other.focus.as_ref())
    }

    /// Whether `self` and `other` hold the very search state one frame committed: a later frame that sends it again, even unchanged, holds a new one.
    pub fn same_search_state_command(&self, other: &Chrome) -> bool {
        same_arc(self.search_state.as_ref(), other.search_state.as_ref())
    }

    /// Whether `self` and `other` hold the very which-key panel one frame committed, so no frame between them sent it again or hid it.
    pub fn same_which_key_command(&self, other: &Chrome) -> bool {
        same_arc(
            self.which_key_panel.as_ref(),
            other.which_key_panel.as_ref(),
        )
    }

    /// Whether `self` and `other` hold the very minibuffer one frame committed.
    pub fn same_minibuffer_command(&self, other: &Chrome) -> bool {
        same_arc(self.minibuffer.as_ref(), other.minibuffer.as_ref())
    }

    /// Whether `self` and `other` hold the very act menu one frame committed.
    pub fn same_act_menu_command(&self, other: &Chrome) -> bool {
        same_arc(self.act_menu.as_ref(), other.act_menu.as_ref())
    }

    /// Whether `self` and `other` hold the picker of the very same `gui_picker` command. A selection merged into it since does not make it a new command.
    pub fn same_picker_command(&self, other: &Chrome) -> bool {
        same_arc(self.picker_command.as_ref(), other.picker_command.as_ref())
    }

    /// Whether `self` and `other` hold the very `gui_picker_selection` one frame sent.
    pub fn same_picker_selection_command(&self, other: &Chrome) -> bool {
        same_arc(
            self.picker_selection.as_ref(),
            other.picker_selection.as_ref(),
        )
    }

    /// Whether `self` and `other` hold the very picker preview one frame committed.
    pub fn same_picker_preview_command(&self, other: &Chrome) -> bool {
        same_arc(self.picker_preview.as_ref(), other.picker_preview.as_ref())
    }

    /// Whether `self` and `other` hold the very status bar one frame committed: a later frame that sends it again, even unchanged, holds a new one.
    pub fn same_status_bar_command(&self, other: &Chrome) -> bool {
        same_arc(self.status_bar.as_ref(), other.status_bar.as_ref())
    }

    /// Whether `self` and `other` hold the very tasks drawer one frame committed.
    pub fn same_tasks_drawer_command(&self, other: &Chrome) -> bool {
        same_arc(self.tasks_drawer.as_ref(), other.tasks_drawer.as_ref())
    }

    /// Whether `self` and `other` hold the very surface layout one frame committed.
    pub fn same_surface_layout_command(&self, other: &Chrome) -> bool {
        same_arc(self.surface_layout.as_ref(), other.surface_layout.as_ref())
    }

    /// Whether `self` and `other` hold the very agent queue one frame committed.
    pub fn same_agent_queue_command(&self, other: &Chrome) -> bool {
        same_arc(self.agent_queue.as_ref(), other.agent_queue.as_ref())
    }

    /// Whether `self` and `other` hold the very agent help one frame committed.
    pub fn same_agent_help_command(&self, other: &Chrome) -> bool {
        same_arc(self.agent_help.as_ref(), other.agent_help.as_ref())
    }

    /// Whether `self` and `other` hold the very subagent peek one frame committed: a later frame that sends it again, even unchanged, holds a new one.
    pub fn same_subagent_peek_command(&self, other: &Chrome) -> bool {
        same_arc(self.subagent_peek.as_ref(), other.subagent_peek.as_ref())
    }

    pub fn same_subagent_peek_details_command(&self, other: &Chrome) -> bool {
        same_arc(
            self.subagent_peek_details.as_ref(),
            other.subagent_peek_details.as_ref(),
        )
    }

    /// Whether `self` and `other` hold the very task review one frame committed, its metadata included.
    pub fn same_task_review_command(&self, other: &Chrome) -> bool {
        same_arc(self.task_review.as_ref(), other.task_review.as_ref())
    }

    /// Whether `self` and `other` hold the task review nodes of the very same `gui_task_review` command. A metadata update merged onto them since does not make them new nodes.
    pub fn same_task_review_nodes(&self, other: &Chrome) -> bool {
        same_arc(
            self.task_review_nodes.as_ref(),
            other.task_review_nodes.as_ref(),
        )
    }

    /// Whether `self` and `other` hold the completion of the very same `gui_completion` command. A selection merged into it since does not make it a new command.
    pub fn same_completion_command(&self, other: &Chrome) -> bool {
        same_arc(
            self.completion_command.as_ref(),
            other.completion_command.as_ref(),
        )
    }

    /// Whether `self` and `other` hold the very `gui_completion_selection` one frame sent.
    pub fn same_completion_selection_command(&self, other: &Chrome) -> bool {
        same_arc(
            self.completion_selection.as_ref(),
            other.completion_selection.as_ref(),
        )
    }

    /// Whether `self` and `other` hold the file tree of the very same `gui_file_tree` command. A selection merged into it since does not make it a new command.
    pub fn same_file_tree_command(&self, other: &Chrome) -> bool {
        match (self.file_tree.as_deref(), other.file_tree.as_deref()) {
            (Some(a), Some(b)) => Arc::ptr_eq(&a.tree, &b.tree),
            (None, None) => true,
            _ => false,
        }
    }

    /// Whether `self` and `other` hold the very `gui_file_tree_selection` one frame sent.
    pub fn same_file_tree_selection_command(&self, other: &Chrome) -> bool {
        same_arc(
            self.file_tree_selection.as_ref(),
            other.file_tree_selection.as_ref(),
        )
    }

    /// Whether `self` and `other` hold the structured list command of the very frame for `(surface, 0)`.
    pub fn same_structured_list_command(
        &self,
        other: &Chrome,
        surface: StructuredListSurface,
    ) -> bool {
        self.same_structured_list_instance_command(other, surface, 0)
    }

    /// Whether `self` and `other` hold the structured list command of the very frame for `(surface, instance_id)`.
    pub fn same_structured_list_instance_command(
        &self,
        other: &Chrome,
        surface: StructuredListSurface,
        instance_id: u64,
    ) -> bool {
        let key = (surface.to_wire(), instance_id);
        same_arc(
            self.structured_lists.get(&key),
            other.structured_lists.get(&key),
        )
    }

    /// Whether `self` and `other` hold the very structured list rows for `(surface, 0)`.
    pub fn same_structured_list_rows(
        &self,
        other: &Chrome,
        surface: StructuredListSurface,
    ) -> bool {
        self.same_structured_list_instance_rows(other, surface, 0)
    }

    /// Whether `self` and `other` hold the very structured list rows for `(surface, instance_id)`.
    pub fn same_structured_list_instance_rows(
        &self,
        other: &Chrome,
        surface: StructuredListSurface,
        instance_id: u64,
    ) -> bool {
        let key = (surface.to_wire(), instance_id);
        match (
            self.structured_lists.get(&key).map(Arc::as_ref),
            other.structured_lists.get(&key).map(Arc::as_ref),
        ) {
            (Some(a), Some(b)) => a.same_rows(b),
            (None, None) => true,
            _ => false,
        }
    }

    /// Whether `self` and `other` derive from the same replacement for `(surface, instance_id)`.
    pub fn same_structured_list_row_generation(
        &self,
        other: &Chrome,
        surface: StructuredListSurface,
        instance_id: u64,
    ) -> bool {
        let key = (surface.to_wire(), instance_id);
        match (
            self.structured_lists.get(&key).map(Arc::as_ref),
            other.structured_lists.get(&key).map(Arc::as_ref),
        ) {
            (Some(a), Some(b)) => a.same_row_generation(b),
            (None, None) => true,
            _ => false,
        }
    }

    /// Whether `self` and `other` hold the exact same set of structured list instances for `surface` (by `Arc::ptr_eq`).
    pub fn same_structured_lists_surface(
        &self,
        other: &Chrome,
        surface: StructuredListSurface,
    ) -> bool {
        let wire = surface.to_wire();
        let mut left = self.structured_lists.range((wire, 0)..=(wire, u64::MAX));
        let mut right = other.structured_lists.range((wire, 0)..=(wire, u64::MAX));
        loop {
            match (left.next(), right.next()) {
                (Some((lk, lv)), Some((rk, rv))) if lk == rk && Arc::ptr_eq(lv, rv) => continue,
                (None, None) => return true,
                _ => return false,
            }
        }
    }

    /// All committed structured list instances for `surface`, ordered by ascending `instance_id`.
    pub fn structured_lists_for(
        &self,
        surface: StructuredListSurface,
    ) -> impl Iterator<Item = &StructuredListChrome> {
        let wire = surface.to_wire();
        self.structured_lists
            .range((wire, 0)..=(wire, u64::MAX))
            .map(|(_, value)| value.as_ref())
    }

    /// Number of committed structured list instances for `surface`.
    pub fn structured_list_count(&self, surface: StructuredListSurface) -> usize {
        let wire = surface.to_wire();
        self.structured_lists
            .range((wire, 0)..=(wire, u64::MAX))
            .count()
    }

    /// Whether any sidebar other than the file tree is currently open across `StructuredList` sources.
    pub fn sidebar_open(&self) -> bool {
        let structured_observatory = self
            .structured_list(StructuredListSurface::Observatory)
            .is_some_and(StructuredListChrome::visible);
        let structured_extension = self
            .structured_lists_for(StructuredListSurface::ExtensionSidebar)
            .any(StructuredListChrome::visible);

        structured_observatory || structured_extension
    }

    /// The last structured list command that landed for singleton `(surface, 0)`.
    pub fn structured_list(&self, surface: StructuredListSurface) -> Option<&StructuredListChrome> {
        self.structured_list_instance(surface, 0)
    }

    /// The last structured list command that landed for `(surface, instance_id)`.
    pub fn structured_list_instance(
        &self,
        surface: StructuredListSurface,
        instance_id: u64,
    ) -> Option<&StructuredListChrome> {
        self.structured_lists
            .get(&(surface.to_wire(), instance_id))
            .map(Arc::as_ref)
    }

    /// Shared `Arc` handle to the last structured list command for `(surface, instance_id)`.
    pub fn structured_list_arc(
        &self,
        surface: StructuredListSurface,
        instance_id: u64,
    ) -> Option<&Arc<StructuredListChrome>> {
        self.structured_lists.get(&(surface.to_wire(), instance_id))
    }

    /// The last file tree command, hidden or not, with the selections merged into it since.
    pub fn file_tree(&self) -> Option<&FileTreeChrome> {
        self.file_tree.as_deref()
    }

    /// The `gui_file_tree_selection` sent since the last file tree command, as sent.
    pub fn file_tree_selection(&self) -> Option<&GuiFileTreeSelection> {
        self.file_tree_selection.as_deref()
    }

    /// The open completion, with the selection merged into it since its command.
    pub fn completion(&self) -> Option<&CompletionChrome> {
        self.completion.as_deref()
    }

    /// Retain the committed completion without copying its items or documentation.
    pub fn completion_arc(&self) -> Option<Arc<CompletionChrome>> {
        self.completion.clone()
    }

    /// The `gui_completion_selection` sent since the last completion command, as sent.
    pub fn completion_selection(&self) -> Option<&CompletionSelection> {
        self.completion_selection.as_deref()
    }

    pub fn cursor_animation(&self) -> Option<bool> {
        self.cursor_animation
    }

    /// The BEAM's line spacing multiplier, at least 1.
    pub fn line_spacing(&self) -> f64 {
        self.line_spacing
            .map_or(1.0, |x100| (f64::from(x100) / 100.0).max(1.0))
    }

    /// The raw line spacing multiplier times 100 (`100` when unset).
    pub fn line_spacing_x100(&self) -> u16 {
        self.line_spacing.unwrap_or(100)
    }

    pub fn status_bar(&self) -> Option<&GuiStatusBar> {
        self.status_bar.as_deref()
    }

    /// How many tasks need attention, from `gui_status_bar` `0x14` or a `needs_you` modeline segment.
    pub fn needs_you_count(&self) -> u16 {
        self.status_bar
            .as_deref()
            .map_or(0, status_bar_needs_you_count)
    }

    pub fn search_state(&self) -> Option<&GuiSearchState> {
        self.search_state.as_deref()
    }

    /// Whether the BEAM last said `kind` is open.
    pub fn is_open(&self, kind: SurfaceKind) -> bool {
        self.open.get(&kind).copied().unwrap_or(false)
    }

    pub fn which_key_panel(&self) -> Option<&GuiWhichKeyPanel> {
        self.which_key_panel.as_deref()
    }

    pub fn minibuffer(&self) -> Option<&MinibufferPanel> {
        self.minibuffer.as_deref()
    }

    pub fn picker(&self) -> Option<&PickerChrome> {
        self.picker.as_deref()
    }

    /// The `gui_picker_selection` sent since the last picker command, as sent.
    pub fn picker_selection(&self) -> Option<&GuiPickerSelection> {
        self.picker_selection.as_deref()
    }

    pub fn picker_preview(&self) -> Option<&[PreviewLine]> {
        self.picker_preview.as_deref().map(Vec::as_slice)
    }

    pub fn last_input_seq(&self) -> u32 {
        self.last_input_seq
    }

    /// Whether the open picker uses the bottom Switcher drawer presentation (`presentation == 1`).
    pub fn is_switcher_open(&self) -> bool {
        self.is_open(SurfaceKind::Picker)
            && self
                .picker
                .as_deref()
                .is_some_and(|p| p.header.presentation == 1)
    }

    /// Whether the picker's editable query field owns keyboard input (`gui_focus_owner`: `surface == 8 && responder == 1`), not covered by which-key or act menu.
    pub fn picker_query_owns_focus(&self) -> bool {
        self.is_open(SurfaceKind::Picker)
            && self
                .focus
                .as_ref()
                .is_some_and(|f| f.surface == 8 && f.responder == 1)
            && !self.is_open(SurfaceKind::WhichKey)
            && !self.is_open(SurfaceKind::ActMenu)
    }

    pub fn tasks_drawer(&self) -> Option<&GuiTasksDrawer> {
        self.tasks_drawer.as_deref()
    }

    pub fn surface_layout(&self) -> Option<&GuiSurfaceLayout> {
        self.surface_layout.as_deref()
    }

    pub fn task_review(&self) -> Option<&GuiTaskReview> {
        self.task_review.as_deref()
    }

    pub fn task_review_arc(&self) -> Option<&Arc<GuiTaskReview>> {
        self.task_review.as_ref()
    }

    pub fn agent_queue(&self) -> Option<&GuiAgentQueue> {
        self.agent_queue.as_deref()
    }

    pub fn agent_help(&self) -> Option<&GuiAgentHelp> {
        self.agent_help.as_deref()
    }

    pub fn subagent_peek(&self) -> Option<&GuiSubagentPeek> {
        self.subagent_peek.as_deref()
    }

    pub fn subagent_peek_details(&self) -> Option<&GuiSubagentPeekDetails> {
        self.subagent_peek_details.as_deref()
    }

    pub fn agent_pane_target(&self) -> Option<GuiAgentChatPaneTarget> {
        self.agent_pane_target.clone()
    }

    /// The editor cursor shape the last `set_cursor_shape` named, kept across keyframes.
    pub fn cursor_shape(&self) -> Option<CursorShape> {
        self.cursor_shape
    }

    /// The last `gui_gutter_sep` since the last keyframe.
    pub fn gutter_separator(&self) -> Option<&GuiGutterSep> {
        self.gutter_separator.as_ref()
    }

    /// The `presentation_target` the published frame itself sent, or `None` when it sent none.
    pub fn presentation_target(&self) -> Option<&PresentationTarget> {
        self.presentation_target.as_ref()
    }

    /// Every window that holds chrome, by id.
    pub fn windows(&self) -> &BTreeMap<u16, WindowChrome> {
        &self.windows
    }

    pub fn split_separators(&self) -> Option<&GuiSplitSeparators> {
        self.split_separators.as_deref()
    }

    pub fn act_menu(&self) -> Option<&GuiActMenu> {
        self.act_menu.as_deref()
    }

    /// Returns `(window_id, displayed_token)` when the subagent peek composer owns keyboard focus (`surface == 2`, `focused && editing`).
    pub fn active_subagent_peek_insert_target(&self) -> Option<(u16, &[u8])> {
        if !self.focus.as_ref().is_some_and(|f| f.surface == 2) {
            return None;
        }
        let pane = self.subagent_peek.as_deref()?.panes.first()?;
        if pane.flags & 0x03 == 0x03 && pane.window_id != 0 && !pane.token.is_empty() {
            Some((pane.window_id, pane.token.as_slice()))
        } else {
            None
        }
    }

    /// Who owns input method text now, from the committed focus owner (`IMEComposition.CommitOwner`).
    pub fn commit_owner(&self) -> CommitOwner {
        match self.focus.as_deref() {
            None => CommitOwner::Unknown,
            Some(focus) if focus.surface == 0 => {
                let window_id = u16::try_from(focus.window_id).ok();
                let presentation_id = window_id
                    .and_then(|id| self.window(id))
                    .and_then(|w| w.presentation_id);
                CommitOwner::Document {
                    window_id,
                    presentation_id,
                }
            }
            Some(focus) if focus.surface == 16 => {
                if let Some(menu) = self.act_menu.as_deref()
                    && menu.visible != 0
                    && menu.bound_keys != 0
                {
                    CommitOwner::ActMenuBound {
                        offer_id: menu.offer_id,
                    }
                } else {
                    CommitOwner::Other
                }
            }
            Some(_) => {
                if let Some((window_id, token)) = self.active_subagent_peek_insert_target() {
                    let mut hasher = std::collections::hash_map::DefaultHasher::new();
                    token.hash(&mut hasher);
                    CommitOwner::SubagentPeek {
                        window_id,
                        token_hash: hasher.finish(),
                    }
                } else {
                    CommitOwner::Other
                }
            }
        }
    }

    /// Returns the last placement rect for `surface_id` in the published `gui_surface_layout`.
    pub fn surface_rect(&self, surface_id: u16) -> Option<Rect> {
        self.surface_layout
            .as_deref()?
            .placements
            .as_deref()?
            .iter()
            .rev()
            .find(|placement| placement.surface_id == surface_id)
            .map(|placement| placement.rect.clone())
    }

    /// The surfaces that are open, in [`SurfaceKind`] order.
    pub fn open_surfaces(&self) -> impl Iterator<Item = SurfaceKind> + '_ {
        self.open
            .iter()
            .filter_map(|(kind, open)| open.then_some(*kind))
    }

    /// Bitmask of open surfaces, indexed by [`SurfaceKind::bit`].
    pub fn open_surfaces_mask(&self) -> u32 {
        self.open_surfaces()
            .fold(0u32, |mask, kind| mask | kind.bit())
    }

    /// The chrome `frame` leaves on top of this one, given `next`, the model the frame leaves, or the reason the frame is rejected.
    pub fn stage(&self, next: &Committed, frame: &Frame<'_>) -> Result<Staged, Fault> {
        self.stage_with_limits(next, frame, FrameLimits::DEFAULT)
    }

    fn stage_with_limits(
        &self,
        next: &Committed,
        frame: &Frame<'_>,
        limits: FrameLimits,
    ) -> Result<Staged, Fault> {
        precheck_frame_limits(self.task_review.as_deref(), next, frame, limits)?;
        let keyframe = frame.is_keyframe();
        let previous_needs_you = self.needs_you_count();
        let mut chrome = if keyframe {
            Chrome {
                cursor_animation: self.cursor_animation,
                line_spacing: self.line_spacing,
                cursor_shape: self.cursor_shape,
                config_state: self.config_state.clone(),
                menu_bar: self.menu_bar.clone(),
                ..Chrome::default()
            }
        } else {
            self.clone()
        };
        if let FrameEnd::Commit(commit) = frame.end {
            chrome.last_input_seq = commit.input_seq;
        }
        chrome.presentation_target = None;
        chrome.publication_revision = self.publication_revision.wrapping_add(1);
        let mut effects = Vec::new();
        let mut gutters_seen = HashSet::new();
        for command in frame.commands {
            match command {
                Command::GuiGutter(gutter) => {
                    let window_id = gutter.window.as_ref().ok_or(INVALID_ROWS)?.window_id;
                    if !gutters_seen.insert(window_id) {
                        return Err(INVALID_ROWS.into());
                    }
                    // A retain is always against the published gutter, never one the same frame staged.
                    let previous = if keyframe {
                        None
                    } else {
                        self.windows
                            .get(&window_id)
                            .and_then(|w| w.gutter.as_deref())
                    };
                    let staged = stage_gutter(previous, gutter, next)?;
                    chrome.windows.entry(window_id).or_default().gutter = Some(Arc::new(staged));
                }
                Command::GuiIndentGuides(guides) => {
                    chrome.windows.entry(guides.window_id).or_default().guides =
                        Some(Arc::new(guides.clone()));
                }
                Command::GuiTextPresentation(presentation) => {
                    chrome
                        .windows
                        .entry(presentation.window_id)
                        .or_default()
                        .presentation_id = Some(presentation.presentation_id);
                }
                Command::GuiFocusOwner(owner) => {
                    check_focus_owner(owner)?;
                    chrome.focus = Some(Arc::new(owner.clone()));
                }
                Command::GuiCursorAnimation(animation) => {
                    chrome.cursor_animation = Some(animation.enabled)
                }
                Command::GuiLineSpacing(spacing) => {
                    chrome.line_spacing = Some(spacing.spacing_x100)
                }
                Command::SetCursorShape(shape) => chrome.cursor_shape = Some(shape.shape),
                Command::GuiGutterSep(separator) => {
                    chrome.gutter_separator = Some(separator.clone())
                }
                Command::PresentationTarget(target) => {
                    chrome.presentation_target = Some(target.clone())
                }
                Command::GuiStatusBar(bar) => {
                    check_status_bar(bar)?;
                    chrome.status_bar = Some(Arc::new(bar.clone()));
                }
                Command::GuiSearchState(search) => {
                    if search.status > MAX_SEARCH_STATUS
                        || std::str::from_utf8(&search.query).is_err()
                    {
                        return Err(FrameRejectionReason::DecodeFailure.into());
                    }
                    chrome.search_state = Some(Arc::new(search.clone()));
                }
                Command::GuiWhichKeyPanel(panel) => {
                    if panel.visible > 1 {
                        return Err(FrameRejectionReason::DecodeFailure.into());
                    }
                    if panel.visible == 0 {
                        chrome.open.insert(SurfaceKind::WhichKey, false);
                        chrome.which_key_panel = None;
                    } else {
                        chrome.open.insert(SurfaceKind::WhichKey, true);
                        chrome.which_key_panel = Some(Arc::new(panel.clone()));
                    }
                }
                Command::GuiMinibuffer(minibuffer) => match minibuffer {
                    GuiMinibuffer::Hidden => {
                        chrome.open.insert(SurfaceKind::Minibuffer, false);
                        chrome.minibuffer = None;
                    }
                    GuiMinibuffer::Visible(panel) => {
                        chrome.open.insert(SurfaceKind::Minibuffer, true);
                        chrome.minibuffer = Some(Arc::new(panel.clone()));
                    }
                },
                Command::GuiPicker(picker) => {
                    let open = picker.header.as_ref().is_some_and(|h| h.visible != 0);
                    chrome.picker_selection = None;
                    if !open {
                        chrome.open.insert(SurfaceKind::Picker, false);
                        chrome.picker = None;
                        chrome.picker_command = None;
                        chrome.picker_preview = None;
                    } else {
                        let mut header = picker.header.clone().unwrap_or_default();
                        let items = picker.items.clone().unwrap_or_default();
                        if items.is_empty() {
                            header.selected_index = 0;
                        } else {
                            let max_idx = items.len().saturating_sub(1) as u16;
                            header.selected_index = header.selected_index.min(max_idx);
                        }
                        let selected_item_id = items
                            .get(usize::from(header.selected_index))
                            .map_or(0, |it| it.activation_id);
                        let hints = picker
                            .hints
                            .clone()
                            .or_else(|| picker.empty.as_ref().map(|e| e.hints.clone()))
                            .unwrap_or_default();
                        let (row_layout, label_style, placeholder) =
                            match picker.picker_presentation.as_ref() {
                                Some(presentation) => (
                                    presentation.row_layout,
                                    presentation.label_style,
                                    if presentation.placeholder.is_empty() {
                                        DEFAULT_PICKER_PLACEHOLDER.as_bytes().to_vec()
                                    } else {
                                        presentation.placeholder.clone()
                                    },
                                ),
                                None => (
                                    GuiPickerRowLayout::Inline,
                                    GuiPickerLabelStyle::Proportional,
                                    DEFAULT_PICKER_PLACEHOLDER.as_bytes().to_vec(),
                                ),
                            };
                        chrome.open.insert(SurfaceKind::Picker, true);
                        chrome.picker = Some(Arc::new(PickerChrome {
                            header,
                            query: picker.query.clone().unwrap_or_default(),
                            items,
                            mode_prefix: picker
                                .mode_prefix
                                .as_ref()
                                .map_or_else(Vec::new, |m| m.text.clone()),
                            load_status: picker.load_status.clone().unwrap_or_default(),
                            empty: picker.empty.clone(),
                            keys: picker.keys.clone().unwrap_or_default(),
                            enter_selects: picker
                                .enter_selection
                                .as_ref()
                                .is_some_and(|e| e.selects != 0),
                            hints,
                            selected_item_id,
                            row_layout,
                            label_style,
                            placeholder,
                            item_columns: picker.item_columns.clone().unwrap_or_default(),
                            group_notices: picker.group_notices.clone().unwrap_or_default(),
                        }));
                        chrome.picker_command = Some(Arc::new(()));
                    }
                }
                Command::GuiPickerSelection(selection) => {
                    chrome.picker_selection = Some(Arc::new(selection.clone()));
                    if let Some(current) = chrome.picker.as_deref()
                        && selection.activation_generation != 0
                        && selection.activation_generation == current.header.activation_generation
                        && let Some(idx) = current
                            .items
                            .iter()
                            .position(|item| item.activation_id == selection.selected_item_id)
                    {
                        let mut updated = current.clone();
                        updated.header.selected_index = idx as u16;
                        updated.selected_item_id = selection.selected_item_id;
                        chrome.picker = Some(Arc::new(updated));
                    }
                }
                Command::GuiPickerPreview(preview) => match preview {
                    GuiPickerPreview::Hidden => {
                        chrome.picker_preview = None;
                    }
                    GuiPickerPreview::Visible(lines) => {
                        chrome.picker_preview = Some(Arc::new(lines.clone()));
                    }
                },
                Command::GuiTasksDrawer(drawer) => {
                    let open = drawer.visible != 0;
                    chrome.open.insert(SurfaceKind::TasksDrawer, open);
                    chrome.tasks_drawer = open.then(|| Arc::new(drawer.clone()));
                }
                Command::GuiActMenu(menu) => {
                    check_act_menu(menu)?;
                    let open = menu.visible != 0;
                    chrome.open.insert(SurfaceKind::ActMenu, open);
                    chrome.act_menu = open.then(|| Arc::new(menu.clone()));
                }
                Command::GuiSurfaceLayout(layout) => {
                    chrome.surface_layout = Some(Arc::new(layout.clone()));
                }
                Command::GuiAgentQueue(queue) => {
                    check_agent_queue(queue)?;
                    let open = queue.visible != 0;
                    chrome.open.insert(SurfaceKind::AgentQueue, open);
                    chrome.agent_queue = open.then(|| Arc::new(queue.clone()));
                }
                Command::GuiAgentHelp(help) => match help {
                    GuiAgentHelp::Hidden => {
                        chrome.open.insert(SurfaceKind::AgentHelp, false);
                        chrome.agent_help = None;
                    }
                    GuiAgentHelp::Visible(_) => {
                        chrome.open.insert(SurfaceKind::AgentHelp, true);
                        chrome.agent_help = Some(Arc::new(help.clone()));
                    }
                },
                Command::GuiSubagentPeek(peek) => {
                    let open = !peek.panes.is_empty() || !peek.steps.is_empty();
                    let keep_details = peek
                        .panes
                        .first()
                        .zip(chrome.subagent_peek_details.as_deref())
                        .is_some_and(|(pane, details)| {
                            details.window_id == pane.window_id && details.token == pane.token
                        });
                    if !open || !keep_details {
                        chrome.subagent_peek_details = None;
                    }
                    chrome.open.insert(SurfaceKind::SubagentPeek, open);
                    chrome.subagent_peek = open.then(|| Arc::new(peek.clone()));
                }
                Command::GuiSubagentPeekDetails(details) => {
                    check_subagent_peek_details(details)?;
                    let matches_pane = chrome
                        .subagent_peek
                        .as_deref()
                        .and_then(|peek| peek.panes.first())
                        .is_some_and(|pane| {
                            pane.window_id == details.window_id && pane.token == details.token
                        });
                    if matches_pane {
                        chrome.subagent_peek_details = Some(Arc::new(details.clone()));
                    }
                }
                Command::GuiTaskReview(review) => {
                    check_task_review_command(review)?;
                    if review.generation == 0 {
                        chrome.open.insert(SurfaceKind::TaskReview, false);
                        chrome.task_review = None;
                        chrome.task_review_nodes = None;
                    } else if review.replace_nodes != 0 {
                        check_task_review_nodes(review)?;
                        chrome.open.insert(SurfaceKind::TaskReview, true);
                        chrome.task_review = Some(Arc::new(review.clone()));
                        chrome.task_review_nodes = Some(Arc::new(()));
                    } else {
                        let Some(prev) = chrome.task_review.as_ref().filter(|prev| {
                            prev.window_id == review.window_id
                                && prev.generation == review.generation
                                && review.nodes.is_empty()
                        }) else {
                            return Err(Fault::MissingReference {
                                window_id: review.window_id,
                            });
                        };
                        let mut merged = review.clone();
                        merged.nodes = prev.nodes.clone();
                        merged.replace_nodes = 1;
                        check_task_review_nodes(&merged)?;
                        chrome.open.insert(SurfaceKind::TaskReview, true);
                        chrome.task_review = Some(Arc::new(merged));
                    }
                }
                Command::GuiWindowContent(content) => {
                    if let Some(header) = content.header.as_ref() {
                        apply_window_sections(
                            chrome.windows.entry(header.window_id).or_default(),
                            &content.sections,
                            true,
                            chrome.publication_revision,
                        );
                    }
                }
                Command::GuiWindowViewportDelta(delta) => {
                    if let Some(header) = delta.header.as_ref() {
                        apply_window_sections(
                            chrome.windows.entry(header.window_id).or_default(),
                            &delta.sections,
                            false,
                            chrome.publication_revision,
                        );
                    }
                }
                Command::GuiWindowRowsDelta(delta) => {
                    if let Some(header) = delta.header.as_ref() {
                        apply_window_sections(
                            chrome.windows.entry(header.window_id).or_default(),
                            &delta.sections,
                            false,
                            chrome.publication_revision,
                        );
                    }
                }
                Command::GuiWindowOverlayDelta(delta) => {
                    // The model refuses an overlay delta for a window the frame does not hold, so the entry exists by the time this frame publishes.
                    chrome
                        .windows
                        .entry(delta.window_id)
                        .or_default()
                        .accessibility_cursor =
                        accessible_cursor(delta.cursor_row, delta.accessibility_cursor_utf16);
                }
                Command::GuiAgentChat(chat) => {
                    let mut pane_target = None;
                    let mut visible = false;
                    for section in &chat.sections {
                        match section {
                            AgentChatSection::Header(h) => visible = h.visible != 0,
                            AgentChatSection::PaneTarget(target) => {
                                pane_target = Some(target.clone())
                            }
                            _ => {}
                        }
                    }
                    chrome.agent_pane_target = if visible { pane_target } else { None };
                    if let Some((kind, open)) = SurfaceKind::of(command)
                        && let Some(open) = open
                    {
                        chrome.open.insert(kind, open);
                    }
                }
                Command::GuiSplitSeparators(separators) => {
                    chrome.split_separators = Some(Arc::new(separators.clone()));
                }
                Command::GuiCompletion(completion) => {
                    let open = completion.visible != 0;
                    chrome.open.insert(SurfaceKind::Completion, open);
                    chrome.completion_selection = None;
                    chrome.completion = open.then(|| {
                        Arc::new(CompletionChrome {
                            completion: completion.clone(),
                            documentation: Vec::new(),
                        })
                    });
                    chrome.completion_command = open.then(|| Arc::new(()));
                }
                Command::GuiCompletionSelection(selection) => {
                    // The protocol requires UTF-8 for every text field, and the shell matches the id against item ids.
                    if !is_utf8(&selection.selected_item_id) {
                        return Err(FrameRejectionReason::DecodeFailure.into());
                    }
                    let documentation = if selection.documentation.is_empty() {
                        Vec::new()
                    } else {
                        rich_lines::decode_lines(&selection.documentation)
                            .map_err(|_| FrameRejectionReason::DecodeFailure)?
                    };
                    check_rich_lines(&documentation)?;
                    let selection = CompletionSelection {
                        generation: selection.generation,
                        selected_item_id: selection.selected_item_id.clone(),
                        documentation,
                    };
                    if let Some(current) = chrome.completion.as_deref()
                        && current.completion.generation == selection.generation
                        && current
                            .completion
                            .items
                            .iter()
                            .any(|item| item.id == selection.selected_item_id)
                    {
                        let mut merged = current.clone();
                        merged.completion.selected_item_id = selection.selected_item_id.clone();
                        merged.documentation = selection.documentation.clone();
                        chrome.completion = Some(Arc::new(merged));
                    }
                    chrome.completion_selection = Some(Arc::new(selection));
                }
                Command::GuiFileTree(tree) => {
                    check_file_tree(tree)?;
                    chrome
                        .open
                        .insert(SurfaceKind::FileTree, tree.tree_state != TreeState::Hidden);
                    chrome.file_tree = Some(Arc::new(FileTreeChrome::new(tree)));
                    chrome.file_tree_selection = None;
                }
                Command::GuiFileTreeSelection(selection) => {
                    if let Some(merged) = chrome
                        .file_tree
                        .as_deref()
                        .and_then(|tree| tree.merging(selection))
                    {
                        chrome.file_tree = Some(Arc::new(merged));
                    }
                    chrome.file_tree_selection = Some(Arc::new(selection.clone()));
                }
                Command::GuiSidebarLayoutContext(context) => {
                    chrome.sidebar_context = Some((context.window_token, context.layout_epoch));
                }
                Command::GuiStructuredList(list) => {
                    check_structured_list(list)?;
                    if list.placement == StructuredListPlacement::SidebarRight
                        && list.surface_id != StructuredListSurface::ExtensionSidebar
                    {
                        return Err(FrameRejectionReason::DecodeFailure.into());
                    }
                    if list.surface_id == StructuredListSurface::ExtensionSidebar
                        && list.offer != 0
                        && list.replace_rows != 1
                        && !chrome
                            .structured_list_instance(list.surface_id, list.instance_id)
                            .is_some_and(|prior| {
                                prior.drawer.placement == list.placement
                                    && prior.drawer.offer == list.offer
                            })
                    {
                        return Err(INVALID_ROWS.into());
                    }
                    let key = (list.surface_id.to_wire(), list.instance_id);
                    if list.offer == 0 && list.surface_id == StructuredListSurface::ExtensionSidebar
                    {
                        chrome.structured_lists.remove(&key);
                    } else {
                        let next_list =
                            stage_structured_list(chrome.structured_lists.get(&key), list)?;
                        let open = next_list.visible();
                        chrome.structured_lists.insert(key, next_list);
                        match list.surface_id {
                            StructuredListSurface::Diagnostics => {
                                chrome.open.insert(SurfaceKind::DiagnosticsDrawer, open);
                            }
                            StructuredListSurface::Quickfix => {
                                chrome.open.insert(SurfaceKind::QuickfixDrawer, open);
                            }
                            StructuredListSurface::Output => {
                                chrome.open.insert(SurfaceKind::OutputDrawer, open);
                            }
                            StructuredListSurface::InstallOutput => {
                                chrome.open.insert(SurfaceKind::InstallOutputDrawer, open);
                            }
                            StructuredListSurface::SnapshotDrawer => {
                                chrome.open.insert(SurfaceKind::SnapshotDrawer, open);
                            }
                            StructuredListSurface::EditTimeline => {
                                chrome.open.insert(SurfaceKind::EditTimeline, open);
                            }
                            // Sidebar surfaces update SurfaceKind::Sidebar via sidebar_open() below.
                            _ => {}
                        }
                    }
                    if matches!(
                        list.surface_id,
                        StructuredListSurface::Observatory
                            | StructuredListSurface::ExtensionSidebar
                    ) {
                        let open = chrome.sidebar_open();
                        chrome.open.insert(SurfaceKind::Sidebar, open);
                    }
                }
                Command::GuiPopoverCard(card) => {
                    stage_popover_card(&mut chrome, card)?;
                }
                Command::GuiNotifications(notifications) => {
                    check_notifications(notifications)?;
                    chrome.open.insert(
                        SurfaceKind::Notifications,
                        !notifications.notifications.is_empty(),
                    );
                    chrome.notifications = Some(Arc::from(notifications.notifications.as_slice()));
                }
                Command::GuiEmptyState(state) => {
                    check_empty_state(state)?;
                    chrome.open.insert(
                        SurfaceKind::EmptyState,
                        matches!(state, GuiEmptyState::Visible(_)),
                    );
                    chrome.empty_state = held(state);
                }
                Command::GuiNewProjectModal(modal) => {
                    chrome.new_project_modal = held(modal);
                }
                Command::GuiOnboarding(onboarding) => {
                    chrome.onboarding = held(onboarding);
                }
                Command::GuiConfigState(state) => {
                    check_config_state(state)?;
                    chrome.config_state = held(state);
                }
                Command::GuiMenuBar(bar) => {
                    check_menu_bar(bar)?;
                    chrome.menu_bar = held(bar);
                }
                Command::GuiExtensionOverlay(overlay) => {
                    chrome.extension_overlay = held(overlay);
                    let open = chrome.extension_open();
                    chrome.open.insert(SurfaceKind::Extension, open);
                }
                Command::GuiExtensionRuntime(message) => {
                    effects.push(Effect::ExtensionRuntime(message.clone()));
                }
                other => {
                    if let Some((kind, open)) = SurfaceKind::of(other) {
                        if let Some(open) = open {
                            chrome.open.insert(kind, open);
                        }
                    } else if let Some(effect) = effect_of(other) {
                        effects.push(effect);
                    }
                }
            }
        }
        chrome.check_sidebar_slots()?;
        check_extension_panel_offers(&chrome)?;
        chrome.check_snapshot_drawer_stage()?;
        chrome.theme = next.theme().clone();
        // Chrome for a window the model no longer holds goes with it.
        chrome
            .windows
            .retain(|window_id, _| next.window(*window_id).is_some());
        let next_needs_you = chrome.needs_you_count();
        if next_needs_you != previous_needs_you {
            effects.push(Effect::NeedsYouCount(next_needs_you));
        }
        Ok(Staged { chrome, effects })
    }

    // Install Output and a registered snapshot share one drawer slot. Check
    // the finished stage, since deltas can retain either drawer or either half
    // of the 0xAA owner and surface-8 focus publication from their base.
    fn check_snapshot_drawer_stage(&self) -> Result<(), FrameRejectionReason> {
        let snapshot = self
            .structured_list(StructuredListSurface::SnapshotDrawer)
            .filter(|list| list.visible());
        let installer = self
            .structured_list(StructuredListSurface::InstallOutput)
            .is_some_and(|list| list.visible());
        let owner = self
            .focus()
            .is_some_and(|focus| focus.surface == SNAPSHOT_DRAWER_FOCUS);
        if (snapshot.is_some() && installer)
            || owner != snapshot.is_some_and(|list| list.drawer.focused != 0)
            || (owner
                && (self.act_menu.is_some()
                    || self.picker.is_some()
                    || self
                        .minibuffer
                        .as_deref()
                        .is_some_and(|panel| panel.mode != MinibufferMode::DescribeKey)
                    || self
                        .search_state
                        .as_deref()
                        .is_some_and(|search| search.active != 0)
                    || self
                        .new_project_modal
                        .as_deref()
                        .is_some_and(|modal| modal.visible != 0)
                    || self
                        .onboarding
                        .as_deref()
                        .is_some_and(|modal| modal.visible != 0)))
        {
            return Err(FrameRejectionReason::DecodeFailure);
        }
        Ok(())
    }
}

fn precheck_frame_limits(
    previous_review: Option<&GuiTaskReview>,
    next: &Committed,
    frame: &Frame<'_>,
    limits: FrameLimits,
) -> Result<(), FrameRejectionReason> {
    if frame.commands.len() > limits.commands {
        return Err(FrameRejectionReason::ResourcePolicy);
    }
    for window in next.windows().values() {
        if window.store().len() > limits.window_rows {
            return Err(FrameRejectionReason::ResourcePolicy);
        }
    }
    let mut active_review = if frame.is_keyframe() {
        None
    } else {
        previous_review.map(|review| {
            (
                review.window_id,
                review.generation,
                review.nodes.len(),
                task_review_nodes_staged_bytes(&review.nodes),
            )
        })
    };
    let mut staged_bytes: usize = 0;
    for command in frame.commands {
        let mut cmd_bytes = command_staged_bytes(command);
        if let Command::GuiTaskReview(review) = command {
            if review.generation == 0 {
                active_review = None;
            } else if review.replace_nodes != 0 {
                if review.nodes.len() > limits.window_rows {
                    return Err(FrameRejectionReason::ResourcePolicy);
                }
                active_review = Some((
                    review.window_id,
                    review.generation,
                    review.nodes.len(),
                    cmd_bytes,
                ));
            } else if review.nodes.is_empty()
                && let Some((window_id, generation, count, bytes)) = active_review
                && window_id == review.window_id
                && generation == review.generation
            {
                if count > limits.window_rows {
                    return Err(FrameRejectionReason::ResourcePolicy);
                }
                cmd_bytes = cmd_bytes.saturating_add(bytes);
            }
        }
        staged_bytes = checked_budget_add(staged_bytes, cmd_bytes, limits.staging_bytes)?;
    }
    Ok(())
}

/// The largest `gui_focus_owner` responder: `3`, the inline edit field.
const MAX_FOCUS_RESPONDER: u8 = 3;
/// The snapshot drawer's `gui_focus_owner` surface. This is not its list ID.
const SNAPSHOT_DRAWER_FOCUS: u8 = 21;
/// The first surface (`16`, the act menu) that only the editor view responder may own.
const FIRST_EDITOR_VIEW_SURFACE: u8 = 16;
/// The largest `gui_search_state` status: `3`, failed.
const MAX_SEARCH_STATUS: u8 = 3;

/// Refuses a focus owner the protocol does not name (`docs/GUI_PROTOCOL.md`, 0xAA): an unknown responder or surface, or a surface from the act menu on owned by anything but the editor view.
fn check_focus_owner(owner: &GuiFocusOwner) -> Result<(), FrameRejectionReason> {
    let known = owner.responder <= MAX_FOCUS_RESPONDER && owner.surface <= SNAPSHOT_DRAWER_FOCUS;
    let editor_view_only = owner.surface >= FIRST_EDITOR_VIEW_SURFACE && owner.responder != 0;
    let snapshot_generation = owner.surface == SNAPSHOT_DRAWER_FOCUS && owner.generation != 0;
    if known && !editor_view_only && !snapshot_generation {
        Ok(())
    } else {
        Err(FrameRejectionReason::DecodeFailure)
    }
}

/// The largest `gui_act_menu` role: `2`, failure.
const MAX_ACT_MENU_ROLE: u8 = 2;
/// The most rows an act menu leads with (`docs/GUI_PROTOCOL.md`, 0xB1): macOS always refused more, so the shared core keeps the cap for every frontend.
const MAX_ACT_MENU_LEAD: usize = 2;
/// The anchor row and column that place the menu at the caret; `0xFFFF` for both centres it.
const ACT_MENU_CARET_ANCHOR: u16 = 0xFFFE;

/// Refuses an act menu the protocol does not name (`docs/GUI_PROTOCOL.md`, 0xB1): `visible` or `bound_keys` other than 0 or 1, and for a shown menu an unknown role, offer 0, more than two lead rows, or a reserved anchor value on only one axis.
fn check_act_menu(menu: &GuiActMenu) -> Result<(), FrameRejectionReason> {
    if menu.visible > 1 {
        return Err(FrameRejectionReason::DecodeFailure);
    }
    if menu.visible == 0 {
        return Ok(());
    }
    let grid =
        menu.anchor_row < ACT_MENU_CARET_ANCHOR && menu.anchor_column < ACT_MENU_CARET_ANCHOR;
    let named = menu.role <= MAX_ACT_MENU_ROLE
        && menu.offer_id != 0
        && menu.lead.len() <= MAX_ACT_MENU_LEAD
        && menu.bound_keys <= 1
        && (grid || menu.anchor_row == menu.anchor_column);
    if named {
        Ok(())
    } else {
        Err(FrameRejectionReason::DecodeFailure)
    }
}

/// The largest `gui_status_bar` review freshness: `1`, stale.
const MAX_REVIEW_FRESHNESS: u8 = 1;

/// Refuses a status bar the protocol does not name (`docs/GUI_PROTOCOL.md`, 0x76): a review freshness other than current or stale, and a conflict (`0x11`) whose index is 0 or that comes without a review offer naming a generation and an item.
fn check_status_bar(bar: &GuiStatusBar) -> Result<(), FrameRejectionReason> {
    if bar
        .review
        .as_ref()
        .is_some_and(|review| review.freshness > MAX_REVIEW_FRESHNESS)
    {
        return Err(FrameRejectionReason::DecodeFailure);
    }
    let Some(conflict) = bar.review_conflict else {
        return Ok(());
    };
    let offered = bar
        .review
        .as_ref()
        .is_some_and(|review| review.generation != 0 && !review.item_id.is_empty());
    if conflict.conflict_index != 0 && offered {
        Ok(())
    } else {
        Err(FrameRejectionReason::DecodeFailure)
    }
}

/// Whether `bytes` are UTF-8. The protocol requires UTF-8 of the sender (`docs/PROTOCOL.md`, "Text encoding"), but the core refuses a frame for it only where the frontend uses the text as an identity or sends it back to the BEAM, because a lossy decode would change what it names. Display text that is not UTF-8 is kept as sent, and the shell shows it with replacement characters.
fn is_utf8(bytes: &[u8]) -> bool {
    std::str::from_utf8(bytes).is_ok()
}

/// Refuses an agent queue the protocol does not name (`docs/GUI_PROTOCOL.md`, 0xAD): `visible` other than 0 or 1, and for a shown queue `focused` or a row's `send_now` other than 0 or 1, a hint whose action the vocabulary reserves for unknown, a row kind other than steering (0) or follow-up (1), a row whose id or revision is 0, or a record id that is not UTF-8, since queue actions echo it to the BEAM. The header, hint and row text is display text and is held as sent even when it is not UTF-8, as is the shared empty state, as every `empty_list` is.
fn check_agent_queue(queue: &GuiAgentQueue) -> Result<(), FrameRejectionReason> {
    if queue.visible > 1 {
        return Err(FrameRejectionReason::DecodeFailure);
    }
    if queue.visible == 0 {
        return Ok(());
    }
    let rows_named = queue
        .pending
        .iter()
        .chain(&queue.removed)
        .all(|row| row.id != 0 && row.revision != 0 && row.kind <= 1 && row.send_now <= 1);
    let hints_named = queue
        .hints
        .iter()
        .all(|hint| hint.action != AgentQueueAction::Unknown);
    if queue.focused <= 1 && rows_named && hints_named && is_utf8(&queue.record_id) {
        Ok(())
    } else {
        Err(FrameRejectionReason::DecodeFailure)
    }
}

/// The `gui_task_review` selected line that selects nothing.
const NO_TASK_REVIEW_SELECTION: u32 = u32::MAX;
/// The largest `gui_task_review` field action: `4`, a command that needs the current offer.
const MAX_TASK_REVIEW_ACTION: u8 = 4;

fn check_subagent_peek_details(
    details: &GuiSubagentPeekDetails,
) -> Result<(), FrameRejectionReason> {
    if details.model_source == SubagentSettingSource::Unavailable && !details.model.is_empty() {
        return Err(FrameRejectionReason::DecodeFailure);
    }
    if matches!(
        details.thinking_source,
        SubagentSettingSource::Unavailable | SubagentSettingSource::Unsupported
    ) && !details.thinking_level.is_empty()
    {
        return Err(FrameRejectionReason::DecodeFailure);
    }
    for block in &details.brief_blocks {
        if block.kind == BriefMarkdownBlockKind::Table {
            let col_count = block.header_cells.len();
            let row_count = block.rows.len();
            if !(1..=64).contains(&col_count)
                || row_count >= 1024
                || row_count + 1 > 1024 / col_count
                || block.rows.iter().any(|row| row.cells.len() != col_count)
            {
                return Err(FrameRejectionReason::DecodeFailure);
            }
        }
    }
    Ok(())
}

/// Refuses a `gui_task_review` command the protocol does not name (`docs/GUI_PROTOCOL.md`, 0xB3): `replace_nodes` other than 0 or 1, a close (generation 0) that names a window, an offer, a selection, a fold or a node, an open review on window 0, and a field whose action is above 4 or whose byte range runs backwards.
fn check_task_review_command(review: &GuiTaskReview) -> Result<(), FrameRejectionReason> {
    let framed = if review.generation == 0 {
        review.window_id == 0
            && review.offer == 0
            && review.selected_line == NO_TASK_REVIEW_SELECTION
            && review.closed_groups.is_empty()
            && review.nodes.is_empty()
    } else {
        review.window_id != 0
    };
    let fields_named = review
        .nodes
        .iter()
        .flat_map(|node| &node.fields)
        .all(|field| field.action <= MAX_TASK_REVIEW_ACTION && field.first_byte <= field.last_byte);
    if review.replace_nodes <= 1 && framed && fields_named {
        Ok(())
    } else {
        Err(FrameRejectionReason::DecodeFailure)
    }
}

/// Refuses an open review whose nodes do not make one document: two nodes on one line or with one id. A closed group or selected line that names no node is held as sent, because the BEAM can send one (the `gui_task_review.nodes` golden folds lines no node starts); the frontend's document decides what it shows for it.
fn check_task_review_nodes(review: &GuiTaskReview) -> Result<(), FrameRejectionReason> {
    let mut lines = HashSet::with_capacity(review.nodes.len());
    let mut ids = HashSet::with_capacity(review.nodes.len());
    for node in &review.nodes {
        if !lines.insert(node.line) || !ids.insert(node.id.as_slice()) {
            return Err(FrameRejectionReason::DecodeFailure);
        }
    }
    Ok(())
}

/// The smallest documentation link id; `0` and `1` are the Open and Actions footer actions.
const MIN_HOVER_LINK_ID: u16 = 2;

/// Refuses documentation lines whose link names a footer action instead of a link (`docs/GUI_PROTOCOL.md`, 0x96: link ids start at 2).
fn check_rich_lines(lines: &[Line]) -> Result<(), FrameRejectionReason> {
    let footer_link = lines.iter().flat_map(|line| &line.segments).any(|segment| {
        matches!(segment.style, SegmentStyle::Link { link_id, .. } if link_id < MIN_HOVER_LINK_ID)
    });
    if footer_link {
        Err(FrameRejectionReason::DecodeFailure)
    } else {
        Ok(())
    }
}

fn same_arc<T: ?Sized>(a: Option<&Arc<T>>, b: Option<&Arc<T>>) -> bool {
    match (a, b) {
        (Some(a), Some(b)) => Arc::ptr_eq(a, b),
        (None, None) => true,
        _ => false,
    }
}

/// The effect of a command that is not frame state, or `None` for one that is.
pub fn effect_of(command: &Command) -> Option<Effect> {
    let effect = match command {
        Command::SetTitle(title) => Effect::Title(checked_text(&title.title).into_owned()),
        Command::SetWindowBg(bg) => Effect::WindowBackground(
            (u32::from(bg.r) << 16) | (u32::from(bg.g) << 8) | u32::from(bg.b),
        ),
        Command::ClipboardWrite(write) => Effect::Clipboard {
            target: write.target,
            text: checked_text(&write.text).into_owned(),
        },
        Command::SetFont(font) => Effect::Font(font.clone()),
        Command::SetFontFallback(fallback) => Effect::FontFallback(
            fallback
                .families
                .iter()
                .map(|f| checked_text(f).into_owned())
                .filter(|f| !f.is_empty())
                .collect(),
        ),
        Command::ProtocolError(error) => {
            Effect::ProtocolError(checked_text(&error.message).into_owned())
        }
        Command::ApplicationQuitResponse(response) => Effect::QuitResponse(response.clone()),
        Command::AgentDesktopNotification(notification) => {
            Effect::AgentDesktopNotification(notification.clone())
        }
        Command::ResetProbe(probe) => Effect::ResetProbe { epoch: probe.epoch },
        Command::RendererShutdown(_) => Effect::Shutdown,
        Command::SetLinkCursor(cursor) => Effect::LinkCursor(cursor.active),
        Command::RegisterFont(font) => Effect::RegisterFont(Font::registered(font)),
        Command::PresentationOperation(operation) => {
            Effect::PresentationOperation(operation.clone())
        }
        Command::GuiRequest(request) => Effect::FileDialog(request.clone()),
        Command::GuiFileLocationAction(action) => Effect::FileLocation(action.clone()),
        Command::GuiDropResult(result) => Effect::DropResult(result.clone()),
        Command::AssetPut(chunk) => Effect::AssetPut(chunk.clone()),
        Command::AssetRelease(release) => Effect::AssetRelease(release.clone()),
        Command::GuiInlineObjectAssets(assets) => Effect::InlineObjectAssets(assets.clone()),
        Command::GuiInlineObjectPreview(preview) => Effect::InlineObjectPreview(preview.clone()),
        Command::GuiMessageImages(images) => Effect::MessageImages(images.clone()),
        _ => return None,
    };
    Some(effect)
}

/// Extracts the needs-you count from `gui_status_bar`: prefers section `0x14`, falling back to a `needs_you` modeline segment.
pub fn status_bar_needs_you_count(bar: &GuiStatusBar) -> u16 {
    if let Some(ny) = bar.needs_you {
        return ny.needs_you_count;
    }
    let Some(modeline) = &bar.modeline else {
        return 0;
    };
    let segment = modeline
        .left_segments
        .iter()
        .chain(modeline.right_segments.iter())
        .find(|seg| seg.name == b"needs_you");
    let Some(seg) = segment else {
        return 0;
    };
    parse_segment_count(&seg.compact)
        .or_else(|| parse_segment_count(&seg.text))
        .unwrap_or(1)
}

fn parse_segment_count(bytes: &[u8]) -> Option<u16> {
    let text = std::str::from_utf8(bytes).ok()?;
    let digits: String = text
        .split(|c: char| !c.is_ascii_digit())
        .find(|part| !part.is_empty())?
        .to_string();
    digits.parse::<u16>().ok()
}

/// The gutter one `gui_gutter` leaves, checked against `previous`, the window's published gutter (`None` on a keyframe), and `next`, the model the frame leaves.
fn stage_gutter(
    previous: Option<&Gutter>,
    gutter: &GuiGutter,
    next: &Committed,
) -> Result<Gutter, FrameRejectionReason> {
    let window = gutter.window.clone().ok_or(INVALID_ROWS)?;
    let (layout, cursor_line, number_style) = match &gutter.config {
        Some(config) => (
            GutterLayout {
                line_number_width: u16::from(config.line_number_width),
                sign_col_width: u16::from(config.sign_col_width),
            },
            Some(config.cursor_line),
            LineNumberStyle::from_wire(config.line_number_style),
        ),
        None => (GutterLayout::default(), None, LineNumberStyle::Hybrid),
    };
    let (entries, dense_entries, resident) = match &gutter.resident {
        None => {
            if gutter.resident_overrides.is_some() {
                return Err(INVALID_ROWS);
            }
            let mut entries = HashMap::new();
            for entry in gutter.entries.iter().flatten() {
                entries
                    .entry(entry.buf_line)
                    .or_insert_with(|| entry.clone());
            }
            let dense: Arc<[GutterEntry]> = gutter.entries.as_deref().unwrap_or_default().into();
            (Arc::new(entries), dense, None)
        }
        Some(resident) => {
            if gutter.entries.is_some() {
                return Err(INVALID_ROWS);
            }
            // A resident gutter follows the final staged resident store of its window: same epoch, same source-line count.
            let staged = next.window(window.window_id).ok_or(INVALID_ROWS)?;
            if staged.mode() == minga_model::pure::rows::StoreMode::Windowed
                || staged.content_epoch() != resident.content_epoch
                || staged.store().line_total() != u64::from(resident.line_count)
            {
                return Err(INVALID_ROWS);
            }
            // `retain_overrides` is 0 (replace the overrides) or 1 (keep them); any other value is not one the protocol names.
            if resident.retain_overrides > 1 {
                return Err(INVALID_ROWS);
            }
            let identity = (resident.content_epoch, resident.line_count);
            let entries = if resident.retain_overrides == 1 {
                if gutter.resident_overrides.is_some() {
                    return Err(INVALID_ROWS);
                }
                match previous {
                    Some(prior) if prior.resident == Some(identity) => Arc::clone(&prior.entries),
                    _ => return Err(INVALID_ROWS),
                }
            } else {
                let overrides = gutter.resident_overrides.as_ref().ok_or(INVALID_ROWS)?;
                let mut entries = HashMap::with_capacity(overrides.len());
                for entry in overrides {
                    if entry.buf_line >= resident.line_count
                        || entries.insert(entry.buf_line, entry.clone()).is_some()
                    {
                        return Err(INVALID_ROWS);
                    }
                }
                Arc::new(entries)
            };
            (entries, Arc::from([]), Some(identity))
        }
    };
    let authorship = Authorship::resolve(previous.and_then(|p| p.authorship.as_deref()), gutter)
        .map_err(|error| match error {
            AuthorshipError::BadLabel => FrameRejectionReason::DecodeFailure,
            _ => INVALID_ROWS,
        })?
        .map(Arc::new);
    let (overview_revision, overview_marks) = match (
        &gutter.diagnostic_overview,
        &gutter.diagnostic_overview_marks,
    ) {
        (None, None) => (None, Arc::from([])),
        (Some(overview), None)
            if overview.retain == 1
                && let Some(prior) = previous
                && prior.overview_revision == Some(overview.revision) =>
        {
            (Some(overview.revision), Arc::clone(&prior.overview_marks))
        }
        (Some(overview), Some(marks))
            if overview.retain == 0
                && overview.revision != 0
                && marks.windows(2).all(|pair| pair[0].line < pair[1].line) =>
        {
            (Some(overview.revision), Arc::from(marks.as_slice()))
        }
        _ => return Err(INVALID_ROWS),
    };
    if let Some(marks) = &gutter.review_marks {
        let mut row_ids = HashSet::with_capacity(marks.len());
        if marks.iter().any(|mark| !row_ids.insert(mark.row_id)) {
            return Err(INVALID_ROWS);
        }
    }
    Ok(Gutter {
        window,
        layout,
        cursor_line,
        number_style,
        entries,
        dense_entries,
        resident,
        authorship,
        overview_revision,
        overview_marks,
        cursor_diagnostic: gutter
            .cursor_diagnostic
            .as_ref()
            .map(|diagnostic| diagnostic.message.clone().into_boxed_slice()),
        review_marks: gutter
            .review_marks
            .as_deref()
            .map_or_else(|| Arc::from([]), Arc::from),
    })
}

#[cfg(test)]
mod tests;

fn is_empty_file_identity(identity: &PaneFileIdentity) -> bool {
    identity.flags == 0
        && identity.basename.is_empty()
        && identity.directory.is_empty()
        && identity.qualifier.is_empty()
}

fn is_empty_file_icon(icon: &PaneFileIcon) -> bool {
    icon.icon.is_empty() && icon.color == 0
}

fn is_empty_review_source(source: &PaneReviewSource) -> bool {
    source.ordinal == 0 && source.total == 0 && source.path.is_empty()
}

fn apply_window_sections(
    window: &mut WindowChrome,
    sections: &WindowSections,
    is_full_content: bool,
    revision: u64,
) {
    // All three content and row updates replace this section in the model, even when it is absent.
    window.scroll_presentation_revision = revision;
    if is_full_content {
        window.file_identity = sections
            .file_identity
            .as_ref()
            .and_then(|s| (!is_empty_file_identity(&s.identity)).then(|| s.identity.clone()));
        window.file_icon = sections
            .file_icon
            .as_ref()
            .and_then(|s| (!is_empty_file_icon(&s.icon)).then(|| s.icon.clone()));
        window.review_source = sections
            .review_source
            .as_ref()
            .and_then(|s| (!is_empty_review_source(&s.source)).then(|| s.source.clone()));
        window.accessibility_generation =
            sections.accessibility.as_ref().map_or(0, |a| a.generation);
        set_accessibility(window, sections.accessibility.as_ref());
        window.minga_cursors = minga_cursors(sections).unwrap_or_else(|| Arc::from([]));
    } else {
        if let Some(s) = sections.file_identity.as_ref() {
            window.file_identity =
                (!is_empty_file_identity(&s.identity)).then(|| s.identity.clone());
        }
        if let Some(s) = sections.file_icon.as_ref() {
            window.file_icon = (!is_empty_file_icon(&s.icon)).then(|| s.icon.clone());
        }
        if let Some(s) = sections.review_source.as_ref() {
            window.review_source = (!is_empty_review_source(&s.source)).then(|| s.source.clone());
        }
        if let Some(a) = sections.accessibility.as_ref() {
            window.accessibility_generation = a.generation;
            set_accessibility(window, Some(a));
        }
        if let Some(cursors) = minga_cursors(sections) {
            window.minga_cursors = cursors;
        }
    }
}

/// The row-local UTF-16 cursor an accessibility section or an overlay delta names; `u16::MAX` or `u32::MAX` means none.
fn accessible_cursor(row: u16, utf16: u32) -> Option<(u16, u32)> {
    (row != u16::MAX && utf16 != u32::MAX).then_some((row, utf16))
}

fn set_accessibility(window: &mut WindowChrome, section: Option<&GuiWindowContentAccessibility>) {
    window.accessibility_cursor =
        section.and_then(|a| accessible_cursor(a.cursor_row, a.cursor_utf16));
    window.accessibility = section.map(|a| Arc::new(a.clone()));
}

/// Whether a primary task cursor section is the all-zero clear.
fn is_cleared_minga_cursor(cursor: &PaneMingaCursor) -> bool {
    cursor.row_id == 0
        && cursor.column == 0
        && cursor.label_column == 0
        && cursor.title.is_empty()
        && cursor.target.is_empty()
        && cursor.label.is_empty()
}

/// The task cursors a command's sections name, primary first, or `None` when it carries neither cursor section. An all-zero primary contributes no cursor.
fn minga_cursors(sections: &WindowSections) -> Option<Arc<[PaneMingaCursor]>> {
    if sections.minga_cursor.is_none() && sections.minga_cursors.is_none() {
        return None;
    }
    let primary = sections
        .minga_cursor
        .as_ref()
        .map(|section| &section.cursor)
        .filter(|cursor| !is_cleared_minga_cursor(cursor));
    let cursors: Vec<PaneMingaCursor> = primary
        .into_iter()
        .chain(sections.minga_cursors.iter().flatten())
        .cloned()
        .collect();
    Some(cursors.into())
}
