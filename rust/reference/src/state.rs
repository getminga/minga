//! The neutral form of the committed frontend state.
//!
//! Both the reference and the model under test turn their committed state into these types, and the harness compares the two with `==`. There are two forms: `Committed`, which every model builds, and `Conversation`, the agent conversation, which a model builds once it implements `crate::harness::ConversationModel`. Everything here is plain data: `Vec`s, integers and the plain structs `minga-wire` generates. Nothing is shared, nothing borrows a packet, and two states that mean the same thing are equal field for field, because every list has one stated order.

use minga_wire::generated::messages::{
    Annotation, ComposerHint, DiagnosticRange, DocumentHighlight, GuiAgentChatContextUsage,
    GuiAgentChatContinueTarget, GuiAgentChatDraftAttachments, GuiAgentChatQueueTarget,
    GuiWindowContentGeometry, GuiWindowContentScrollPresentation, GuiWindowContentSelection,
    SearchMatch, Span, ThinkingOption,
};
use minga_wire::hand::agent_conversation::TranscriptMessage;
use minga_wire::hand::gui_agent_chat::{
    ChatLifecycle, ChatPrompt, CompletionList, QuestionCard, StopTarget,
};
use minga_wire::hand::gui_resident_semantics::{ResidentCursorline, ResidentSelection};

/// Everything a frame can change and a later frame can depend on.
///
/// `Committed::default()` is the state of a new process: no frame, no theme, no fonts, no windows.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Committed {
    /// The frame this state was published from, or `None` before the first publish.
    pub identity: Option<Identity>,
    /// The theme, one entry per slot, in ascending slot order. Empty before the first theme.
    pub theme: Vec<ThemeColor>,
    /// The registered fonts, one entry per id, in ascending id order. Font 0 is the primary font and is never listed unless a `register_font` names it.
    pub fonts: Vec<Font>,
    /// The retained windows, one entry per window id, in ascending id order.
    pub windows: Vec<Window>,
}

impl Committed {
    /// The `frame_seq` a status reports as last applied: the committed frame's, or 0 before the first publish.
    pub fn last_applied_frame_seq(&self) -> u32 {
        match &self.identity {
            Some(identity) => identity.frame_seq,
            None => 0,
        }
    }

    /// The window with this id, if it is retained.
    pub fn window(&self, window_id: u16) -> Option<&Window> {
        self.windows
            .iter()
            .find(|window| window.window_id == window_id)
    }
}

/// The identity of the committed frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Identity {
    pub generation: u32,
    pub frame_seq: u32,
}

/// One theme slot and its colour.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ThemeColor {
    pub slot: u8,
    /// 0xRRGGBB.
    pub rgb: u32,
}

/// One registered font.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Font {
    pub id: u8,
    /// The family name, as sent.
    pub name: Vec<u8>,
}

/// How a window's rows relate to the document (`docs/GUI_PROTOCOL.md`, the `gui_window_content` header flags).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum StoreMode {
    /// The rows are the viewport and its overscan. Each row carries its own buffer line.
    #[default]
    Windowed,
    /// The rows are the whole unwrapped document (header flag 0x04). A row's line is the sum of the source-line counts before it, and closed folds hide rows instead of removing them.
    Resident,
    /// The rows are the whole wrapped document (header flag 0x08).
    ResidentWrapped,
}

/// One retained window.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Window {
    pub window_id: u16,
    pub content_epoch: u32,
    pub mode: StoreMode,
    pub cursor: Cursor,
    pub scroll_left: u16,
    /// Every row of the store, in store order, hidden rows included.
    pub rows: Vec<Row>,
    /// The store rows closed folds hide, ascending. Always empty outside `StoreMode::Resident`.
    pub hidden_rows: Vec<HiddenRange>,
    /// Section 0x03. `None` when no selection is committed, which includes a section whose type is 0.
    pub selection: Option<GuiWindowContentSelection>,
    /// Section 0x04.
    pub search_matches: Vec<SearchMatch>,
    /// Section 0x05.
    pub diagnostic_ranges: Vec<DiagnosticRange>,
    /// Section 0x06, or the hover source of an overlay delta on a resident window.
    pub document_highlights: Vec<DocumentHighlight>,
    /// Section 0x07.
    pub annotations: Vec<Annotation>,
    /// Section 0x08.
    pub geometry: Option<GuiWindowContentGeometry>,
    /// Section 0x09, or the cursorline of an overlay delta.
    pub cursorline: Option<Cursorline>,
    /// Section 0x0A.
    pub scroll_presentation: Option<GuiWindowContentScrollPresentation>,
    /// What the last `gui_resident_semantics` (0xA9) left for this window. Always `None` in a windowed store. A wrapped resident store always has it once committed; an unwrapped one has it once the BEAM has sent one.
    pub semantics: Option<Semantics>,
}

