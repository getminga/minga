//! `gui_action` (0x07): one enum with a variant per action kind, each carrying only that kind's fields.

use super::{push_flag, write_string16_list};
use crate::codec::{
    TooLarge, write_bytes, write_string8, write_string16, write_string32, write_u16, write_u32,
    write_u64,
};
use crate::generated::opcodes as op;

/// The git panel section a file was listed in.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GitSection {
    Staged,
    Changes,
    Untracked,
    Conflicts,
}

impl GitSection {
    fn byte(self) -> u8 {
        match self {
            GitSection::Staged => 0,
            GitSection::Changes => 1,
            GitSection::Untracked => 2,
            GitSection::Conflicts => 3,
        }
    }
}

/// A git panel file reference: the panel, a path relative to the repository, and the section it was listed in.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GitFileRef {
    pub panel_id: u64,
    pub path: Vec<u8>,
    pub section: GitSection,
}

impl GitFileRef {
    fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        write_u64(out, self.panel_id);
        check!(write_string16(out, &self.path));
        out.push(self.section.byte());
        Ok(())
    }
}

/// A config option's new value, tagged as the BEAM reads it.
#[derive(Clone, Debug, PartialEq)]
pub enum ConfigValue {
    Boolean(bool),
    Integer(i32),
    String(Vec<u8>),
    /// A name the BEAM already knows as an atom.
    Atom(Vec<u8>),
    Float(f64),
}

impl ConfigValue {
    fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        match self {
            ConfigValue::Boolean(value) => {
                out.push(1);
                push_flag(out, *value);
            }
            ConfigValue::Integer(value) => {
                out.push(2);
                write_u32(out, *value as u32);
            }
            ConfigValue::String(value) => {
                out.push(3);
                check!(write_string16(out, value));
            }
            ConfigValue::Atom(value) => {
                out.push(4);
                check!(write_string16(out, value));
            }
            ConfigValue::Float(value) => {
                out.push(5);
                write_u64(out, value.to_bits());
            }
        }
        Ok(())
    }
}

/// The outcome of a native file dialog.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum FileDialogOutcome {
    Cancel,
    Open(Vec<Vec<u8>>),
    SaveAs(Vec<u8>),
}

/// A point in editor text, named by the presentation and row the frontend drew.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TextPosition {
    pub window_id: u16,
    pub presentation_id: u64,
    pub row_index: u32,
    pub row_id: u64,
    pub utf16_offset: u32,
}

impl TextPosition {
    fn encode(&self, out: &mut Vec<u8>) {
        write_u16(out, self.window_id);
        write_u64(out, self.presentation_id);
        write_u32(out, self.row_index);
        write_u64(out, self.row_id);
        write_u32(out, self.utf16_offset);
    }
}

/// Where dropped files landed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DropTarget {
    Text(TextPosition),
    Transcript,
}

/// What a click or key on the tasks drawer did.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TasksDrawerInput {
    /// A click on a row (empty for an empty-state row) naming an action, each at most 255 bytes.
    Click {
        row_id: Vec<u8>,
        action: Vec<u8>,
    },
    Key {
        codepoint: char,
        modifiers: u8,
    },
}

/// The SPC leader gesture the frontend recognized.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SpaceLeaderGesture {
    Begin,
    Tap,
    RepeatInitial,
    RepeatNext,
    Chord { codepoint: char, modifiers: u8 },
    Cancel,
}

/// How the font size changes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FontSizeAdjustment {
    Decrease,
    Increase,
    Reset,
}

/// Text committed by the input method.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TextCommit {
    /// Committed in order, with no document target.
    Ordered { text: Vec<u8> },
    /// A composition committed into a presented document.
    DocumentComposition {
        window_id: u16,
        presentation_id: u64,
        text: Vec<u8>,
    },
}

/// What an inline object (an image capsule in the composer) was asked to do.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum InlineObjectOperation {
    Open,
    Remove,
    Menu,
    Move(TextPosition),
}

/// An act menu action, in the four shapes the BEAM reads.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ActMenuAction {
    /// A pointer pick of a menu row.
    Pointer { offer_id: u64, action_id: u16 },
    /// A pointer pick that also says whether the target is visible.
    PointerBound {
        offer_id: u64,
        action_id: u16,
        target_visible: bool,
    },
    /// A key the menu bound.
    Key {
        offer_id: u64,
        /// A `char`, so its high byte is never 0xFF, which the BEAM would read as filter text.
        codepoint: char,
        modifiers: u8,
        target_visible: bool,
    },
    /// The filter text typed into the menu, with a u32 length.
    FilterText { offer_id: u64, text: Vec<u8> },
}

/// What the act menu was opened on.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ActMenuTarget {
    Picker {
        generation: u32,
        activation_id: u32,
    },
    Fold {
        window_id: u16,
        generation: u64,
        source_line: u32,
    },
    FileTree {
        generation: u64,
        item_id: Vec<u8>,
    },
    Approval {
        session_id: Vec<u8>,
        request_id: Vec<u8>,
        tool_call_id: Vec<u8>,
    },
    TasksRow {
        row_id: Vec<u8>,
        approval_offer: u64,
    },
}

/// What the Show output drawer was asked to do. `line` is the 1-based line id on the wire.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum InstallOutputDrawerCommand {
    Close,
    Retry,
    Select { line: u32 },
}

/// What the output drawer was asked to do.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum OutputDrawerCommand {
    Close,
    Visit { row_id: u32 },
    ToggleLevel { index: u8 },
    ToggleSubsystem { index: u8 },
    SetQuery { query: Vec<u8> },
    ResetFilters,
    ScrollAway { row_id: u32, scroll_seq: u32 },
    FollowLatest,
    Resize { height_percent: u8 },
    Select { row_id: u32 },
    OpenQuery,
    OpenLevels,
    OpenSubsystems,
    ObserveViewport { row_id: u32, resume_generation: u32 },
}

/// A decision on a task review card.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TaskReviewDecision {
    Keep,
    Reject,
    KeepAll,
    Diff,
}

/// What a task review action did.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TaskReviewCommand {
    /// A press on a field of a line of the offer.
    Press {
        offer: u64,
        line: u32,
        field_index: u16,
    },
    Decision {
        offer: u64,
        decision: TaskReviewDecision,
    },
    /// The size the frontend fit the review to. It carries no offer.
    Fit { columns: u16, rows: u16 },
}

macro_rules! bounded {
    ($name:ident, $max:expr, $doc:expr) => {
        #[doc = $doc]
        #[derive(Clone, Copy, Debug, PartialEq, Eq)]
        pub struct $name(u8);

        impl $name {
            /// The largest value the BEAM accepts.
            pub const MAX: u8 = $max;

            /// `None` when `value` is above `MAX`.
            pub fn new(value: u8) -> Option<$name> {
                if value <= $name::MAX {
                    Some($name(value))
                } else {
                    None
                }
            }

            pub fn get(self) -> u8 {
                self.0
            }
        }
    };
}

bounded!(
    QuestionStep,
    4,
    "The step of an agent question the action answers (0 to 4)."
);
bounded!(
    QuestionActionId,
    8,
    "What the user did on an agent question (0 to 8)."
);
bounded!(
    QuestionIndex,
    8,
    "The option an agent question action names (0 to 8)."
);

/// How a failed agent start is remedied.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StartRemedy {
    Retry,
    SetUpProvider,
}

impl StartRemedy {
    fn byte(self) -> u8 {
        match self {
            StartRemedy::Retry => 1,
            StartRemedy::SetUpProvider => 2,
        }
    }
}

/// What a review ribbon act points at.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RibbonUnitKind {
    Text,
    Gap,
}

impl RibbonUnitKind {
    fn byte(self) -> u8 {
        match self {
            RibbonUnitKind::Text => 0,
            RibbonUnitKind::Gap => 1,
        }
    }
}

