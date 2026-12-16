//! The reference model: the committed state, and the one function that decides what a frame does to it.
//!
//! The model keeps its state as the two neutral forms themselves (`crate::state::Committed` and `crate::state::Conversation`). Applying a frame copies that state whole, changes the copy command by command, and either replaces the committed state with the copy or throws the copy away. Nothing else ever writes the committed state.

use minga_wire::Command;
use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::hand::gui_resident_semantics::{GuiResidentSemantics, ResidentMode};
use minga_wire::hand::gui_theme::GuiTheme;

use crate::conversation::{
    apply_peek, apply_peek_transcript, apply_transcript, chat_extensions_of, chat_of, is_refused,
};
use crate::frame::{Frame, FrameEnd, Status};
use crate::rows::resident_geometry_is_valid;
use crate::semantics::{apply_semantics, semantics_fit};
use crate::state::{
    ChatExtensions, Committed, Conversation, Font, HeldTranscript, Identity, StoreMode, ThemeColor,
    Window,
};
use crate::window::{
    Fault, stage_overlay_delta, stage_rows_delta, stage_viewport_delta, stage_window_content,
};

/// The theme slots a `gui_theme` must carry. A theme without one of them is rejected with `incomplete_theme`.
///
/// This is the macOS list (`CommandDispatcher.requiredThemeSlots`), copied on purpose: the BEAM sends every slot in every theme, and a frontend that accepted fewer would draw a default colour where the theme has one.
pub const REQUIRED_THEME_SLOTS: [u8; 78] = [
    0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10,
    0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2A,
    0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A, 0x40, 0x50, 0x51, 0x52, 0x53,
    0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x5B, 0x5C, 0x5D, 0x5E, 0x5F, 0x60, 0x61, 0x62, 0xA0,
    0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0xA8, 0xA9, 0xAA, 0xAB, 0xAC, 0xAD, 0xAE,
];

/// What a frame does to a committed state.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Decision {
    /// The frame is from an older generation. Nothing changes and no status is sent.
    Drop,
    /// The frame is rejected. Nothing changes.
    Reject(FrameRejectionReason),
    /// A delta refers to a window or row the state does not hold. Nothing changes.
    RefMiss { window_id: u16 },
    /// The frame is valid, and this is the whole state it leaves: the committed state and the agent conversation. The conversation is boxed only to keep the enum small.
    Publish(Committed, Box<Conversation>),
}

/// Decides one frame against `committed` and `conversation`, without changing anything. The checks run in this order, and the first that fails decides the frame:
///
/// 1. **Generation.** A frame whose generation is lower than the committed frame's is dropped with no status, whatever else is wrong with it.
/// 2. **The transaction is whole.** A frame with an agent conversation command the macOS decoder refuses (`crate::conversation::is_refused`) is a frame that did not decode, and is rejected with `decode_failure` however it ends. A truncated frame is rejected with `truncation`, a frame that did not decode with `decode_failure`, and a frame whose `commit_frame` names another `frame_seq` with `commit_sequence_mismatch`.
/// 3. **The frame is new.** A `frame_seq` that is not greater than the committed one is rejected with `frame_sequence_not_increasing`, in any generation that is not older.
/// 4. **The base is the committed frame in this generation.** A delta whose generation or `base_frame_seq` differs from the committed frame, or that arrives before any frame is committed, is rejected with `base_sequence_mismatch`. A newer generation starts with a keyframe.
/// 5. **Every command stages.** The frame gets its own copy of the state. A keyframe's copy starts with no windows and no subagent peek, whatever is retained; the theme, the fonts, the agent chat and the main transcript are kept. The commands are staged onto the copy in order (`stage_command`), and the first fault stops the frame.
/// 6. **The finished state is valid** (`finish`).
/// 7. **A hidden chat drops the main transcript.** When the last `gui_agent_chat` of a frame that passed leaves the chat hidden, the main transcript the frame publishes is one that is not seeded, wherever in the frame its transcript commands were.
///
/// A missing reference is answered with `window_ref_miss` for a delta. A keyframe refers to nothing retained, so the same fault in a keyframe is a rejection with `missing_window_reference`.
pub fn decide(committed: &Committed, conversation: &Conversation, frame: &Frame) -> Decision {
    decide_with(committed, conversation, frame, Pairing::Checked)
}