/// The semantics a resident window holds beside its rows (`gui_resident_semantics`, 0xA9), without its diagnostics and annotations, which the reference does not model.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Semantics {
    /// The content epoch the semantics were sent for. In committed state it is the window's.
    pub content_epoch: u32,
    /// `result_semantic_revision` of the last update.
    pub revision: u32,
    /// `target_row_revision` of the last update.
    pub row_revision: u32,
    /// The number of rows the semantics describe. In committed state it is the window's row count.
    pub row_count: u32,
    pub first_row_id: u64,
    pub last_row_id: u64,
    /// Flag 0x01 of the last update.
    pub cursor_eligible: bool,
    pub cursor_row: u32,
    pub cursor_col: u16,
    pub cursorline: Option<ResidentCursorline>,
    pub selection: Option<ResidentSelection>,
    pub tab_width: u8,
    pub active_guide_col: u16,
    pub guide_cols: Vec<u16>,
    /// The indent-guide level of every row, by store index.
    pub guide_levels: Vec<u16>,
}

/// A window's cursor.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Cursor {
    pub visible: bool,
    pub row: u16,
    pub col: u16,
    /// The wire byte: 0 block, 1 beam, 2 underline.
    pub shape: u8,
}

/// A window's cursorline.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Cursorline {
    pub row: u16,
    /// 0xRRGGBB.
    pub bg: u32,
}

/// A run of store rows a closed fold hides.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct HiddenRange {
    pub start_row: u32,
    pub row_count: u32,
}

/// One row, whole.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Row {
    /// 0 normal, 1 fold_start, 2 virtual_line, 3 block_decoration, 4 wrap_continuation.
    pub row_type: u8,
    pub row_id: u64,
    /// The buffer line the row shows. In a windowed store it is the value the row was sent with. In a resident store it is the row's source line by the store's own rule (`crate::rows::source_lines`), whatever value the row was sent with, because a retained row moves when lines are inserted above it.
    pub buf_line: u32,
    pub content_hash: u32,
    pub source_lines: u32,
    /// The text bytes, as sent. The harness only generates valid UTF-8; what a model does with other bytes is its own decision.
    pub text: Vec<u8>,
    pub spans: Vec<Span>,
    pub inline_objects: Vec<InlineObject>,
}

/// One inline object of a row.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct InlineObject {
    pub start_col: u16,
    pub end_col: u16,
    pub kind: u8,
    pub object_id: u32,
    pub label: Vec<u8>,
    pub accessibility_label: Vec<u8>,
}

/// The agent conversation a frontend holds between frames: the chat chrome, the main transcript and the subagent peek.
///
/// It is a second neutral form beside `Committed`, compared by `crate::harness::ConversationModel`. It is kept apart from `Committed` so that a model which does not hold the conversation yet still builds a `Committed` and passes `frame_model_tests!`. A frame replaces both or neither.
///
/// `Conversation::default()` is the state of a new process: a hidden chat, an unseeded transcript and no peek pane.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Conversation {
    /// What the last applied `gui_agent_chat` (0x78) left.
    pub chat: Chat,
    /// The main transcript (`gui_agent_transcript`, 0x86).
    pub transcript: HeldTranscript,
    /// The subagent peek: the open pane and the child transcript it shows (`gui_subagent_peek`, 0xAF, and `gui_subagent_peek_transcript`, 0xB0). `None` while no pane is open.
    pub peek: Option<Peek>,
}