/// Which queue a composer submission joins.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum QueueKind {
    Steering,
    FollowUp,
}

impl QueueKind {
    fn byte(self) -> u8 {
        match self {
            QueueKind::Steering => 0,
            QueueKind::FollowUp => 1,
        }
    }
}

/// The answer to a tool approval request.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ApprovalDecision {
    Approve,
    ApproveSession,
    ApproveTurn,
    Reject,
    ApproveRuleSession,
    ApproveRuleProject,
}

impl ApprovalDecision {
    fn byte(self) -> u8 {
        match self {
            ApprovalDecision::Approve => 1,
            ApprovalDecision::ApproveSession => 2,
            ApprovalDecision::ApproveTurn => 3,
            ApprovalDecision::Reject => 4,
            ApprovalDecision::ApproveRuleSession => 5,
            ApprovalDecision::ApproveRuleProject => 6,
        }
    }
}

/// A semantic surface and the intent on it: only the pairs the BEAM decodes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SemanticActivation {
    CompletionAccept,
    PickerActivateItem,
    PickerDismiss,
    FileTreePrimary,
    FileTreeToggle,
    FileTreeOpenInSplit,
    FileTreeDelete,
    FileTreeRename,
    FileTreeDuplicate,
    FileTreeNewFile,
    FileTreeNewFolder,
    CommandCompletionAccept,
    TimelineNavigate,
    TimelineReviewFile,
    ReviewBackToChat,
    ReviewReviewFile,
    ReviewKeepMine,
    ReviewUseAgentVersion,
    AgentPromptCompletionAccept,
}

impl SemanticActivation {
    fn surface(self) -> u8 {
        match self {
            SemanticActivation::CompletionAccept => 1,
            SemanticActivation::PickerActivateItem | SemanticActivation::PickerDismiss => 2,
            SemanticActivation::FileTreePrimary
            | SemanticActivation::FileTreeToggle
            | SemanticActivation::FileTreeOpenInSplit
            | SemanticActivation::FileTreeDelete
            | SemanticActivation::FileTreeRename
            | SemanticActivation::FileTreeDuplicate
            | SemanticActivation::FileTreeNewFile
            | SemanticActivation::FileTreeNewFolder => 3,
            SemanticActivation::CommandCompletionAccept => 4,
            SemanticActivation::TimelineNavigate | SemanticActivation::TimelineReviewFile => 5,
            SemanticActivation::ReviewBackToChat
            | SemanticActivation::ReviewReviewFile
            | SemanticActivation::ReviewKeepMine
            | SemanticActivation::ReviewUseAgentVersion => 6,
            SemanticActivation::AgentPromptCompletionAccept => 7,
        }
    }

    fn intent(self) -> u8 {
        match self {
            SemanticActivation::CompletionAccept
            | SemanticActivation::PickerActivateItem
            | SemanticActivation::FileTreePrimary
            | SemanticActivation::CommandCompletionAccept
            | SemanticActivation::TimelineNavigate
            | SemanticActivation::ReviewBackToChat
            | SemanticActivation::AgentPromptCompletionAccept => 1,
            SemanticActivation::FileTreeToggle
            | SemanticActivation::TimelineReviewFile
            | SemanticActivation::ReviewReviewFile => 2,
            SemanticActivation::PickerDismiss
            | SemanticActivation::FileTreeOpenInSplit
            | SemanticActivation::ReviewKeepMine => 3,
            SemanticActivation::FileTreeDelete | SemanticActivation::ReviewUseAgentVersion => 4,
            SemanticActivation::FileTreeRename => 5,
            SemanticActivation::FileTreeDuplicate => 6,
            SemanticActivation::FileTreeNewFile => 7,
            SemanticActivation::FileTreeNewFolder => 8,
        }
    }
}

/// A row of the agent queue, named by id and revision (both nonzero).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct QueueRow {
    pub id: u64,
    pub revision: u64,
}

/// An agent queue action on one workspace's record. Each variant carries only what the BEAM reads for it: `Close` and `Composer` name no row, and `PasteAfter` and `PasteBefore` name the removed row put back and, when something is still waiting, the row to place it beside.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AgentQueueAction {
    Select {
        workspace_id: u32,
        record_id: Vec<u8>,
        row: QueueRow,
    },
    Remove {
        workspace_id: u32,
        record_id: Vec<u8>,
        row: QueueRow,
    },
    PasteAfter {
        workspace_id: u32,
        record_id: Vec<u8>,
        beside: Option<QueueRow>,
        removed: QueueRow,
    },
    PasteBefore {
        workspace_id: u32,
        record_id: Vec<u8>,
        beside: Option<QueueRow>,
        removed: QueueRow,
    },
    Edit {
        workspace_id: u32,
        record_id: Vec<u8>,
        row: QueueRow,
    },
    Close {
        workspace_id: u32,
        record_id: Vec<u8>,
    },
    Composer {
        workspace_id: u32,
        record_id: Vec<u8>,
    },
    SendNow {
        workspace_id: u32,
        record_id: Vec<u8>,
        row: QueueRow,
    },
}

fn write_queue_action(
    out: &mut Vec<u8>,
    action: u8,
    workspace_id: u32,
    record_id: &[u8],
    row: Option<&QueueRow>,
    removed: Option<&QueueRow>,
) -> Result<(), TooLarge> {
    out.push(action);
    write_u32(out, workspace_id);
    check!(write_string16(out, record_id));
    match row {
        Some(row) => {
            write_u64(out, row.id);
            write_u64(out, row.revision);
        }
        None => write_u128_zero(out),
    }
    match removed {
        Some(row) => {
            write_u64(out, row.id);
            write_u64(out, row.revision);
        }
        None => write_u128_zero(out),
    }
    Ok(())
}

fn write_u128_zero(out: &mut Vec<u8>) {
    write_u64(out, 0);
    write_u64(out, 0);
}

impl AgentQueueAction {
    fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        match self {
            AgentQueueAction::Select {
                workspace_id,
                record_id,
                row,
            } => write_queue_action(out, 0, *workspace_id, record_id, Some(row), None),
            AgentQueueAction::Remove {
                workspace_id,
                record_id,
                row,
            } => write_queue_action(out, 1, *workspace_id, record_id, Some(row), None),
            AgentQueueAction::PasteAfter {
                workspace_id,
                record_id,
                beside,
                removed,
            } => write_queue_action(
                out,
                2,
                *workspace_id,
                record_id,
                beside.as_ref(),
                Some(removed),
            ),
            AgentQueueAction::PasteBefore {
                workspace_id,
                record_id,
                beside,
                removed,
            } => write_queue_action(
                out,
                3,
                *workspace_id,
                record_id,
                beside.as_ref(),
                Some(removed),
            ),
            AgentQueueAction::Edit {
                workspace_id,
                record_id,
                row,
            } => write_queue_action(out, 4, *workspace_id, record_id, Some(row), None),
            AgentQueueAction::Close {
                workspace_id,
                record_id,
            } => write_queue_action(out, 5, *workspace_id, record_id, None, None),
            AgentQueueAction::Composer {
                workspace_id,
                record_id,
            } => write_queue_action(out, 6, *workspace_id, record_id, None, None),
            AgentQueueAction::SendNow {
                workspace_id,
                record_id,
                row,
            } => write_queue_action(out, 7, *workspace_id, record_id, Some(row), None),
        }
    }
}

