//! One frame transaction: what it is (`Frame`), whether it applies to the committed model (`validate`), and the status the frontend sends for it (`status`).
//!
//! `validate` never changes the committed model. It builds the frame's model beside it, from a copy that shares every store with it (an `imbl` clone), and returns that model only when every check has passed; a frame that fails drops what it built. `crate::Model::apply` publishes the result in one assignment. The checks and their order are the reference model's (`rust/reference/src/reference.rs`, `decide`), so a frame gets the same status here as there.

use imbl::OrdMap;
use minga_wire::Command;
use minga_wire::generated::enums::{
    AgentApprovalDecision, FrameRejectionDisposition, FrameRejectionReason,
};
use minga_wire::hand::agent_conversation::{
    ApprovalCard, MessageBody, Transcript, TranscriptMessage,
};
use minga_wire::hand::begin_frame::BeginFrame;
use minga_wire::hand::commit_frame::CommitFrame;
use minga_wire::hand::gui_agent_chat::{
    AgentChatSection, GuiAgentChat, LifecycleRemedy, QuestionCard,
};
use minga_wire::hand::gui_resident_semantics::{GuiResidentSemantics, ResidentMode};
use minga_wire::hand::gui_theme::GuiTheme;
use minga_wire::outbound::{FrameApplied, FrameRejected, Outbound, WindowRefMiss};

use crate::conversation::Staged;
use crate::model::{Committed, Font, Identity, Theme, ThemeColor};
use crate::pure::admission::{Admission, Ending, admit};
use crate::pure::conversation_text::{message_text_is_utf8, section_text_is_utf8};
use crate::pure::refusal::{
    ApprovalActionValues, ChatSection, ChatSectionPayload, ConversationCommand,
    QuestionOptionValues, QuestionValues, TranscriptEntry, TranscriptPayload, any_refused,
};
use crate::pure::rows::StoreMode;
use crate::pure::text::checked_text;
use crate::pure::theme::has_required_slots;
use crate::semantics::{apply_semantics, semantics_fit};
use crate::window::{
    Fault, Window, stage_overlay_delta, stage_rows_delta, stage_viewport_delta,
    stage_window_content,
};

/// How a transaction ended.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FrameEnd<'a> {
    /// Its `commit_frame` arrived.
    Commit(&'a CommitFrame),
    /// The packet ended, or another `begin_frame` arrived, before its `commit_frame`.
    Truncated,
    /// A command after its `begin_frame` did not decode.
    DecodeFailure,
}

/// One whole transaction, borrowed from wherever it was decoded: its `begin_frame`, the commands after it, and how it ended.
#[derive(Clone, Copy, Debug)]
pub struct Frame<'a> {
    pub begin: &'a BeginFrame,
    /// The commands between `begin_frame` and the end of the transaction, in wire order.
    pub commands: &'a [Command],
    pub end: FrameEnd<'a>,
}

impl FrameEnd<'_> {
    /// The ending as plain values, for the admission rule (`crate::pure::admission::admit`).
    pub fn ending(self) -> Ending {
        match self {
            FrameEnd::Commit(commit) => Ending::Commit {
                frame_seq: commit.frame_seq,
            },
            FrameEnd::Truncated => Ending::Truncated,
            FrameEnd::DecodeFailure => Ending::DecodeFailure,
        }
    }
}

impl Frame<'_> {
    pub fn is_keyframe(&self) -> bool {
        self.begin.base_frame_seq == 0
    }
}

/// The status the frontend sends for a frame. Each carries the generation and `frame_seq` of the frame it answers; a rejection and a reference miss also carry the last applied `frame_seq`, which for `frame_applied` is the frame itself.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Status {
    /// The frame's model is published.
    Applied(FrameApplied),
    /// The frame changed nothing, and the BEAM recovers with a keyframe.
    Rejected(FrameRejected),
    /// A delta referred to a window or row the model does not hold. The frame changed nothing, and the BEAM replaces that window on the same base.
    RefMiss(WindowRefMiss),
}

impl Status {
    /// The message the writer sends.
    pub fn into_outbound(self) -> Outbound {
        match self {
            Status::Applied(status) => Outbound::FrameApplied(status),
            Status::Rejected(status) => Outbound::FrameRejected(status),
            Status::RefMiss(status) => Outbound::WindowRefMiss(status),
        }
    }
}