/// Whether `decide_with` holds a frame to the pairing of resident rows and `gui_resident_semantics`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Pairing {
    /// The rule. `decide` uses it.
    Checked,
    /// The rule turned off. It has two users. `tests/broken_copies.rs` builds the copy that forgets the rule with it. `corpus::wrap` uses it to see where a bare corpus command lands, so it can add the 0xA9 a wrapped store needs; the frame it then builds is still judged by `decide`, with the rule on. With the rule off, a resident window's rows may be set or spliced with no `gui_resident_semantics` to follow, an 0xA9 for a wrapped window need not be the one the window was waiting for, and the semantics a window ends with need not describe its rows.
    Skipped,
}

/// `decide`, with the pairing rule of resident rows and their semantics on or off. `Pairing::Skipped` is for the two users named on it, and no frame's status should ever come from it outside the broken copy.
pub fn decide_with(
    committed: &Committed,
    conversation: &Conversation,
    frame: &Frame,
    pairing: Pairing,
) -> Decision {
    if let Some(identity) = &committed.identity
        && frame.generation() < identity.generation
    {
        return Decision::Drop;
    }

    if frame.commands().iter().any(is_refused) {
        return Decision::Reject(FrameRejectionReason::DecodeFailure);
    }

    match frame.end() {
        FrameEnd::Truncated => return Decision::Reject(FrameRejectionReason::Truncation),
        FrameEnd::DecodeFailure => return Decision::Reject(FrameRejectionReason::DecodeFailure),
        FrameEnd::Commit(commit) => {
            if commit.frame_seq != frame.frame_seq() {
                return Decision::Reject(FrameRejectionReason::CommitSequenceMismatch);
            }
        }
    }

    if let Some(identity) = &committed.identity
        && frame.frame_seq() <= identity.frame_seq
    {
        return Decision::Reject(FrameRejectionReason::FrameSequenceNotIncreasing);
    }

    if !frame.is_keyframe() {
        let base_is_committed = match &committed.identity {
            Some(identity) => {
                frame.generation() == identity.generation
                    && frame.base_frame_seq() == identity.frame_seq
            }
            None => false,
        };
        if !base_is_committed {
            return Decision::Reject(FrameRejectionReason::BaseSequenceMismatch);
        }
    }

    let mut candidate = Candidate {
        state: committed.clone(),
        conversation: conversation.clone(),
        hides_chat: false,
        carries_theme: false,
        referenced_windows: Vec::new(),
        pairing,
        had_semantics: Vec::new(),
        owed_semantics: Vec::new(),
        owed_wrapped: Vec::new(),
    };
    if frame.is_keyframe() {
        candidate.state.windows = Vec::new();
        candidate.conversation.peek = None;
    }
    for window in &candidate.state.windows {
        if window.semantics.is_some() {
            candidate.had_semantics.push(window.window_id);
        }
    }
    let mut outcome = Ok(());
    for command in frame.commands() {
        outcome = stage_command(&mut candidate, command);
        if outcome.is_err() {
            break;
        }
    }
    if outcome.is_ok() {
        outcome = finish(&candidate, frame.is_keyframe());
    }

    match outcome {
        Ok(()) => {
            candidate.state.identity = Some(Identity {
                generation: frame.generation(),
                frame_seq: frame.frame_seq(),
            });
            if candidate.hides_chat {
                candidate.conversation.transcript = HeldTranscript::default();
            }
            Decision::Publish(candidate.state, Box::new(candidate.conversation))
        }
        Err(Fault::Reject(reason)) => Decision::Reject(reason),
        Err(Fault::MissingReference { window_id }) => {
            if frame.is_keyframe() {
                Decision::Reject(FrameRejectionReason::MissingWindowReference)
            } else {
                Decision::RefMiss { window_id }
            }
        }
    }
}