/// A click inside the subagent peek. Each variant carries only what the BEAM reads for it: the displayed sibling is empty for `Started`, and only `Compose` carries a position.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SubagentPeekAction {
    /// A subagent started; `target` is its (nonempty) id.
    Started {
        window_id: u16,
        target: Vec<u8>,
    },
    /// Switch to a sibling; `displayed` and `target` are nonempty.
    Sibling {
        window_id: u16,
        displayed: Vec<u8>,
        target: Vec<u8>,
    },
    Brief {
        window_id: u16,
        displayed: Vec<u8>,
    },
    /// Compose at a text position.
    Compose {
        window_id: u16,
        displayed: Vec<u8>,
        row: u32,
        column: u32,
    },
    Submit {
        window_id: u16,
        displayed: Vec<u8>,
    },
    Close {
        window_id: u16,
        displayed: Vec<u8>,
    },
    Inspect {
        window_id: u16,
        displayed: Vec<u8>,
    },
    /// A subagent started by key; `displayed` is at most 20 bytes.
    StartedKey {
        window_id: u16,
        displayed: Vec<u8>,
        target: Vec<u8>,
    },
    /// Text inserted into the displayed subagent's composer (valid UTF-8, nonempty).
    InsertText {
        window_id: u16,
        displayed: Vec<u8>,
        text: Vec<u8>,
    },
}

fn write_peek(
    out: &mut Vec<u8>,
    kind: u8,
    window_id: u16,
    displayed: &[u8],
    target: &[u8],
    row: u32,
    column: u32,
) -> Result<(), TooLarge> {
    out.push(kind);
    write_u16(out, window_id);
    check!(write_two_string16(out, displayed, target));
    write_u32(out, row);
    write_u32(out, column);
    Ok(())
}

impl SubagentPeekAction {
    fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        match self {
            SubagentPeekAction::Started { window_id, target } => {
                write_peek(out, 0, *window_id, &[], target, 0, 0)
            }
            SubagentPeekAction::Sibling {
                window_id,
                displayed,
                target,
            } => write_peek(out, 1, *window_id, displayed, target, 0, 0),
            SubagentPeekAction::Brief {
                window_id,
                displayed,
            } => write_peek(out, 2, *window_id, displayed, &[], 0, 0),
            SubagentPeekAction::Compose {
                window_id,
                displayed,
                row,
                column,
            } => write_peek(out, 3, *window_id, displayed, &[], *row, *column),
            SubagentPeekAction::Submit {
                window_id,
                displayed,
            } => write_peek(out, 4, *window_id, displayed, &[], 0, 0),
            SubagentPeekAction::Close {
                window_id,
                displayed,
            } => write_peek(out, 5, *window_id, displayed, &[], 0, 0),
            SubagentPeekAction::Inspect {
                window_id,
                displayed,
            } => write_peek(out, 6, *window_id, displayed, &[], 0, 0),
            SubagentPeekAction::StartedKey {
                window_id,
                displayed,
                target,
            } => write_peek(out, 7, *window_id, displayed, target, 0, 0),
            SubagentPeekAction::InsertText {
                window_id,
                displayed,
                text,
            } => write_peek(out, 8, *window_id, displayed, text, 0, 0),
        }
    }
}

/// Measured proportional width metrics appended to `agent_prompt_fit` (`0x66`) in decipoints (`0.1 pt`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PromptProportionalMetrics {
    pub width_dpt: u16,
    pub fallback_narrow_dpt: u16,
    pub fallback_wide_dpt: u16,
    pub ascii_advances: [u16; 95],
}

impl PromptProportionalMetrics {
    pub const ENCODED_LEN: usize = 6 + 95 * 2;
}

/// One `gui_action` kind with its payload. A variant exists for every kind the BEAM decodes.
#[derive(Clone, Debug, PartialEq)]
pub enum GuiAction {
    TogglePanel {
        panel: u8,
    },
    OpenFile {
        path: Vec<u8>,
    },
    FileTreeCollapseAll,
    FileTreeRefresh,
    AgentToolToggle {
        message_id: u32,
    },
    ExecuteCommand {
        name: Vec<u8>,
    },
    GitStageFile(GitFileRef),
    GitUnstageFile(GitFileRef),
    GitDiscardFile(GitFileRef),
    GitStageAll {
        panel_id: u64,
    },
    GitUnstageAll {
        panel_id: u64,
    },
    GitCommit {
        panel_id: u64,
        amend: bool,
        message: Vec<u8>,
    },
    GitOpenFile(GitFileRef),
    FindPasteboardSearch {
        direction: u8,
        text: Vec<u8>,
    },
    FileTreeEditConfirm {
        edit_token: u32,
        text: Vec<u8>,
    },
    FileTreeEditCancel,
    ScrollToLine {
        window_id: u16,
        generation: u64,
        line: u32,
    },
    SystemWillSleep,
    SystemDidWake,
    CmdCopy,
    CmdCut,
    GitPush {
        panel_id: u64,
    },
    GitPull {
        panel_id: u64,
    },
    GitFetch {
        panel_id: u64,
    },
    GitCommitAmend {
        panel_id: u64,
        message: Vec<u8>,
    },
    GitPullAndRetry {
        toast_id: u64,
    },
    FileTreeDrop {
        target_index: u16,
        target_path_hash: u32,
        target_is_directory: bool,
        modifiers: u8,
        target_id: Vec<u8>,
        target_path: Vec<u8>,
        sources: Vec<Vec<u8>>,
        generation: u32,
    },
    FoldToggleAtLine {
        window_id: u16,
        generation: u64,
        buffer_line: u32,
    },
    GitOpenDiff(GitFileRef),
    ConfigUpdate {
        key: Vec<u8>,
        value: ConfigValue,
    },
    ConfigQuery,
    NotificationDismiss {
        id: Vec<u8>,
    },
    NotificationAction {
        id: Vec<u8>,
        action_id: Vec<u8>,
    },
    PowerThermalState {
        low_power: bool,
        thermal_state: u8,
    },
    ObservatoryInspect {
        pid: Vec<u8>,
    },
    FontSizeAdjust {
        adjustment: FontSizeAdjustment,
    },
    SearchQuery {
        session_id: u32,
        edit_seq: u32,
        query: Vec<u8>,
        flags: u8,
    },
    SearchNext,
    SearchPrev,
    SearchReplace {
        replacement: Vec<u8>,
    },
    SearchReplaceAll {
        replacement: Vec<u8>,
    },
    SearchDismiss,
    ExtensionAction {
        extension_id: Vec<u8>,
        action: Vec<u8>,
        /// Written after the action with no length of its own.
        payload: Vec<u8>,
    },
    SystemWillUnmount {
        path: Vec<u8>,
    },
    EmptyStateActivate {
        item_id: Vec<u8>,
    },
    EmptyStateComposerFocus {
        focused: bool,
    },
    EmptyStateComposerChange {
        text: Vec<u8>,
    },
    EmptyStateComposerSubmit,
    EmptyStateComposerInsertNewline,
    EmptyStatePickModel,
    EmptyStateReview,
    NewProjectModalChange {
        path_text: Vec<u8>,
    },
    NewProjectModalSubmit,
    NewProjectModalCancel,
    OnboardingSelectStep {
        step_id: Vec<u8>,
    },
    OnboardingNext,
    OnboardingBack,
    OnboardingFinish,
    OnboardingSkip,
    OnboardingCancel,
    OnboardingSetEditingModel {
        editing_model: u8,
    },
    OnboardingSetTheme {
        theme_id: Vec<u8>,
    },
    OnboardingSetFontFamily {
        font_family: Vec<u8>,
    },
    OnboardingCustomFontFocus {
        focused: bool,
    },
    OnboardingCustomFontChange {
        text: Vec<u8>,
    },
    OnboardingSetFontSize {
        font_size: u8,
    },
    OnboardingSetFontLigatures {
        enabled: bool,
    },
    OnboardingCopyConfigPreview,
    OnboardingSetAvailableFonts {
        families: Vec<u8>,
    },
    ChatScrolledAwayFromBottom,
    ChatReturnedToBottom,
    ChatVisibleAnchor {
        epoch: u32,
        entry_id: u32,
        block_index: i32,
    },
    PickerQueryChanged {
        generation: u32,
        edit_seq: u32,
        query: Vec<u8>,
    },
    PickerItemActivate {
        activation_generation: u32,
        activation_id: u32,
    },
    SearchFocus {
        replace_mode: bool,
    },
    FileDialogResult {
        request_id: u32,
        outcome: FileDialogOutcome,
    },
    FocusWindow {
        window_id: u16,
        generation: u64,
    },
    PaneRowFit {
        window_id: u16,
        generation: u64,
        rows: u16,
    },
    SemanticItemActivate {
        activation: SemanticActivation,
        generation: u32,
        item_id: Vec<u8>,
    },
    AgentPromptFit {
        window_id: u16,
        generation: u64,
        columns: u16,
        max_rows: u16,
        proportional: Option<Box<PromptProportionalMetrics>>,
    },
    AgentPromptScroll {
        window_id: u16,
        generation: u64,
        delta_rows: i32,
    },
    AgentToolApproval {
        session_id: Vec<u8>,
        request_id: Vec<u8>,
        tool_call_id: Vec<u8>,
        decision: ApprovalDecision,
    },
    ScrollToVisualRank {
        window_id: u16,
        presentation_id: u64,
        rank: u32,
    },
    AgentReadRetainedOutput {
        message_id: u32,
        retained_output_offer: [u8; 16],
    },
    AgentComposerSubmit {
        prompt_generation: u64,
        /// 0 when there is no attachment offer.
        attachment_offer: u64,
    },
    AgentQuestionAction {
        offer: u64,
        step: QuestionStep,
        action: QuestionActionId,
        index: QuestionIndex,
    },
    AgentStopTurn {
        session_id: Vec<u8>,
        request_id: Vec<u8>,
    },
    AgentComposerQueue {
        prompt_generation: u64,
        /// 0 when there is no attachment offer.
        attachment_offer: u64,
        kind: QueueKind,
        session_id: Vec<u8>,
        request_id: Vec<u8>,
        sequence: u64,
    },
    AgentStartRemedy {
        remedy: StartRemedy,
    },
    PickerFit {
        generation: u32,
        rows: u16,
    },
    TasksDrawerAction {
        offer: u64,
        target_visible: bool,
        input: TasksDrawerInput,
    },
    AgentNotificationOpen {
        identity: [u8; 16],
    },
    WhichKeyPress {
        path: Vec<u8>,
        codepoint: char,
        modifiers: u8,
    },
    WhichKeyBack {
        path: Vec<u8>,
    },
    AgentContinueTurn {
        session_id: Vec<u8>,
        request_id: Vec<u8>,
    },
    AgentQueueAction(AgentQueueAction),
    SubagentPeekAction(SubagentPeekAction),
    ActMenuAction(ActMenuAction),
    ReviewRibbonAct {
        window_id: u16,
        gutter_revision: u64,
        kind: RibbonUnitKind,
        unit: u64,
        source_line: u32,
        byte_column: u32,
        screen_row: u16,
        screen_column: u16,
    },
    ActMenuTarget(ActMenuTarget),
    OutputDrawerAction {
        offer: u64,
        stream_instance: u32,
        command: OutputDrawerCommand,
    },
    SurfaceAction {
        surface_id: u8,
        offer: u64,
        action_id: Vec<u8>,
        row_id: u64,
    },
    SurfaceActionPayload {
        surface_id: u8,
        offer: u64,
        action_id: Vec<u8>,
        row_id: u64,
        aux_id: u64,
        payload: Vec<u8>,
    },
    InstallOutputDrawerAction {
        offer: u64,
        command: InstallOutputDrawerCommand,
    },
    AgentFolderRecovery {
        message_id: u32,
        folder_recovery_offer: [u8; 16],
    },
    TaskReviewAction {
        window_id: u16,
        generation: u64,
        command: TaskReviewCommand,
    },
    AgentOpenTranscriptSource {
        message_id: u32,
        source_offer: [u8; 16],
    },
    SpaceLeaderGesture(SpaceLeaderGesture),
    TextCommit(TextCommit),
    DropFiles {
        drop_id: u32,
        target: DropTarget,
        paths: Vec<Vec<u8>>,
    },
    InlineObjectAction {
        object_id: u32,
        operation: InlineObjectOperation,
    },
}