/// What a frame does to the committed model.
#[derive(Clone, Debug)]
pub enum Decision {
    /// The frame is from an older generation. Nothing changes and no status is sent.
    Drop,
    /// The frame is rejected. Nothing changes.
    Reject(FrameRejectionReason),
    /// A delta refers to a window or row the model does not hold. Nothing changes.
    RefMiss { window_id: u16 },
    /// The frame is valid, and this is the whole model it leaves.
    Publish(Committed),
}

/// Decides one frame against `committed`, without changing it. The checks run in this order, and the first that fails decides the frame. Checks 1 to 4 are the admission rule, `crate::pure::admission::admit`, which nothing else decides, apart from the refused conversation value of check 2: `validate` checks that once `admit` has not dropped the frame, and it outranks any rejection `admit` gives.
///
/// 1. **Generation.** A frame from a generation lower than the committed frame's is dropped with no status.
/// 2. **The transaction is whole.** A frame with an agent conversation value the macOS decoder refuses (`crate::pure::refusal`) did not decode, and is `decode_failure` however it ends. A truncated frame is `truncation`, a frame that did not decode is `decode_failure`, and a `commit_frame` for another `frame_seq` is `commit_sequence_mismatch`.
/// 3. **The frame is new.** A `frame_seq` not greater than the committed one is `frame_sequence_not_increasing`.
/// 4. **The base is the committed frame.** A delta on another base, or before any frame is committed, is `base_sequence_mismatch`.
/// 5. **Every command stages** onto the frame's own model. A keyframe's starts with no windows and no subagent peek; the theme, the fonts, the chat and the main transcript are kept. The first fault stops the frame.
/// 6. **The finished model is valid** (`finish`).
/// 7. **A hidden chat drops the main transcript** the frame publishes (`crate::conversation::Staged::finish`).
///
/// A missing reference is `window_ref_miss` in a delta and `missing_window_reference` in a keyframe, which refers to nothing retained.
pub fn validate(committed: &Committed, incoming: &Frame<'_>) -> Decision {
    let begin = incoming.begin;
    let admission = admit(
        committed.identity,
        begin.generation,
        begin.frame_seq,
        begin.base_frame_seq,
        incoming.end.ending(),
    );
    // A refused conversation value is a frame that did not decode, and only the generation check comes before it, so it outranks every rejection `admit` gives (`rust/reference/src/reference.rs`, `decide_with`, check 2).
    if admission != Admission::Drop {
        let refusal_cmds = conversation_commands(incoming.commands);
        if any_refused(&refusal_cmds) {
            return Decision::Reject(FrameRejectionReason::DecodeFailure);
        }
    }
    let keyframe = match admission {
        Admission::Drop => return Decision::Drop,
        Admission::Reject(reason) => return Decision::Reject(reason),
        Admission::Keyframe => true,
        Admission::Delta => false,
    };
    let mut candidate = Candidate::new(committed, keyframe);
    match candidate.build(incoming.commands, keyframe) {
        Ok(()) => {
            let conversation = candidate.conversation.finish();
            let mut state = candidate.state;
            state.conversation = conversation;
            state.identity = Some(Identity {
                generation: begin.generation,
                frame_seq: begin.frame_seq,
            });
            Decision::Publish(state)
        }
        Err(Fault::Reject(reason)) => Decision::Reject(reason),
        Err(Fault::MissingReference { window_id }) => missing_reference(keyframe, window_id),
    }
}

/// The decision for a missing reference: `missing_window_reference` in a keyframe, which refers to nothing retained, and a reference miss in a delta.
fn missing_reference(keyframe: bool, window_id: u16) -> Decision {
    if keyframe {
        Decision::Reject(FrameRejectionReason::MissingWindowReference)
    } else {
        Decision::RefMiss { window_id }
    }
}