/// The state a frame is building, and what it has to remember until the frame is whole.
struct Candidate {
    state: Committed,
    /// The agent conversation the frame is building.
    conversation: Conversation,
    /// Whether the last `gui_agent_chat` staged so far leaves the chat hidden.
    hides_chat: bool,
    /// Whether the frame carried a `gui_theme`.
    carries_theme: bool,
    /// The windows named by commands that do not themselves hold window content, in the order named.
    referenced_windows: Vec<u16>,
    /// Whether the pairing rule is checked. It always is, outside one broken copy.
    pairing: Pairing,
    /// The windows that held semantics when the frame began. Empty for a keyframe, which starts from nothing.
    had_semantics: Vec<u16>,
    /// The unwrapped resident windows whose rows the frame has set and whose semantics it has not yet sent again.
    owed_semantics: Vec<u16>,
    /// The wrapped resident windows whose rows the frame has set, with the 0xA9 each is waiting for.
    owed_wrapped: Vec<(u16, Owed)>,
}

/// The `gui_resident_semantics` a wrapped resident window is waiting for.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Owed {
    /// A `gui_window_content` set the rows: a keyframe (mode 0).
    Hydration,
    /// A `gui_window_rows_delta` spliced the rows: a delta (mode 1) with the same splices, as `(start, delete count, insert count)`.
    Splices(Vec<(u32, u32, u32)>),
}

const INVALID_ROWS: Fault = Fault::Reject(FrameRejectionReason::InvalidRetainedRows);
const DESYNC: Fault = Fault::Reject(FrameRejectionReason::TranscriptDesync);

impl Candidate {
    fn window(&self, window_id: u16) -> Option<&Window> {
        self.state.window(window_id)
    }

    /// Whether the window held semantics when the frame began or holds some now.
    fn has_semantics(&self, window_id: u16) -> bool {
        self.had_semantics.contains(&window_id)
            || self
                .window(window_id)
                .is_some_and(|window| window.semantics.is_some())
    }

    fn owe_semantics(&mut self, window_id: u16) {
        if !self.owed_semantics.contains(&window_id) {
            self.owed_semantics.push(window_id);
        }
    }