/// Writes a string16 followed by another, for the many actions that name a session and a request.
fn write_two_string16(out: &mut Vec<u8>, first: &[u8], second: &[u8]) -> Result<(), TooLarge> {
    check!(write_string16(out, first));
    write_string16(out, second)
}

impl GuiAction {
    /// The action code that follows the `gui_action` opcode.
    pub fn code(&self) -> u8 {
        match self {
            GuiAction::TogglePanel { .. } => op::GUI_ACTION_TOGGLE_PANEL,
            GuiAction::OpenFile { .. } => op::GUI_ACTION_OPEN_FILE,
            GuiAction::FileTreeCollapseAll => op::GUI_ACTION_FILE_TREE_COLLAPSE_ALL,
            GuiAction::FileTreeRefresh => op::GUI_ACTION_FILE_TREE_REFRESH,
            GuiAction::AgentToolToggle { .. } => op::GUI_ACTION_AGENT_TOOL_TOGGLE,
            GuiAction::ExecuteCommand { .. } => op::GUI_ACTION_EXECUTE_COMMAND,
            GuiAction::GitStageFile(_) => op::GUI_ACTION_GIT_STAGE_FILE,
            GuiAction::GitUnstageFile(_) => op::GUI_ACTION_GIT_UNSTAGE_FILE,
            GuiAction::GitDiscardFile(_) => op::GUI_ACTION_GIT_DISCARD_FILE,
            GuiAction::GitStageAll { .. } => op::GUI_ACTION_GIT_STAGE_ALL,
            GuiAction::GitUnstageAll { .. } => op::GUI_ACTION_GIT_UNSTAGE_ALL,
            GuiAction::GitCommit { .. } => op::GUI_ACTION_GIT_COMMIT,
            GuiAction::GitOpenFile(_) => op::GUI_ACTION_GIT_OPEN_FILE,
            GuiAction::FindPasteboardSearch { .. } => op::GUI_ACTION_FIND_PASTEBOARD_SEARCH,
            GuiAction::FileTreeEditConfirm { .. } => op::GUI_ACTION_FILE_TREE_EDIT_CONFIRM,
            GuiAction::FileTreeEditCancel => op::GUI_ACTION_FILE_TREE_EDIT_CANCEL,
            GuiAction::ScrollToLine { .. } => op::GUI_ACTION_SCROLL_TO_LINE,
            GuiAction::SystemWillSleep => op::GUI_ACTION_SYSTEM_WILL_SLEEP,
            GuiAction::SystemDidWake => op::GUI_ACTION_SYSTEM_DID_WAKE,
            GuiAction::CmdCopy => op::GUI_ACTION_CMD_COPY,
            GuiAction::CmdCut => op::GUI_ACTION_CMD_CUT,
            GuiAction::GitPush { .. } => op::GUI_ACTION_GIT_PUSH,
            GuiAction::GitPull { .. } => op::GUI_ACTION_GIT_PULL,
            GuiAction::GitFetch { .. } => op::GUI_ACTION_GIT_FETCH,
            GuiAction::GitCommitAmend { .. } => op::GUI_ACTION_GIT_COMMIT_AMEND,
            GuiAction::GitPullAndRetry { .. } => op::GUI_ACTION_GIT_PULL_AND_RETRY,
            GuiAction::FileTreeDrop { .. } => op::GUI_ACTION_FILE_TREE_DROP,
            GuiAction::FoldToggleAtLine { .. } => op::GUI_ACTION_FOLD_TOGGLE_AT_LINE,
            GuiAction::GitOpenDiff(_) => op::GUI_ACTION_GIT_OPEN_DIFF,
            GuiAction::ConfigUpdate { .. } => op::GUI_ACTION_CONFIG_UPDATE,
            GuiAction::ConfigQuery => op::GUI_ACTION_CONFIG_QUERY,
            GuiAction::NotificationDismiss { .. } => op::GUI_ACTION_NOTIFICATION_DISMISS,
            GuiAction::NotificationAction { .. } => op::GUI_ACTION_NOTIFICATION_ACTION,
            GuiAction::PowerThermalState { .. } => op::GUI_ACTION_POWER_THERMAL_STATE,
            GuiAction::ObservatoryInspect { .. } => op::GUI_ACTION_OBSERVATORY_INSPECT,
            GuiAction::FontSizeAdjust { .. } => op::GUI_ACTION_FONT_SIZE_ADJUST,
            GuiAction::SearchQuery { .. } => op::GUI_ACTION_SEARCH_QUERY,
            GuiAction::SearchNext => op::GUI_ACTION_SEARCH_NEXT,
            GuiAction::SearchPrev => op::GUI_ACTION_SEARCH_PREV,
            GuiAction::SearchReplace { .. } => op::GUI_ACTION_SEARCH_REPLACE,
            GuiAction::SearchReplaceAll { .. } => op::GUI_ACTION_SEARCH_REPLACE_ALL,
            GuiAction::SearchDismiss => op::GUI_ACTION_SEARCH_DISMISS,
            GuiAction::ExtensionAction { .. } => op::GUI_ACTION_EXTENSION_ACTION,
            GuiAction::SystemWillUnmount { .. } => op::GUI_ACTION_SYSTEM_WILL_UNMOUNT,
            GuiAction::EmptyStateActivate { .. } => op::GUI_ACTION_EMPTY_STATE_ACTIVATE,
            GuiAction::EmptyStateComposerFocus { .. } => op::GUI_ACTION_EMPTY_STATE_COMPOSER_FOCUS,
            GuiAction::EmptyStateComposerChange { .. } => {
                op::GUI_ACTION_EMPTY_STATE_COMPOSER_CHANGE
            }
            GuiAction::EmptyStateComposerSubmit => op::GUI_ACTION_EMPTY_STATE_COMPOSER_SUBMIT,
            GuiAction::EmptyStateComposerInsertNewline => {
                op::GUI_ACTION_EMPTY_STATE_COMPOSER_INSERT_NEWLINE
            }
            GuiAction::EmptyStatePickModel => op::GUI_ACTION_EMPTY_STATE_PICK_MODEL,
            GuiAction::EmptyStateReview => op::GUI_ACTION_EMPTY_STATE_REVIEW,
            GuiAction::NewProjectModalChange { .. } => op::GUI_ACTION_NEW_PROJECT_MODAL_CHANGE,
            GuiAction::NewProjectModalSubmit => op::GUI_ACTION_NEW_PROJECT_MODAL_SUBMIT,
            GuiAction::NewProjectModalCancel => op::GUI_ACTION_NEW_PROJECT_MODAL_CANCEL,
            GuiAction::OnboardingSelectStep { .. } => op::GUI_ACTION_ONBOARDING_SELECT_STEP,
            GuiAction::OnboardingNext => op::GUI_ACTION_ONBOARDING_NEXT,
            GuiAction::OnboardingBack => op::GUI_ACTION_ONBOARDING_BACK,
            GuiAction::OnboardingFinish => op::GUI_ACTION_ONBOARDING_FINISH,
            GuiAction::OnboardingSkip => op::GUI_ACTION_ONBOARDING_SKIP,
            GuiAction::OnboardingCancel => op::GUI_ACTION_ONBOARDING_CANCEL,
            GuiAction::OnboardingSetEditingModel { .. } => {
                op::GUI_ACTION_ONBOARDING_SET_EDITING_MODEL
            }
            GuiAction::OnboardingSetTheme { .. } => op::GUI_ACTION_ONBOARDING_SET_THEME,
            GuiAction::OnboardingSetFontFamily { .. } => op::GUI_ACTION_ONBOARDING_SET_FONT_FAMILY,
            GuiAction::OnboardingCustomFontFocus { .. } => {
                op::GUI_ACTION_ONBOARDING_CUSTOM_FONT_FOCUS
            }
            GuiAction::OnboardingCustomFontChange { .. } => {
                op::GUI_ACTION_ONBOARDING_CUSTOM_FONT_CHANGE
            }
            GuiAction::OnboardingSetFontSize { .. } => op::GUI_ACTION_ONBOARDING_SET_FONT_SIZE,
            GuiAction::OnboardingSetFontLigatures { .. } => {
                op::GUI_ACTION_ONBOARDING_SET_FONT_LIGATURES
            }
            GuiAction::OnboardingCopyConfigPreview => op::GUI_ACTION_ONBOARDING_COPY_CONFIG_PREVIEW,
            GuiAction::OnboardingSetAvailableFonts { .. } => {
                op::GUI_ACTION_ONBOARDING_SET_AVAILABLE_FONTS
            }
            GuiAction::ChatScrolledAwayFromBottom => op::GUI_ACTION_CHAT_SCROLLED_AWAY_FROM_BOTTOM,
            GuiAction::ChatReturnedToBottom => op::GUI_ACTION_CHAT_RETURNED_TO_BOTTOM,
            GuiAction::ChatVisibleAnchor { .. } => op::GUI_ACTION_CHAT_VISIBLE_ANCHOR,
            GuiAction::PickerQueryChanged { .. } => op::GUI_ACTION_PICKER_QUERY_CHANGED,
            GuiAction::PickerItemActivate { .. } => op::GUI_ACTION_PICKER_ITEM_ACTIVATE,
            GuiAction::SearchFocus { .. } => op::GUI_ACTION_SEARCH_FOCUS,
            GuiAction::FileDialogResult { .. } => op::GUI_ACTION_FILE_DIALOG_RESULT,
            GuiAction::FocusWindow { .. } => op::GUI_ACTION_FOCUS_WINDOW,
            GuiAction::PaneRowFit { .. } => op::GUI_ACTION_PANE_ROW_FIT,
            GuiAction::SemanticItemActivate { .. } => op::GUI_ACTION_SEMANTIC_ITEM_ACTIVATE,
            GuiAction::AgentPromptFit { .. } => op::GUI_ACTION_AGENT_PROMPT_FIT,
            GuiAction::AgentPromptScroll { .. } => op::GUI_ACTION_AGENT_PROMPT_SCROLL,
            GuiAction::AgentToolApproval { .. } => op::GUI_ACTION_AGENT_TOOL_APPROVAL,
            GuiAction::ScrollToVisualRank { .. } => op::GUI_ACTION_SCROLL_TO_VISUAL_RANK,
            GuiAction::AgentReadRetainedOutput { .. } => op::GUI_ACTION_AGENT_READ_RETAINED_OUTPUT,
            GuiAction::AgentComposerSubmit { .. } => op::GUI_ACTION_AGENT_COMPOSER_SUBMIT,
            GuiAction::AgentQuestionAction { .. } => op::GUI_ACTION_AGENT_QUESTION_ACTION,
            GuiAction::AgentStopTurn { .. } => op::GUI_ACTION_AGENT_STOP_TURN,
            GuiAction::AgentComposerQueue { .. } => op::GUI_ACTION_AGENT_COMPOSER_QUEUE,
            GuiAction::AgentStartRemedy { .. } => op::GUI_ACTION_AGENT_START_REMEDY,
            GuiAction::PickerFit { .. } => op::GUI_ACTION_PICKER_FIT,
            GuiAction::TasksDrawerAction { .. } => op::GUI_ACTION_TASKS_DRAWER_ACTION,
            GuiAction::AgentNotificationOpen { .. } => op::GUI_ACTION_AGENT_NOTIFICATION_OPEN,
            GuiAction::WhichKeyPress { .. } => op::GUI_ACTION_WHICH_KEY_PRESS,
            GuiAction::WhichKeyBack { .. } => op::GUI_ACTION_WHICH_KEY_BACK,
            GuiAction::AgentContinueTurn { .. } => op::GUI_ACTION_AGENT_CONTINUE_TURN,
            GuiAction::AgentQueueAction(_) => op::GUI_ACTION_AGENT_QUEUE_ACTION,
            GuiAction::SubagentPeekAction(_) => op::GUI_ACTION_SUBAGENT_PEEK_ACTION,
            GuiAction::ActMenuAction(_) => op::GUI_ACTION_ACT_MENU_ACTION,
            GuiAction::ReviewRibbonAct { .. } => op::GUI_ACTION_REVIEW_RIBBON_ACT,
            GuiAction::ActMenuTarget(_) => op::GUI_ACTION_ACT_MENU_TARGET,
            GuiAction::OutputDrawerAction { .. } => op::GUI_ACTION_OUTPUT_DRAWER_ACTION,
            GuiAction::SurfaceAction { .. } => op::GUI_ACTION_SURFACE_ACTION,
            GuiAction::SurfaceActionPayload { .. } => op::GUI_ACTION_SURFACE_ACTION_PAYLOAD,
            GuiAction::InstallOutputDrawerAction { .. } => {
                op::GUI_ACTION_INSTALL_OUTPUT_DRAWER_ACTION
            }
            GuiAction::AgentFolderRecovery { .. } => op::GUI_ACTION_AGENT_FOLDER_RECOVERY,
            GuiAction::TaskReviewAction { .. } => op::GUI_ACTION_TASK_REVIEW_ACTION,
            GuiAction::AgentOpenTranscriptSource { .. } => {
                op::GUI_ACTION_AGENT_OPEN_TRANSCRIPT_SOURCE
            }
            GuiAction::SpaceLeaderGesture(_) => op::GUI_ACTION_SPACE_LEADER_GESTURE,
            GuiAction::TextCommit(_) => op::GUI_ACTION_TEXT_COMMIT,
            GuiAction::DropFiles { .. } => op::GUI_ACTION_DROP_FILES,
            GuiAction::InlineObjectAction { .. } => op::GUI_ACTION_INLINE_OBJECT_ACTION,
        }
    }