/// The status for a frame `validate` decided, from a model whose last applied `frame_seq` was `last_applied_frame_seq` before the frame. `None` for a dropped frame. `frame_applied` comes only from `Decision::Publish`.
pub fn status(
    incoming: &Frame<'_>,
    last_applied_frame_seq: u32,
    decision: &Decision,
) -> Option<Status> {
    let generation = incoming.begin.generation;
    let frame_seq = incoming.begin.frame_seq;
    match decision {
        Decision::Drop => None,
        Decision::Reject(reason) => Some(Status::Rejected(FrameRejected {
            generation,
            frame_seq,
            last_applied_frame_seq,
            reason: reason.to_wire(),
            disposition: FrameRejectionDisposition::RetryableRecovery.to_wire(),
        })),
        Decision::RefMiss { window_id } => Some(Status::RefMiss(WindowRefMiss {
            generation,
            frame_seq,
            last_applied_frame_seq,
            window_id: *window_id,
        })),
        Decision::Publish(_) => Some(Status::Applied(FrameApplied {
            generation,
            frame_seq,
        })),
    }
}

/// The `gui_resident_semantics` a wrapped resident window is waiting for.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Owed {
    /// A `gui_window_content` set the rows: a keyframe (mode 0).
    Hydration,
    /// A `gui_window_rows_delta` spliced the rows: a delta (mode 1) with the same `(start, delete count, insert count)` splices.
    Splices(Vec<(u32, u32, u32)>),
}

const INVALID_ROWS: Fault = Fault::Reject(FrameRejectionReason::InvalidRetainedRows);

/// The model a frame is building, and what it has to remember until the frame is whole.
struct Candidate<'c> {
    state: Committed,
    /// The committed model, for what the windows held when a delta began. `None` for a keyframe, which starts from nothing.
    before: Option<&'c Committed>,
    carries_theme: bool,
    /// The windows named by commands that do not hold window content, in the order named.
    referenced_windows: Vec<u16>,
    /// The windows a command changed. Only these can have become invalid, because a window no command names is as it was when it was last checked.
    touched: Vec<u16>,
    /// Rows this frame built whose spans name a font other than 0, as (window, row id). A row the frame did not build was checked when it was committed, and fonts are never unregistered.
    font_rows: Vec<(u16, u64)>,
    owed_semantics: Vec<u16>,
    owed_wrapped: Vec<(u16, Owed)>,
    /// The agent conversation the frame is building. `state` keeps the committed one until the frame publishes.
    conversation: Staged,
}