/// One resident transcript: the messages a frontend holds, in order, and what an append is checked against.
///
/// `HeldTranscript::default()` is a transcript no full replace has set: not seeded, epoch 0, not truncated, no messages. A transcript that is not seeded is always exactly that value.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct HeldTranscript {
    /// Whether a full replace has set this transcript. An append needs a seeded transcript, and a seeded transcript may hold no messages.
    pub seeded: bool,
    /// The epoch of the full replace that seeded it.
    pub epoch: u32,
    /// The `truncated` flag of the last update applied.
    pub truncated: bool,
    /// The messages in order, each with its id and its body exactly as the wire crate decoded it. The store is positional: nothing here requires ids to be unique.
    pub messages: Vec<TranscriptMessage>,
}

/// The open subagent peek pane.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Peek {
    /// The token of the pane's child, as sent. A pane with another token is another child.
    pub token: Vec<u8>,
    /// The child's transcript. Not seeded until the child's first full replace.
    pub transcript: HeldTranscript,
}

/// The agent chat chrome: what one `gui_agent_chat` says, section by section, with the value an absent section takes.
///
/// `Chat::default()` is a hidden chat, and every hidden chat is that value: what a frontend still remembers of a chat it has hidden is not state, because the next visible chat sets every field.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Chat {
    /// Section 0x01, `visible` not 0. Absent: hidden.
    pub visible: bool,
    /// Section 0x01, the agent status byte as sent. Absent: 0.
    pub status: u8,
    /// Section 0x02. Absent: empty.
    pub model: Vec<u8>,
    /// Section 0x08. Absent: empty.
    pub thinking_level: Vec<u8>,
    /// Section 0x03. Absent: an empty prompt of one line and one visible row, with the cursor at 0, 0 and mode 0.
    pub prompt: ChatPrompt,
    /// Section 0x09. Absent: false.
    pub input_focused: bool,
    /// Section 0x07, when it is visible. Absent or hidden: `None`.
    pub completion: Option<CompletionList>,
    /// Section 0x0A. Absent: no attachments and offer 0.
    pub draft_attachments: GuiAgentChatDraftAttachments,
    /// Section 0x0B. Absent: `None`.
    pub question: Option<QuestionCard>,
    /// Section 0x0C. Absent: `None`.
    pub stop_target: Option<StopTarget>,
    /// Section 0x0D, the generation as sent. Absent: 0, which is also what a section that carries 0 leaves.
    pub prompt_presentation: u64,
    /// Section 0x0E. Absent: `None`.
    pub queue_target: Option<GuiAgentChatQueueTarget>,
    /// Section 0x0F, as sent. Absent: `None`, a live conversation.
    pub lifecycle: Option<ChatLifecycle>,
    /// Section 0x10. Absent: none.
    pub composer_hints: Vec<ComposerHint>,
    /// Section 0x11. Absent: `None`.
    pub continue_target: Option<GuiAgentChatContinueTarget>,
    /// Section 0x12. Absent: empty.
    pub title: Vec<u8>,
    /// Section 0x13. Absent: `None`.
    pub context_usage: Option<GuiAgentChatContextUsage>,
}

impl Default for Chat {
    fn default() -> Chat {
        Chat {
            visible: false,
            status: 0,
            model: Vec::new(),
            thinking_level: Vec::new(),
            prompt: ChatPrompt {
                prompt: Vec::new(),
                line_count: 1,
                cursor_line: 0,
                cursor_col: 0,
                vim_mode: 0,
                visible_rows: 1,
            },
            input_focused: false,
            completion: None,
            draft_attachments: GuiAgentChatDraftAttachments::default(),
            question: None,
            stop_target: None,
            prompt_presentation: 0,
            queue_target: None,
            lifecycle: None,
            composer_hints: Vec::new(),
            continue_target: None,
            title: Vec::new(),
            context_usage: None,
        }
    }
}

/// The chat chrome sections added in Protocols 100 to 109 (`0x14` to `0x17`).
///
/// Kept separate from `Chat` so models that implement `ConversationModel` alone keep building `Chat` unchanged until they opt in to `ConversationProto109Model`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ChatExtensions {
    /// Section 0x14. Absent: empty.
    pub pending_model_change: Vec<u8>,
    /// Section 0x15. Absent: none.
    pub thinking_options: Vec<ThinkingOption>,
    /// Section 0x16: `None` when absent, `Some(true)` when focused (`focused != 0`), `Some(false)` when unfocused (`focused == 0`).
    pub pane_label: Option<bool>,
    /// Section 0x17. Absent: empty.
    pub model_pill: Vec<u8>,
}