    /// Writes the action code and payload, after the `gui_action` opcode.
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        out.push(self.code());
        match self {
            GuiAction::TogglePanel { panel } => out.push(*panel),
            GuiAction::OpenFile { path } => check!(write_string16(out, path)),
            GuiAction::FileTreeCollapseAll
            | GuiAction::FileTreeRefresh
            | GuiAction::FileTreeEditCancel
            | GuiAction::SystemWillSleep
            | GuiAction::SystemDidWake
            | GuiAction::CmdCopy
            | GuiAction::CmdCut
            | GuiAction::ConfigQuery
            | GuiAction::SearchNext
            | GuiAction::SearchPrev
            | GuiAction::SearchDismiss
            | GuiAction::ChatScrolledAwayFromBottom
            | GuiAction::ChatReturnedToBottom => {}
            GuiAction::ChatVisibleAnchor {
                epoch,
                entry_id,
                block_index,
            } => {
                write_u32(out, *epoch);
                write_u32(out, *entry_id);
                write_u32(out, *block_index as u32);
            }
            GuiAction::AgentToolToggle { message_id } => write_u32(out, *message_id),
            GuiAction::ExecuteCommand { name } => check!(write_string16(out, name)),
            GuiAction::GitStageFile(file)
            | GuiAction::GitUnstageFile(file)
            | GuiAction::GitDiscardFile(file)
            | GuiAction::GitOpenFile(file)
            | GuiAction::GitOpenDiff(file) => check!(file.encode(out)),
            GuiAction::GitStageAll { panel_id }
            | GuiAction::GitUnstageAll { panel_id }
            | GuiAction::GitPush { panel_id }
            | GuiAction::GitPull { panel_id }
            | GuiAction::GitFetch { panel_id } => write_u64(out, *panel_id),
            GuiAction::GitCommit {
                panel_id,
                amend,
                message,
            } => {
                write_u64(out, *panel_id);
                push_flag(out, *amend);
                check!(write_string16(out, message));
            }
            GuiAction::FindPasteboardSearch { direction, text } => {
                out.push(*direction);
                check!(write_string16(out, text));
            }
            GuiAction::FileTreeEditConfirm { edit_token, text } => {
                write_u32(out, *edit_token);
                check!(write_string16(out, text));
            }
            GuiAction::ScrollToLine {
                window_id,
                generation,
                line,
            } => {
                write_u16(out, *window_id);
                write_u64(out, *generation);
                write_u32(out, *line);
            }
            GuiAction::GitCommitAmend { panel_id, message } => {
                write_u64(out, *panel_id);
                check!(write_string16(out, message));
            }
            GuiAction::GitPullAndRetry { toast_id } => write_u64(out, *toast_id),
            GuiAction::FileTreeDrop {
                target_index,
                target_path_hash,
                target_is_directory,
                modifiers,
                target_id,
                target_path,
                sources,
                generation,
            } => {
                write_u16(out, *target_index);
                write_u32(out, *target_path_hash);
                push_flag(out, *target_is_directory);
                out.push(*modifiers);
                check!(write_string16(out, target_id));
                check!(write_string16(out, target_path));
                check!(write_string16_list(out, sources));
                write_u32(out, *generation);
            }
            GuiAction::FoldToggleAtLine {
                window_id,
                generation,
                buffer_line,
            } => {
                write_u16(out, *window_id);
                write_u64(out, *generation);
                write_u32(out, *buffer_line);
            }
            GuiAction::ConfigUpdate { key, value } => {
                check!(write_string8(out, key));
                check!(value.encode(out));
            }
            GuiAction::NotificationDismiss { id } => check!(write_string16(out, id)),
            GuiAction::NotificationAction { id, action_id } => {
                check!(write_two_string16(out, id, action_id));
            }
            GuiAction::PowerThermalState {
                low_power,
                thermal_state,
            } => {
                push_flag(out, *low_power);
                out.push(*thermal_state);
            }
            GuiAction::ObservatoryInspect { pid } => check!(write_string16(out, pid)),
            GuiAction::FontSizeAdjust { adjustment } => match adjustment {
                FontSizeAdjustment::Decrease => out.push(0),
                FontSizeAdjustment::Increase => out.push(1),
                FontSizeAdjustment::Reset => out.push(2),
            },
            GuiAction::SearchQuery {
                session_id,
                edit_seq,
                query,
                flags,
            } => {
                write_u32(out, *session_id);
                write_u32(out, *edit_seq);
                check!(write_string16(out, query));
                out.push(*flags);
            }
            GuiAction::SearchReplace { replacement }
            | GuiAction::SearchReplaceAll { replacement } => {
                check!(write_string16(out, replacement));
            }
            GuiAction::ExtensionAction {
                extension_id,
                action,
                payload,
            } => {
                check!(write_two_string16(out, extension_id, action));
                write_bytes(out, payload);
            }
            GuiAction::SystemWillUnmount { path } => check!(write_string16(out, path)),
            GuiAction::EmptyStateActivate { item_id } => check!(write_string8(out, item_id)),
            GuiAction::EmptyStateComposerFocus { focused } => push_flag(out, *focused),
            GuiAction::EmptyStateComposerChange { text } => check!(write_string16(out, text)),
            GuiAction::EmptyStateComposerSubmit
            | GuiAction::EmptyStateComposerInsertNewline
            | GuiAction::EmptyStatePickModel
            | GuiAction::EmptyStateReview
            | GuiAction::NewProjectModalSubmit
            | GuiAction::NewProjectModalCancel
            | GuiAction::OnboardingNext
            | GuiAction::OnboardingBack
            | GuiAction::OnboardingFinish
            | GuiAction::OnboardingSkip
            | GuiAction::OnboardingCancel
            | GuiAction::OnboardingCopyConfigPreview => {}
            GuiAction::NewProjectModalChange { path_text } => {
                check!(write_string16(out, path_text));
            }
            GuiAction::OnboardingSelectStep { step_id } => {
                check!(write_string8(out, step_id));
            }
            GuiAction::OnboardingSetEditingModel { editing_model } => {
                out.push(*editing_model);
            }
            GuiAction::OnboardingSetTheme { theme_id } => {
                check!(write_string16(out, theme_id));
            }
            GuiAction::OnboardingSetFontFamily { font_family } => {
                check!(write_string16(out, font_family));
            }
            GuiAction::OnboardingCustomFontFocus { focused } => push_flag(out, *focused),
            GuiAction::OnboardingCustomFontChange { text } => {
                check!(write_string16(out, text));
            }
            GuiAction::OnboardingSetFontSize { font_size } => {
                out.push(*font_size);
            }
            GuiAction::OnboardingSetFontLigatures { enabled } => push_flag(out, *enabled),
            GuiAction::OnboardingSetAvailableFonts { families } => {
                check!(write_string16(out, families));
            }
            GuiAction::PickerQueryChanged {
                generation,
                edit_seq,
                query,
            } => {
                write_u32(out, *generation);
                write_u32(out, *edit_seq);
                check!(write_string16(out, query));
            }
            GuiAction::PickerItemActivate {
                activation_generation,
                activation_id,
            } => {
                write_u32(out, *activation_generation);
                write_u32(out, *activation_id);
            }
            GuiAction::SearchFocus { replace_mode } => push_flag(out, *replace_mode),
            GuiAction::FileDialogResult {
                request_id,
                outcome,
            } => {
                write_u32(out, *request_id);
                match outcome {
                    FileDialogOutcome::Cancel => {
                        out.push(0);
                        write_u16(out, 0);
                    }
                    FileDialogOutcome::Open(paths) => {
                        out.push(1);
                        check!(write_string16_list(out, paths));
                    }
                    FileDialogOutcome::SaveAs(path) => {
                        out.push(2);
                        write_u16(out, 1);
                        check!(write_string16(out, path));
                    }
                }
            }
            GuiAction::FocusWindow {
                window_id,
                generation,
            } => {
                write_u16(out, *window_id);
                write_u64(out, *generation);
            }
            GuiAction::PaneRowFit {
                window_id,
                generation,
                rows,
            } => {
                write_u16(out, *window_id);
                write_u64(out, *generation);
                write_u16(out, *rows);
            }
            GuiAction::SemanticItemActivate {
                activation,
                generation,
                item_id,
            } => {
                out.push(activation.surface());
                out.push(activation.intent());
                write_u32(out, *generation);
                check!(write_string16(out, item_id));
            }
            GuiAction::AgentPromptFit {
                window_id,
                generation,
                columns,
                max_rows,
                proportional,
            } => {
                write_u16(out, *window_id);
                write_u64(out, *generation);
                write_u16(out, *columns);
                write_u16(out, *max_rows);
                if let Some(metrics) = proportional {
                    out.push(1);
                    write_u16(out, metrics.width_dpt);
                    write_u16(out, metrics.fallback_narrow_dpt);
                    write_u16(out, metrics.fallback_wide_dpt);
                    for advance in metrics.ascii_advances {
                        write_u16(out, advance);
                    }
                }
            }
            GuiAction::AgentPromptScroll {
                window_id,
                generation,
                delta_rows,
            } => {
                write_u16(out, *window_id);
                write_u64(out, *generation);
                write_u32(out, *delta_rows as u32);
            }
            GuiAction::AgentToolApproval {
                session_id,
                request_id,
                tool_call_id,
                decision,
            } => {
                check!(write_two_string16(out, session_id, request_id));
                check!(write_string16(out, tool_call_id));
                out.push(decision.byte());
            }
            GuiAction::ScrollToVisualRank {
                window_id,
                presentation_id,
                rank,
            } => {
                write_u16(out, *window_id);
                write_u64(out, *presentation_id);
                write_u32(out, *rank);
            }
            GuiAction::AgentReadRetainedOutput {
                message_id,
                retained_output_offer: offer,
            }
            | GuiAction::AgentFolderRecovery {
                message_id,
                folder_recovery_offer: offer,
            }
            | GuiAction::AgentOpenTranscriptSource {
                message_id,
                source_offer: offer,
            } => {
                write_u32(out, *message_id);
                write_bytes(out, offer);
            }
            GuiAction::AgentComposerSubmit {
                prompt_generation,
                attachment_offer,
            } => {
                write_u64(out, *prompt_generation);
                write_u64(out, *attachment_offer);
            }
            GuiAction::AgentQuestionAction {
                offer,
                step,
                action,
                index,
            } => {
                write_u64(out, *offer);
                out.push(step.get());
                out.push(action.get());
                out.push(index.get());
            }
            GuiAction::AgentStopTurn {
                session_id,
                request_id,
            }
            | GuiAction::AgentContinueTurn {
                session_id,
                request_id,
            } => check!(write_two_string16(out, session_id, request_id)),
            GuiAction::AgentComposerQueue {
                prompt_generation,
                attachment_offer,
                kind,
                session_id,
                request_id,
                sequence,
            } => {
                write_u64(out, *prompt_generation);
                write_u64(out, *attachment_offer);
                out.push(kind.byte());
                check!(write_two_string16(out, session_id, request_id));
                write_u64(out, *sequence);
            }
            GuiAction::AgentStartRemedy { remedy } => out.push(remedy.byte()),
            GuiAction::PickerFit { generation, rows } => {
                write_u32(out, *generation);
                write_u16(out, *rows);
            }
            GuiAction::TasksDrawerAction {
                offer,
                target_visible,
                input,
            } => {
                let mut flags: u8 = 0;
                match input {
                    TasksDrawerInput::Click { .. } => {}
                    TasksDrawerInput::Key { .. } => flags += 1,
                }
                if *target_visible {
                    flags += 2;
                }
                out.push(flags);
                write_u64(out, *offer);
                match input {
                    TasksDrawerInput::Click { row_id, action } => {
                        check!(write_string8(out, row_id));
                        check!(write_string8(out, action));
                    }
                    TasksDrawerInput::Key {
                        codepoint,
                        modifiers,
                    } => {
                        write_u32(out, *codepoint as u32);
                        out.push(*modifiers);
                    }
                }
            }
            GuiAction::AgentNotificationOpen { identity } => write_bytes(out, identity),
            GuiAction::WhichKeyPress {
                path,
                codepoint,
                modifiers,
            } => {
                check!(write_string16(out, path));
                write_u32(out, *codepoint as u32);
                out.push(*modifiers);
            }
            GuiAction::WhichKeyBack { path } => check!(write_string16(out, path)),
            GuiAction::AgentQueueAction(action) => check!(action.encode(out)),
            GuiAction::SubagentPeekAction(action) => check!(action.encode(out)),
            GuiAction::ActMenuAction(action) => match action {
                ActMenuAction::Pointer {
                    offer_id,
                    action_id,
                } => {
                    write_u64(out, *offer_id);
                    write_u16(out, *action_id);
                }
                ActMenuAction::PointerBound {
                    offer_id,
                    action_id,
                    target_visible,
                } => {
                    write_u64(out, *offer_id);
                    write_u16(out, *action_id);
                    push_flag(out, *target_visible);
                }
                ActMenuAction::Key {
                    offer_id,
                    codepoint,
                    modifiers,
                    target_visible,
                } => {
                    write_u64(out, *offer_id);
                    write_u32(out, *codepoint as u32);
                    out.push(*modifiers);
                    push_flag(out, *target_visible);
                }
                ActMenuAction::FilterText { offer_id, text } => {
                    write_u64(out, *offer_id);
                    out.push(0xFF);
                    check!(write_string32(out, text));
                }
            },
            GuiAction::ReviewRibbonAct {
                window_id,
                gutter_revision,
                kind,
                unit,
                source_line,
                byte_column,
                screen_row,
                screen_column,
            } => {
                write_u16(out, *window_id);
                write_u64(out, *gutter_revision);
                out.push(kind.byte());
                write_u64(out, *unit);
                write_u32(out, *source_line);
                write_u32(out, *byte_column);
                write_u16(out, *screen_row);
                write_u16(out, *screen_column);
            }
            GuiAction::ActMenuTarget(target) => match target {
                ActMenuTarget::Picker {
                    generation,
                    activation_id,
                } => {
                    out.push(0);
                    write_u32(out, *generation);
                    write_u32(out, *activation_id);
                }
                ActMenuTarget::Fold {
                    window_id,
                    generation,
                    source_line,
                } => {
                    out.push(1);
                    write_u16(out, *window_id);
                    write_u64(out, *generation);
                    write_u32(out, *source_line);
                }
                ActMenuTarget::FileTree {
                    generation,
                    item_id,
                } => {
                    out.push(2);
                    write_u64(out, *generation);
                    check!(write_string16(out, item_id));
                }
                ActMenuTarget::Approval {
                    session_id,
                    request_id,
                    tool_call_id,
                } => {
                    out.push(3);
                    check!(write_two_string16(out, session_id, request_id));
                    check!(write_string16(out, tool_call_id));
                }
                ActMenuTarget::TasksRow {
                    row_id,
                    approval_offer,
                } => {
                    out.push(4);
                    check!(write_string16(out, row_id));
                    write_u64(out, *approval_offer);
                }
            },
            GuiAction::OutputDrawerAction {
                offer,
                stream_instance,
                command,
            } => {
                write_u64(out, *offer);
                write_u32(out, *stream_instance);
                check!(command.encode(out));
            }
            GuiAction::SurfaceAction {
                surface_id,
                offer,
                action_id,
                row_id,
            } => {
                out.push(*surface_id);
                write_u64(out, *offer);
                check!(write_string8(out, action_id));
                write_u64(out, *row_id);
            }
            GuiAction::SurfaceActionPayload {
                surface_id,
                offer,
                action_id,
                row_id,
                aux_id,
                payload,
            } => {
                out.push(*surface_id);
                write_u64(out, *offer);
                check!(write_string8(out, action_id));
                write_u64(out, *row_id);
                write_u64(out, *aux_id);
                check!(write_string16(out, payload));
            }
            GuiAction::InstallOutputDrawerAction { offer, command } => {
                write_u64(out, *offer);
                let (kind, line) = match command {
                    InstallOutputDrawerCommand::Close => (0, 0),
                    InstallOutputDrawerCommand::Retry => (1, 0),
                    InstallOutputDrawerCommand::Select { line } => (2, *line),
                };
                out.push(kind);
                write_u32(out, line);
            }
            GuiAction::TaskReviewAction {
                window_id,
                generation,
                command,
            } => {
                write_u16(out, *window_id);
                write_u64(out, *generation);
                match command {
                    TaskReviewCommand::Press {
                        offer,
                        line,
                        field_index,
                    } => {
                        write_u64(out, *offer);
                        out.push(0);
                        write_u32(out, *line);
                        write_u16(out, *field_index);
                    }
                    TaskReviewCommand::Decision { offer, decision } => {
                        write_u64(out, *offer);
                        match decision {
                            TaskReviewDecision::Keep => out.push(1),
                            TaskReviewDecision::Reject => out.push(2),
                            TaskReviewDecision::KeepAll => out.push(3),
                            TaskReviewDecision::Diff => out.push(5),
                        }
                    }
                    TaskReviewCommand::Fit { columns, rows } => {
                        write_u64(out, 0);
                        out.push(4);
                        write_u16(out, *columns);
                        write_u16(out, *rows);
                    }
                }
            }
            GuiAction::SpaceLeaderGesture(gesture) => match gesture {
                SpaceLeaderGesture::Begin => out.push(0),
                SpaceLeaderGesture::Tap => out.push(1),
                SpaceLeaderGesture::RepeatInitial => out.push(2),
                SpaceLeaderGesture::RepeatNext => out.push(3),
                SpaceLeaderGesture::Chord {
                    codepoint,
                    modifiers,
                } => {
                    out.push(4);
                    write_u32(out, *codepoint as u32);
                    out.push(*modifiers);
                }
                SpaceLeaderGesture::Cancel => out.push(5),
            },
            GuiAction::TextCommit(commit) => match commit {
                TextCommit::Ordered { text } => {
                    out.push(0);
                    check!(write_string16(out, text));
                }
                TextCommit::DocumentComposition {
                    window_id,
                    presentation_id,
                    text,
                } => {
                    out.push(1);
                    write_u16(out, *window_id);
                    write_u64(out, *presentation_id);
                    check!(write_string16(out, text));
                }
            },
            GuiAction::DropFiles {
                drop_id,
                target,
                paths,
            } => {
                write_u32(out, *drop_id);
                match target {
                    DropTarget::Text(position) => {
                        out.push(0);
                        position.encode(out);
                    }
                    DropTarget::Transcript => out.push(1),
                }
                check!(write_string16_list(out, paths));
            }
            GuiAction::InlineObjectAction {
                object_id,
                operation,
            } => {
                write_u32(out, *object_id);
                match operation {
                    InlineObjectOperation::Open => out.push(0),
                    InlineObjectOperation::Remove => out.push(1),
                    InlineObjectOperation::Menu => out.push(2),
                    InlineObjectOperation::Move(position) => {
                        out.push(3);
                        position.encode(out);
                    }
                }
            }
        }
        Ok(())
    }
}