    /// The pairing rule for `gui_window_content`. A wrapped resident window owes a hydration, whatever it owed before. An unwrapped resident window owes its semantics again when it has had any. A windowed window owes nothing.
    fn after_window_content(&mut self, window_id: u16) {
        let Some(mode) = self.window(window_id).map(|window| window.mode) else {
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

    /// The pairing rule for the two row deltas. `splices` are the splices of a `gui_window_rows_delta` in its splice form, and `None` for a snapshot.
    ///
    /// A wrapped resident window that was spliced owes a delta 0xA9 with the same splices, and a second row command before that 0xA9 arrives is invalid. A splice section with no splices changes no rows and owes nothing. An unwrapped resident window owes its semantics again when it has had any.
    fn after_row_delta(
        &mut self,
        window_id: u16,
        splices: Option<Vec<(u32, u32, u32)>>,
    ) -> Result<(), Fault> {
        let Some(mode) = self.window(window_id).map(|window| window.mode) else {
            return Ok(());
        };
        match (mode, splices) {
            (StoreMode::ResidentWrapped, Some(splices)) if !splices.is_empty() => {
                if self.owed_wrapped.iter().any(|(id, _)| *id == window_id) {
                    if self.pairing == Pairing::Checked {
                        return Err(INVALID_ROWS);
                    }
                    self.owed_wrapped.retain(|(id, _)| *id != window_id);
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

    /// `gui_resident_semantics` (0xA9). Every fault is `invalid_retained_rows`.
    ///
    /// The window must be one the frame holds: a window that is missing is invalid here, not a missing reference. On a wrapped resident window the update must be the one the window is waiting for: a keyframe after a `gui_window_content`, a delta whose splices have the same start, delete count and insert count, one for one, after a spliced `gui_window_rows_delta`, and an update with no splices when the frame has not touched the rows. Then the update itself must be valid for the rows as staged (`crate::semantics::apply_semantics`). It settles what the window owed.
    fn stage_semantics(&mut self, update: &GuiResidentSemantics) -> Result<(), Fault> {
        let window_id = update.window_id;
        let Some(window) = self.window(window_id) else {
            return Err(INVALID_ROWS);
        };
        if window.mode == StoreMode::ResidentWrapped {
            let owed = self
                .owed_wrapped
                .iter()
                .find(|(id, _)| *id == window_id)
                .map(|(_, owed)| owed);
            let sent: Vec<(u32, u32, u32)> = update
                .row_splices
                .iter()
                .map(|splice| (splice.start_row, splice.delete_count, splice.insert_count))
                .collect();
            let matches = match owed {
                Some(Owed::Hydration) => update.mode == ResidentMode::Keyframe,
                Some(Owed::Splices(expected)) => {
                    update.mode == ResidentMode::Delta && *expected == sent
                }
                None => sent.is_empty(),
            };
            if !matches && self.pairing == Pairing::Checked {
                return Err(INVALID_ROWS);
            }
        }
        let semantics = apply_semantics(window, update).ok_or(INVALID_ROWS)?;
        for held in &mut self.state.windows {
            if held.window_id == window_id {
                held.semantics = Some(semantics);
                break;
            }
        }
        self.owed_semantics.retain(|id| *id != window_id);
        self.owed_wrapped.retain(|(id, _)| *id != window_id);
        Ok(())
    }
}

/// Stages one command onto the frame's copy of the state.
///
/// - `gui_theme` replaces the whole theme. A slot the command repeats takes its last colour.
/// - `register_font` adds a font, or renames the font that has its id.
/// - The four window commands do what `crate::window` says, and then the pairing rules of `Candidate::after_window_content` and `Candidate::after_row_delta` record the `gui_resident_semantics` the frame now owes.
/// - `gui_resident_semantics` does what `Candidate::stage_semantics` says.
/// - `gui_gutter`, `gui_indent_guides` and `gui_text_presentation` are not modelled beyond the window they name, which `finish` requires the frame to hold.
///   A gutter that repeats a section is not refused for it: it means what `crate::gutter::meaning` says (`README.md`, "Repeated gutter sections").
/// - `gui_agent_transcript` does to the main transcript what `crate::conversation::apply_transcript` says, against the transcript as the frame has staged it so far. An update that does not fit is `transcript_desync`.
/// - `gui_subagent_peek` does what `crate::conversation::apply_peek` says: a pane with another token, or no pane, drops the child transcript.
/// - `gui_subagent_peek_transcript` does what `crate::conversation::apply_peek_transcript` says, against the peek as staged so far. An update that does not fit, or that arrives with no pane open, is `transcript_desync`.
/// - `gui_agent_chat` replaces the whole chat with what `crate::conversation::chat_of` reads from it. A second one in the same frame replaces the first. The main transcript is not touched while the frame stages; `decide` drops it at the end when the last chat is hidden (`CommandDispatcher.swift:766-777`, where the transcript is published before the chat command runs, and `AgentChatState.swift:1138-1142`, where hiding the chat empties it).
/// - Every other command changes nothing here and cannot fail (`README.md`, "Not modelled").
fn stage_command(candidate: &mut Candidate, command: &Command) -> Result<(), Fault> {
    match command {
        Command::GuiTheme(theme) => {
            candidate.state.theme = theme_colors(theme);
            candidate.carries_theme = true;
            Ok(())
        }
        Command::RegisterFont(font) => {
            let fonts = &mut candidate.state.fonts;
            fonts.retain(|held| held.id != font.font_id);
            fonts.push(Font {
                id: font.font_id,
                name: font.name.clone(),
            });
            fonts.sort_by_key(|held| held.id);
            Ok(())
        }
        Command::GuiWindowContent(content) => {
            stage_window_content(&mut candidate.state.windows, content)?;
            if let Some(header) = &content.header {
                candidate.after_window_content(header.window_id);
            }
            Ok(())
        }
        Command::GuiWindowViewportDelta(delta) => {
            stage_viewport_delta(&mut candidate.state.windows, delta)?;
            match &delta.header {
                Some(header) => candidate.after_row_delta(header.window_id, None),
                None => Ok(()),
            }
        }
        Command::GuiWindowRowsDelta(delta) => {
            stage_rows_delta(&mut candidate.state.windows, delta)?;
            let splices = delta.row_splices.as_ref().map(|list| {
                list.splices
                    .iter()
                    .map(|splice| (splice.start_index, splice.delete_count, splice.entry_count))
                    .collect()
            });
            match &delta.header {
                Some(header) => candidate.after_row_delta(header.window_id, splices),
                None => Ok(()),
            }
        }
        Command::GuiResidentSemantics(update) => candidate.stage_semantics(update),
        Command::GuiWindowOverlayDelta(delta) => {
            stage_overlay_delta(&mut candidate.state.windows, delta)
        }
        Command::GuiGutter(gutter) => {
            if let Some(window) = &gutter.window {
                candidate.referenced_windows.push(window.window_id);
            }
            Ok(())
        }
        Command::GuiIndentGuides(guides) => {
            candidate.referenced_windows.push(guides.window_id);
            Ok(())
        }
        Command::GuiTextPresentation(presentation) => {
            candidate.referenced_windows.push(presentation.window_id);
            Ok(())
        }
        Command::GuiAgentTranscript(update) => {
            let transcript =
                apply_transcript(&candidate.conversation.transcript, update).ok_or(DESYNC)?;
            candidate.conversation.transcript = transcript;
            Ok(())
        }
        Command::GuiSubagentPeek(peek) => {
            candidate.conversation.peek = apply_peek(&candidate.conversation.peek, peek);
            Ok(())
        }
        Command::GuiSubagentPeekTranscript(update) => {
            let peek = apply_peek_transcript(&candidate.conversation.peek, update).ok_or(DESYNC)?;
            candidate.conversation.peek = Some(peek);
            Ok(())
        }
        Command::GuiAgentChat(chat) => {
            candidate.conversation.chat = chat_of(chat);
            candidate.hides_chat = !candidate.conversation.chat.visible;
            Ok(())
        }
        _ => Ok(()),
    }
}

/// The colours of a `gui_theme`: one per slot, the last one sent for a slot, in ascending slot order.
pub fn theme_colors(theme: &GuiTheme) -> Vec<ThemeColor> {
    let mut colors: Vec<ThemeColor> = Vec::new();
    for slot in &theme.slots {
        colors.retain(|color| color.slot != slot.slot_id);
        colors.push(ThemeColor {
            slot: slot.slot_id,
            rgb: (u32::from(slot.r) << 16) | (u32::from(slot.g) << 8) | u32::from(slot.b),
        });
    }
    colors.sort_by_key(|color| color.slot);
    colors
}

/// Checks the state a frame leaves once every command has staged. In order:
///
/// 1. A keyframe carries a `gui_theme`, else `missing_theme`.
/// 2. A `gui_theme` the frame carries has every slot of `REQUIRED_THEME_SLOTS`, else `incomplete_theme`.
/// 3. Every window a gutter, indent-guide or text-presentation command named is held, else a missing reference for the lowest such window id.
/// 4. Every resident window is a valid final store (`crate::rows::resident_geometry_is_valid`), else `invalid_retained_rows`.
/// 5. The semantics of every window that holds some describe its rows (`crate::semantics::semantics_fit`), else `invalid_retained_rows`. This is what catches rows that changed under semantics no 0xA9 followed.
/// 6. No window still owes a `gui_resident_semantics`, else `invalid_retained_rows`. A wrapped resident window owes one whenever the frame set or spliced its rows, so a wrapped window is never committed without its semantics.
/// 7. Every span of every row names font 0 or a registered font, else `missing_font_resource`.
fn finish(candidate: &Candidate, is_keyframe: bool) -> Result<(), Fault> {
    let state = &candidate.state;
    if is_keyframe && !candidate.carries_theme {
        return Err(Fault::Reject(FrameRejectionReason::MissingTheme));
    }
    if candidate.carries_theme {
        for slot in REQUIRED_THEME_SLOTS {
            if !state.theme.iter().any(|color| color.slot == slot) {
                return Err(Fault::Reject(FrameRejectionReason::IncompleteTheme));
            }
        }
    }

    let mut missing: Option<u16> = None;
    for window_id in &candidate.referenced_windows {
        if state.window(*window_id).is_none() && missing.is_none_or(|lowest| *window_id < lowest) {
            missing = Some(*window_id);
        }
    }
    if let Some(window_id) = missing {
        return Err(Fault::MissingReference { window_id });
    }

    for window in &state.windows {
        if window.mode != StoreMode::Windowed && !resident_geometry_is_valid(window) {
            return Err(Fault::Reject(FrameRejectionReason::InvalidRetainedRows));
        }
    }

    for window in &state.windows {
        if !semantics_fit(window) && candidate.pairing == Pairing::Checked {
            return Err(INVALID_ROWS);
        }
    }
    let owes = !candidate.owed_semantics.is_empty() || !candidate.owed_wrapped.is_empty();
    if owes && candidate.pairing == Pairing::Checked {
        return Err(INVALID_ROWS);
    }

    for window in &state.windows {
        for row in &window.rows {
            for span in &row.spans {
                if span.font_id != 0 && !state.fonts.iter().any(|font| font.id == span.font_id) {
                    return Err(Fault::Reject(FrameRejectionReason::MissingFontResource));
                }
            }
        }
    }
    Ok(())
}

/// The reference model of the committed frontend state.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Reference {
    committed: Committed,
    conversation: Conversation,
    chat_extensions: ChatExtensions,
}

impl Reference {
    /// A model with nothing committed and nothing retained, as a new process has.
    pub fn new() -> Reference {
        Reference::default()
    }

    /// The committed state.
    pub fn committed(&self) -> &Committed {
        &self.committed
    }

    /// The agent conversation the committed frame left.
    pub fn conversation(&self) -> &Conversation {
        &self.conversation
    }

    /// The Protocol 107 to 109 chat sections the committed frame left.
    pub fn chat_extensions(&self) -> &ChatExtensions {
        &self.chat_extensions
    }

    /// Applies one frame whole or not at all, and returns the status the frontend must send for it, or `None` when it must send nothing.
    ///
    /// The committed state changes in exactly one place, the `Publish` arm, and `frame_applied` is built in that arm only, after the state is installed.
    pub fn apply(&mut self, frame: &Frame) -> Option<Status> {
        let last_applied = self.committed.last_applied_frame_seq();
        match decide(&self.committed, &self.conversation, frame) {
            Decision::Drop => None,
            Decision::Reject(reason) => Some(Status::rejected(frame, last_applied, reason)),
            Decision::RefMiss { window_id } => {
                Some(Status::ref_miss(frame, last_applied, window_id))
            }
            Decision::Publish(state, conversation) => {
                self.committed = state;
                self.conversation = *conversation;
                if let Some(chat) =
                    frame
                        .commands()
                        .iter()
                        .rev()
                        .find_map(|command| match command {
                            Command::GuiAgentChat(chat) => Some(chat),
                            _ => None,
                        })
                {
                    self.chat_extensions = chat_extensions_of(chat);
                }
                Some(Status::applied(frame))
            }
        }
    }
}