impl<'c> Candidate<'c> {
    /// The candidate a frame starts from: a keyframe's has no windows and remembers nothing before it, and a delta's is the committed model. Each branch returns its own candidate, so the borrow of `committed` is never joined across the branches.
    fn new(committed: &'c Committed, keyframe: bool) -> Candidate<'c> {
        if keyframe {
            let mut state = committed.clone();
            state.windows = OrdMap::new();
            return Candidate::starting(state, None);
        }
        Candidate::starting(committed.clone(), Some(committed))
    }

    /// A keyframe is the candidate with nothing `before` it, and its conversation starts without the peek (`crate::conversation::Staged::new`).
    fn starting(state: Committed, before: Option<&'c Committed>) -> Candidate<'c> {
        let conversation = Staged::new(&state.conversation, before.is_none());
        Candidate {
            state,
            before,
            carries_theme: false,
            referenced_windows: Vec::new(),
            touched: Vec::new(),
            font_rows: Vec::new(),
            owed_semantics: Vec::new(),
            owed_wrapped: Vec::new(),
            conversation,
        }
    }

    /// Stages every command in order and then checks the finished model (`finish`). The first fault stops the frame.
    fn build(&mut self, commands: &[Command], keyframe: bool) -> Result<(), Fault> {
        match self.stage_all(commands) {
            Ok(()) => self.finish(keyframe),
            Err(fault) => Err(fault),
        }
    }

    /// Stages each command in wire order, stopping at the first fault.
    fn stage_all(&mut self, commands: &[Command]) -> Result<(), Fault> {
        let mut index = 0;
        while index < commands.len() {
            self.stage(&commands[index])?;
            index += 1;
        }
        Ok(())
    }

    fn touch(&mut self, window_id: u16) {
        if !self.touched.contains(&window_id) {
            self.touched.push(window_id);
        }
    }

    /// Notes the rows of `window_id` that name registered fonts, after a command that may have built rows. Only full rows are new; a ref is a row the store already held.
    fn note_font_rows(&mut self, window_id: u16, command: &Command) {
        let Some(window) = self.state.windows.get(&window_id) else {
            return;
        };
        let store = window.store();
        let mut note = |row_id: u64| {
            if store
                .row_by_id(row_id)
                .is_some_and(|row| row.uses_registered_fonts())
            {
                self.font_rows.push((window_id, row_id));
            }
        };
        match command {
            Command::GuiWindowContent(content) => {
                if let Some(list) = &content.rows {
                    list.rows.iter().for_each(|row| note(row.row_id));
                }
            }
            Command::GuiWindowViewportDelta(delta) => {
                if let Some(list) = &delta.rows {
                    full_rows(&list.entries).for_each(&mut note);
                }
            }
            Command::GuiWindowRowsDelta(delta) => {
                if let Some(list) = &delta.rows {
                    full_rows(&list.entries).for_each(&mut note);
                }
                if let Some(splices) = &delta.row_splices {
                    full_rows(&splices.entries).for_each(&mut note);
                }
            }
            _ => {}
        }
    }

    /// Whether the window held semantics when the frame began or holds some now.
    fn has_semantics(&self, window_id: u16) -> bool {
        let had = self
            .before
            .and_then(|before| before.windows.get(&window_id))
            .is_some_and(|window| window.semantics().is_some());
        had || self
            .state
            .windows
            .get(&window_id)
            .is_some_and(|window| window.semantics().is_some())
    }

    fn owe_semantics(&mut self, window_id: u16) {
        if !self.owed_semantics.contains(&window_id) {
            self.owed_semantics.push(window_id);
        }
    }

    /// The pairing rule after a `gui_window_content`: a wrapped resident window owes a hydration, an unwrapped one owes its semantics again when it has had any, and a windowed one owes nothing.
    fn after_window_content(&mut self, window_id: u16) {
        let Some(mode) = self.state.windows.get(&window_id).map(Window::mode) else {
            return;
        };
        self.owed_wrapped.retain(|(id, _)| *id != window_id);
        match mode {
            StoreMode::ResidentWrapped => self.owed_wrapped.push((window_id, Owed::Hydration)),
            StoreMode::Resident => {
                if self.has_semantics(window_id) {
                    self.owe_semantics(window_id);
                }
            }
            StoreMode::Windowed => self.owed_semantics.retain(|id| *id != window_id),
        }
    }

    /// The pairing rule after a row delta. `splices` are a splice-form `gui_window_rows_delta`'s, and `None` for a snapshot. A spliced wrapped window owes a delta 0xA9 with the same splices, and a second spliced row delta before it is invalid; an empty splice list owes nothing. An unwrapped resident window owes its semantics again when it has had any.
    fn after_row_delta(
        &mut self,
        window_id: u16,
        splices: Option<Vec<(u32, u32, u32)>>,
    ) -> Result<(), Fault> {
        let Some(mode) = self.state.windows.get(&window_id).map(Window::mode) else {
            return Ok(());
        };
        match (mode, splices) {
            (StoreMode::ResidentWrapped, Some(splices)) if !splices.is_empty() => {
                if self.owed_wrapped.iter().any(|(id, _)| *id == window_id) {
                    return Err(INVALID_ROWS);
                }
                self.owed_wrapped.push((window_id, Owed::Splices(splices)));
            }
            (StoreMode::Resident, _) if self.has_semantics(window_id) => {
                self.owe_semantics(window_id);
            }
            _ => {}
        }
        Ok(())
    }

    /// `gui_resident_semantics` (0xA9). Every fault is `invalid_retained_rows`. The window must be held; on a wrapped window the update must be the one it is waiting for (a keyframe after a `gui_window_content`, the same splices after a spliced row delta, no splices otherwise); and the update must be valid for the rows as staged (`crate::semantics::apply_semantics`). It settles what the window owed.
    fn stage_semantics(&mut self, update: &GuiResidentSemantics) -> Result<(), Fault> {
        let window_id = update.window_id;
        let Some(window) = self.state.windows.get(&window_id) else {
            return Err(INVALID_ROWS);
        };
        if window.mode() == StoreMode::ResidentWrapped {
            let owed = self
                .owed_wrapped
                .iter()
                .find(|(id, _)| *id == window_id)
                .map(|(_, owed)| owed);
            let matches = match owed {
                Some(Owed::Hydration) => update.mode == ResidentMode::Keyframe,
                Some(Owed::Splices(expected)) => {
                    update.mode == ResidentMode::Delta
                        && expected.len() == update.row_splices.len()
                        && expected
                            .iter()
                            .zip(&update.row_splices)
                            .all(|(expected, sent)| {
                                *expected == (sent.start_row, sent.delete_count, sent.insert_count)
                            })
                }
                None => update.row_splices.is_empty(),
            };
            if !matches {
                return Err(INVALID_ROWS);
            }
        }
        let semantics = apply_semantics(
            window.mode(),
            window.content_epoch(),
            window.store(),
            window.semantics(),
            update,
        )
        .ok_or(INVALID_ROWS)?;
        if let Some(window) = self.state.windows.get_mut(&window_id) {
            window.set_semantics(semantics);
        }
        self.touch(window_id);
        self.owed_semantics.retain(|id| *id != window_id);
        self.owed_wrapped.retain(|(id, _)| *id != window_id);
        Ok(())
    }

    /// Stages one command onto the frame's model. `gui_theme` replaces the theme; `register_font` adds or renames a font; the four window commands do what `crate::window` says and then record what the pairing rule owes; `gui_resident_semantics` does what `stage_semantics` says; `gui_gutter`, `gui_indent_guides` and `gui_text_presentation` name a window the frame must hold; the four agent conversation commands do what `crate::conversation::Staged::stage` says. Every other command changes nothing here and cannot fail.
    fn stage(&mut self, command: &Command) -> Result<(), Fault> {
        match command {
            Command::GuiTheme(theme) => {
                self.state.theme = theme_of(theme);
                self.carries_theme = true;
                Ok(())
            }
            Command::RegisterFont(font) => {
                self.state.fonts.insert(
                    font.font_id,
                    Font {
                        id: font.font_id,
                        family: font_family(&font.name).into(),
                    },
                );
                Ok(())
            }
            Command::GuiWindowContent(content) => {
                stage_window_content(&mut self.state.windows, content)?;
                if let Some(header) = &content.header {
                    self.touch(header.window_id);
                    self.note_font_rows(header.window_id, command);
                    self.after_window_content(header.window_id);
                }
                Ok(())
            }
            Command::GuiWindowViewportDelta(delta) => {
                stage_viewport_delta(&mut self.state.windows, delta)?;
                match &delta.header {
                    Some(header) => {
                        self.touch(header.window_id);
                        self.note_font_rows(header.window_id, command);
                        self.after_row_delta(header.window_id, None)
                    }
                    None => Ok(()),
                }
            }
            Command::GuiWindowRowsDelta(delta) => {
                stage_rows_delta(&mut self.state.windows, delta)?;
                let splices = delta.row_splices.as_ref().map(|list| {
                    list.splices
                        .iter()
                        .map(|splice| (splice.start_index, splice.delete_count, splice.entry_count))
                        .collect()
                });
                match &delta.header {
                    Some(header) => {
                        self.touch(header.window_id);
                        self.note_font_rows(header.window_id, command);
                        self.after_row_delta(header.window_id, splices)
                    }
                    None => Ok(()),
                }
            }
            Command::GuiResidentSemantics(update) => self.stage_semantics(update),
            Command::GuiWindowOverlayDelta(delta) => {
                stage_overlay_delta(&mut self.state.windows, delta)?;
                self.touch(delta.window_id);
                Ok(())
            }
            Command::GuiGutter(gutter) => {
                if let Some(window) = &gutter.window {
                    self.referenced_windows.push(window.window_id);
                }
                Ok(())
            }
            Command::GuiIndentGuides(guides) => {
                self.referenced_windows.push(guides.window_id);
                Ok(())
            }
            Command::GuiTextPresentation(presentation) => {
                self.referenced_windows.push(presentation.window_id);
                Ok(())
            }
            Command::GuiAgentTranscript(_)
            | Command::GuiSubagentPeek(_)
            | Command::GuiSubagentPeekTranscript(_)
            | Command::GuiAgentChat(_) => self.conversation.stage(command),
            _ => Ok(()),
        }
    }

    /// Checks the model a frame leaves once every command has staged, in order: a keyframe carries a theme (`missing_theme`); a theme the frame carries has every required slot (`incomplete_theme`); every window a gutter, indent-guide or text-presentation command named is held (a missing reference, for the lowest id); every resident window it changed is a valid final store, which also resolves its anchor; the semantics of every window it changed describe its rows; no window still owes a `gui_resident_semantics`; and every span of a row it built names font 0 or a registered font (`missing_font_resource`).
    fn finish(&mut self, keyframe: bool) -> Result<(), Fault> {
        if keyframe && !self.carries_theme {
            return Err(Fault::Reject(FrameRejectionReason::MissingTheme));
        }
        if self.carries_theme && !self.state.theme.is_complete() {
            return Err(Fault::Reject(FrameRejectionReason::IncompleteTheme));
        }
        let missing = self
            .referenced_windows
            .iter()
            .filter(|window_id| !self.state.windows.contains_key(*window_id))
            .min();
        if let Some(window_id) = missing {
            return Err(Fault::MissingReference {
                window_id: *window_id,
            });
        }
        for window_id in &self.touched {
            if let Some(window) = self.state.windows.get_mut(window_id)
                && window.mode() != StoreMode::Windowed
                && !window.settle_resident()
            {
                return Err(INVALID_ROWS);
            }
        }
        for window_id in &self.touched {
            if let Some(window) = self.state.windows.get(window_id)
                && let Some(semantics) = window.semantics()
                && !semantics_fit(semantics, window.content_epoch(), window.store())
            {
                return Err(INVALID_ROWS);
            }
        }
        if !self.owed_semantics.is_empty() || !self.owed_wrapped.is_empty() {
            return Err(INVALID_ROWS);
        }
        for (window_id, row_id) in &self.font_rows {
            let Some(row) = self
                .state
                .windows
                .get(window_id)
                .and_then(|window| window.store().row_by_id(*row_id))
            else {
                continue;
            };
            if row
                .spans()
                .iter()
                .any(|span| span.font_id != 0 && !self.state.fonts.contains_key(&span.font_id))
            {
                return Err(Fault::Reject(FrameRejectionReason::MissingFontResource));
            }
        }
        Ok(())
    }
}

/// The row ids of the full rows among `entries`.
fn full_rows(
    entries: &[minga_wire::hand::window_rows::RowEntry],
) -> impl Iterator<Item = u64> + '_ {
    entries.iter().filter_map(|entry| match entry {
        minga_wire::hand::window_rows::RowEntry::Full(row) => Some(row.row_id),
        minga_wire::hand::window_rows::RowEntry::Ref { .. } => None,
    })
}

/// The theme a `gui_theme` sets: one colour per slot, the last one sent for a slot.
fn theme_of(theme: &GuiTheme) -> Theme {
    let mut colors: [Option<u32>; 256] = [None; 256];
    for slot in &theme.slots {
        colors[slot.slot_id as usize] =
            Some((u32::from(slot.r) << 16) | (u32::from(slot.g) << 8) | u32::from(slot.b));
    }
    let mut present = [false; 256];
    let mut list = Vec::with_capacity(theme.slots.len());
    for (slot, color) in colors.iter().enumerate() {
        if let Some(rgb) = color {
            present[slot] = true;
            list.push(ThemeColor {
                slot: slot as u8,
                rgb: *rgb,
            });
        }
    }
    Theme::new(list.into(), has_required_slots(&present))
}

/// A registered font's family name: the checked text, or empty when the bytes are not UTF-8, which a surface reads as "use the primary font". macOS falls back to its default family name in the same case (`ProtocolDecoder.swift` line 542).
fn font_family(name: &[u8]) -> &str {
    checked_text(name).unwrap_or("")
}

/// Whether `commands` carries any agent conversation command the refusal rule inspects.
fn has_conversation_command(commands: &[Command]) -> bool {
    let mut index = 0;
    while index < commands.len() {
        match &commands[index] {
            Command::GuiAgentChat(_)
            | Command::GuiAgentTranscript(_)
            | Command::GuiSubagentPeekTranscript(_) => return true,
            _ => {}
        }
        index += 1;
    }
    false
}

/// Extracts the agent conversation commands as plain values for `crate::pure::refusal::any_refused`.
fn conversation_commands(commands: &[Command]) -> Vec<ConversationCommand> {
    if !has_conversation_command(commands) {
        return Vec::new();
    }
    let mut out = Vec::new();
    let mut index = 0;
    while index < commands.len() {
        match &commands[index] {
            Command::GuiAgentChat(chat) => out.push(ConversationCommand::Chat(chat_sections(chat))),
            Command::GuiAgentTranscript(update) | Command::GuiSubagentPeekTranscript(update) => {
                out.push(ConversationCommand::Transcript(transcript_entries(update)));
            }
            _ => {}
        }
        index += 1;
    }
    out
}

fn chat_sections(chat: &GuiAgentChat) -> Vec<ChatSection> {
    let mut out = Vec::with_capacity(chat.sections.len());
    let mut index = 0;
    while index < chat.sections.len() {
        let section = &chat.sections[index];
        let text_is_utf8 = section_text_is_utf8(section);
        let (id, payload) = chat_section_values(section);
        out.push(ChatSection {
            id,
            text_is_utf8,
            payload,
        });
        index += 1;
    }
    out
}

fn chat_section_values(section: &AgentChatSection) -> (u8, ChatSectionPayload) {
    match section {
        AgentChatSection::Header(_) => (0x01, ChatSectionPayload::Other),
        AgentChatSection::Model { .. } => (0x02, ChatSectionPayload::Other),
        AgentChatSection::Prompt(_) => (0x03, ChatSectionPayload::Other),
        AgentChatSection::Pending(_) => (0x04, ChatSectionPayload::Other),
        AgentChatSection::Completion(_) => (0x07, ChatSectionPayload::Other),
        AgentChatSection::Thinking { .. } => (0x08, ChatSectionPayload::Other),
        AgentChatSection::InputFocused(_) => (0x09, ChatSectionPayload::Other),
        AgentChatSection::DraftAttachments(_) => (0x0A, ChatSectionPayload::Other),
        AgentChatSection::PendingQuestion(question) => (
            0x0B,
            ChatSectionPayload::PendingQuestion(question_values(question)),
        ),
        AgentChatSection::StopTarget(target) => (
            0x0C,
            ChatSectionPayload::Target {
                session_id_empty: target.session_id.is_empty(),
                request_id_empty: target.request_id.is_empty(),
                sequence: None,
            },
        ),
        AgentChatSection::PromptPresentation(_) => (0x0D, ChatSectionPayload::Other),
        AgentChatSection::QueueTarget(target) => (
            0x0E,
            ChatSectionPayload::Target {
                session_id_empty: target.session_id.is_empty(),
                request_id_empty: target.request_id.is_empty(),
                sequence: Some(target.sequence),
            },
        ),
        AgentChatSection::Lifecycle(lifecycle) => (
            0x0F,
            ChatSectionPayload::Lifecycle {
                has_remedy: !matches!(lifecycle.remedy, LifecycleRemedy::None),
                action_label_empty: lifecycle.action_label.is_empty(),
            },
        ),
        AgentChatSection::ComposerHints(_) => (0x10, ChatSectionPayload::Other),
        AgentChatSection::ContinueTarget(target) => (
            0x11,
            ChatSectionPayload::Target {
                session_id_empty: target.session_id.is_empty(),
                request_id_empty: target.request_id.is_empty(),
                sequence: None,
            },
        ),
        AgentChatSection::ConversationTitle(_) => (0x12, ChatSectionPayload::Other),
        AgentChatSection::ContextUsage(_) => (0x13, ChatSectionPayload::Other),
    }
}

fn question_values(question: &QuestionCard) -> QuestionValues {
    let mut step_header_lens = Vec::with_capacity(question.steps.len());
    let mut step_index = 0;
    while step_index < question.steps.len() {
        step_header_lens.push(question.steps[step_index].header.len());
        step_index += 1;
    }
    let mut options = Vec::with_capacity(question.options.len());
    let mut option_index = 0;
    while option_index < question.options.len() {
        let option = &question.options[option_index];
        options.push(QuestionOptionValues {
            label_empty: option.label.is_empty(),
            label_len: option.label.len(),
            description_len: option.description.len(),
        });
        option_index += 1;
    }
    QuestionValues {
        offer: question.offer,
        focused: question.focused,
        step: question.step,
        step_header_lens,
        prompt_len: question.prompt.len(),
        options,
        highlight: question.highlight,
        typed_len: question.typed.len(),
        typed_scalar_count: utf8_scalar_count(&question.typed),
        editing: question.editing,
        cursor: question.cursor,
        submit_label_len: question.submit_label.len(),
        queue_note_len: question.queue_note.len(),
    }
}

/// Counts Unicode scalar values when `bytes` are valid UTF-8, or returns `None`.
fn utf8_scalar_count(bytes: &[u8]) -> Option<usize> {
    match core::str::from_utf8(bytes) {
        Ok(_) => {}
        Err(_) => return None,
    }
    let mut count = 0;
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] & 0xC0 != 0x80 {
            count += 1;
        }
        index += 1;
    }
    Some(count)
}