impl OutputDrawerCommand {
    fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        match self {
            OutputDrawerCommand::Close => out.push(0),
            OutputDrawerCommand::Visit { row_id } => {
                out.push(1);
                write_u32(out, *row_id);
            }
            OutputDrawerCommand::ToggleLevel { index } => {
                out.push(2);
                out.push(*index);
            }
            OutputDrawerCommand::ToggleSubsystem { index } => {
                out.push(3);
                out.push(*index);
            }
            OutputDrawerCommand::SetQuery { query } => {
                out.push(4);
                check!(write_string16(out, query));
            }
            OutputDrawerCommand::ResetFilters => out.push(5),
            OutputDrawerCommand::ScrollAway { row_id, scroll_seq } => {
                out.push(6);
                write_u32(out, *row_id);
                write_u32(out, *scroll_seq);
            }
            OutputDrawerCommand::FollowLatest => out.push(7),
            OutputDrawerCommand::Resize { height_percent } => {
                out.push(8);
                out.push(*height_percent);
            }
            OutputDrawerCommand::Select { row_id } => {
                out.push(9);
                write_u32(out, *row_id);
            }
            OutputDrawerCommand::OpenQuery => out.push(10),
            OutputDrawerCommand::OpenLevels => out.push(11),
            OutputDrawerCommand::OpenSubsystems => out.push(12),
            OutputDrawerCommand::ObserveViewport {
                row_id,
                resume_generation,
            } => {
                out.push(13);
                write_u32(out, *row_id);
                write_u32(out, *resume_generation);
            }
        }
        Ok(())
    }
}