fn transcript_entries(update: &Transcript) -> Vec<TranscriptEntry> {
    let mut out = Vec::with_capacity(update.messages.len());
    let mut index = 0;
    while index < update.messages.len() {
        out.push(transcript_entry(&update.messages[index]));
        index += 1;
    }
    out
}

fn transcript_entry(message: &TranscriptMessage) -> TranscriptEntry {
    let payload = match &message.body {
        MessageBody::User { .. }
        | MessageBody::Assistant { .. }
        | MessageBody::Thinking { .. }
        | MessageBody::ToolCall(_)
        | MessageBody::System { .. }
        | MessageBody::Usage(_)
        | MessageBody::StyledAssistant { .. }
        | MessageBody::StyledToolCall(_)
        | MessageBody::AssistantMarkdown { .. } => TranscriptPayload::Other,
        MessageBody::ApprovalToolCall(card) => approval_payload(card),
        MessageBody::ToolCallWithRetainedOutput { .. }
        | MessageBody::StyledToolCallWithRetainedOutput { .. } => TranscriptPayload::NeedsNonZeroId,
        MessageBody::ToolCallWithFolderRecovery {
            folder_recovery_offer,
            ..
        } => TranscriptPayload::FolderRecovery {
            offer: *folder_recovery_offer,
        },
        MessageBody::ToolCallWithSource { source, .. }
        | MessageBody::StyledToolCallWithSource { source, .. } => TranscriptPayload::Source {
            offer: source.offer,
            label_empty: source.label.is_empty(),
            retained_output_offer: source.retained_output_offer,
        },
    };
    TranscriptEntry {
        id: message.id,
        text_is_utf8: message_text_is_utf8(message),
        payload,
    }
}

fn approval_payload(card: &ApprovalCard) -> TranscriptPayload {
    let mut actions = Vec::with_capacity(card.actions.len());
    let mut index = 0;
    while index < card.actions.len() {
        let action = &card.actions[index];
        actions.push(ApprovalActionValues {
            key_empty: action.key.is_empty(),
            decision_is_unknown: matches!(action.decision, AgentApprovalDecision::Unknown),
        });
        index += 1;
    }
    TranscriptPayload::Approval {
        tool_call_id_empty: card.tool_call_id.is_empty(),
        session_id_empty: card.session_id.is_empty(),
        request_id_empty: card.request_id.is_empty(),
        actions,
    }
}

#[cfg(test)]
mod tests {
    use super::utf8_scalar_count;

    #[test]
    fn utf8_scalar_count_matches_chars_count() {
        let cases: &[&[u8]] = &[
            b"",
            b"hello",
            b"\xEF\xBB\xBFhello",
            "café 🎉 日本語".as_bytes(),
            b"\xFF",
            b"abc\xC3",
            b"\xF0\x9F\x98\x80",
        ];
        for bytes in cases {
            let expected = core::str::from_utf8(bytes).ok().map(|s| s.chars().count());
            assert_eq!(utf8_scalar_count(bytes), expected);
        }
    }
}
