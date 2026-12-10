//! `gui_status_bar` (0x76, framing `sectioned`).
//!
//! `section_count(u8)`, then each section's `id(u8) + len(u16) + body` (docs/GUI_PROTOCOL.md, 0x76). The sections the schema describes are read by the generated decoders (`decode_gui_status_bar_*`). This module reads the rest by hand:
//!
//! - `0x09` agent, whose layout depends on `identity.content_kind`, so it is read after every other section and decodes to `AgentSection::Buffer` or `AgentSection::Agent`;
//! - `0x0B` modeline, which the encoder writes as `format(u8) + left_count(u16) + right_count(u16)` and then both lists, a layout the schema cannot describe. Its segments are read here rather than by the generated `decode_modeline_segment`, because their layout depends on the format: format 4 appends `icon(string8) + detail(string16)` to each format 3 segment. Frontends ignore a modeline in any other format, so such a section decodes as absent;
//! - `0x11` review conflict, `0x12` review conflict keys and `0x14` needs-you, which the schema does not list.
//!
//! Any other section id is skipped. Bytes left inside a known section are `TrailingBytes`.

use crate::codec::{Cursor, ErrorKind};
use crate::framing::next_section;
use crate::generated::decode::{
    decode_gui_status_bar_cursor, decode_gui_status_bar_diagnostics, decode_gui_status_bar_file,
    decode_gui_status_bar_git, decode_gui_status_bar_identity, decode_gui_status_bar_indent,
    decode_gui_status_bar_language, decode_gui_status_bar_message,
    decode_gui_status_bar_message_actions, decode_gui_status_bar_operation,
    decode_gui_status_bar_pending_keys, decode_gui_status_bar_recording,
    decode_gui_status_bar_review, decode_gui_status_bar_selection,
};
use crate::generated::messages::{
    EmptyListAction, GuiStatusBarCursor, GuiStatusBarDiagnostics, GuiStatusBarFile,
    GuiStatusBarGit, GuiStatusBarIdentity, GuiStatusBarIndent, GuiStatusBarLanguage,
    GuiStatusBarMessage, GuiStatusBarOperation, GuiStatusBarPendingKeys, GuiStatusBarRecording,
    GuiStatusBarReview, GuiStatusBarSelection,
};

/// The oldest modeline format this decoder reads: each segment ends with its `label`.
pub const MODELINE_FORMAT_3: u8 = 3;

/// The newest modeline format this decoder reads: each segment appends `icon` and `detail` to format 3.
pub const MODELINE_FORMAT_4: u8 = 4;

/// One decoded `gui_status_bar` command. Each field is `Some` when its section was sent.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiStatusBar {
    pub identity: Option<GuiStatusBarIdentity>,
    pub cursor: Option<GuiStatusBarCursor>,
    pub diagnostics: Option<GuiStatusBarDiagnostics>,
    pub language: Option<GuiStatusBarLanguage>,
    pub git: Option<GuiStatusBarGit>,
    pub file: Option<GuiStatusBarFile>,
    pub message: Option<GuiStatusBarMessage>,
    pub recording: Option<GuiStatusBarRecording>,
    pub agent: Option<AgentSection>,
    pub indent: Option<GuiStatusBarIndent>,
    /// Absent also when the section is in a format other than `MODELINE_FORMAT_3` or `MODELINE_FORMAT_4`.
    pub modeline: Option<Modeline>,
    pub selection: Option<GuiStatusBarSelection>,
    pub pending_keys: Option<GuiStatusBarPendingKeys>,
    pub operation: Option<GuiStatusBarOperation>,
    pub review: Option<GuiStatusBarReview>,
    pub review_conflict: Option<ReviewConflict>,
    pub review_conflict_keys: Option<ReviewConflictKeys>,
    pub message_actions: Option<Vec<EmptyListAction>>,
    pub needs_you: Option<NeedsYou>,
}

/// Section `0x09`, whose layout `identity.content_kind` picks.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AgentSection {
    /// `content_kind` 0: a buffer window's background agent state.
    Buffer(AgentActivity),
    /// `content_kind` 1: an agent chat window, with its session in front of the same activity fields.
    Agent(AgentSession),
}

/// The fields both agent section variants end with.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct AgentActivity {
    pub agent_status: AgentStatus,
    pub background_count: u16,
    pub background_label: Vec<u8>,
    pub active_tool_name: Vec<u8>,
}

/// Agent status (docs/GUI_PROTOCOL.md, 0x76): what an agent is doing.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum AgentStatus {
    /// 0.
    #[default]
    Idle,
    /// 1.
    Thinking,
    /// 2.
    ToolExecuting,
    /// 3.
    Error,
    /// 4.
    Plan,
    /// 5.
    ApprovalWaiting,
    /// 6.
    NeedsYou,
    /// 7.
    Stopped,
    /// 8.
    NeedsReview,
    /// 9.
    Done,
}

impl AgentStatus {
    /// The value a wire byte names, or `None` outside the vocabulary.
    pub fn from_wire(byte: u8) -> Option<AgentStatus> {
        match byte {
            0 => Some(AgentStatus::Idle),
            1 => Some(AgentStatus::Thinking),
            2 => Some(AgentStatus::ToolExecuting),
            3 => Some(AgentStatus::Error),
            4 => Some(AgentStatus::Plan),
            5 => Some(AgentStatus::ApprovalWaiting),
            6 => Some(AgentStatus::NeedsYou),
            7 => Some(AgentStatus::Stopped),
            8 => Some(AgentStatus::NeedsReview),
            9 => Some(AgentStatus::Done),
            _ => None,
        }
    }

    /// The byte the wire carries.
    pub fn to_wire(self) -> u8 {
        match self {
            AgentStatus::Idle => 0,
            AgentStatus::Thinking => 1,
            AgentStatus::ToolExecuting => 2,
            AgentStatus::Error => 3,
            AgentStatus::Plan => 4,
            AgentStatus::ApprovalWaiting => 5,
            AgentStatus::NeedsYou => 6,
            AgentStatus::Stopped => 7,
            AgentStatus::NeedsReview => 8,
            AgentStatus::Done => 9,
        }
    }
}

/// The agent chat window variant of section `0x09`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct AgentSession {
    pub model_name: Vec<u8>,
    pub message_count: u32,
    /// The same vocabulary as `agent_status`.
    pub session_status: AgentStatus,
    pub activity: AgentActivity,
}

/// Section `0x0B` in format 3 or 4: the left cluster, then the right, in drawing order.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Modeline {
    /// `MODELINE_FORMAT_3` or `MODELINE_FORMAT_4`.
    pub format: u8,
    pub left_segments: Vec<ModelineSegment>,
    pub right_segments: Vec<ModelineSegment>,
}

/// One modeline segment (docs/GUI_PROTOCOL.md, 0x76 `ModelineSegments`).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ModelineSegment {
    pub name: Vec<u8>,
    pub fg: u32,
    pub bg: u32,
    pub attrs: u8,
    pub text: Vec<u8>,
    pub target: Vec<u8>,
    pub drop: u8,
    pub flags: u8,
    pub state: u8,
    pub compact: Vec<u8>,
    pub key: Vec<u8>,
    pub label: Vec<u8>,
    /// Format 4: the name of what the item is (`file`, `branch`), empty for none and always empty in format 3.
    pub icon: Vec<u8>,
    /// Format 4: secondary text drawn dimmer after `text`, empty for none and always empty in format 3.
    pub detail: Vec<u8>,
}

/// Section `0x11`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ReviewConflict {
    /// One-based.
    pub conflict_index: u32,
}

/// Section `0x12`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ReviewConflictKeys {
    pub keep_mine_key: Vec<u8>,
    pub use_agent_key: Vec<u8>,
}

/// Section `0x14`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct NeedsYou {
    pub needs_you_count: u16,
}

const IDENTITY: u8 = 0x01;
const CURSOR: u8 = 0x02;
const DIAGNOSTICS: u8 = 0x03;
const LANGUAGE: u8 = 0x04;
const GIT: u8 = 0x05;
const FILE: u8 = 0x06;
const MESSAGE: u8 = 0x07;
const RECORDING: u8 = 0x08;
const AGENT: u8 = 0x09;
const INDENT: u8 = 0x0A;
const MODELINE: u8 = 0x0B;
const SELECTION: u8 = 0x0C;
const PENDING_KEYS: u8 = 0x0E;
const OPERATION: u8 = 0x0F;
const REVIEW: u8 = 0x10;
const REVIEW_CONFLICT: u8 = 0x11;
const REVIEW_CONFLICT_KEYS: u8 = 0x12;
const MESSAGE_ACTIONS: u8 = 0x13;
const NEEDS_YOU: u8 = 0x14;

/// A format 3 modeline segment is at least `name_len(1) + fg(3) + bg(3) + attrs(1) + text_len(2) + target_len(2) + drop(1) + flags(1) + state(1) + compact_len(2) + key_len(1) + label_len(2)`.
const MIN_SEGMENT_BYTES_3: usize = 20;

/// A format 4 modeline segment adds `icon_len(1) + detail_len(2)`.
const MIN_SEGMENT_BYTES_4: usize = 23;

/// Decodes the body of one `gui_status_bar` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiStatusBar, ErrorKind> {
    let section_count = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let mut message = GuiStatusBar::default();
    // The agent section is read last, because its layout depends on the identity section: (start, end) of its body.
    let agent_body = match read_sections(cursor, section_count, &mut message) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if let Some((start, end)) = agent_body {
        match read_agent_body(cursor, start, end, &message) {
            Ok(v) => message.agent = Some(v),
            Err(e) => return Err(e),
        }
    }
    Ok(message)
}

// Reads `section_count` sections into `message`, and returns (start, end) of the last agent section's body without reading it.
fn read_sections(
    cursor: &mut Cursor<'_>,
    section_count: u8,
    message: &mut GuiStatusBar,
) -> Result<Option<(usize, usize)>, ErrorKind> {
    let mut agent_body: Option<(usize, usize)> = None;
    let mut index = 0;
    while index < section_count {
        match read_section(cursor, message) {
            Ok(Some(body)) => agent_body = Some(body),
            Ok(None) => {}
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(agent_body)
}

// Reads one section into `message`, except the agent section, whose body's (start, end) it returns unread.
fn read_section(
    cursor: &mut Cursor<'_>,
    message: &mut GuiStatusBar,
) -> Result<Option<(usize, usize)>, ErrorKind> {
    let (id, mut section) = match next_section(cursor, false) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if id == AGENT {
        return Ok(Some((section.pos, section.bytes.len())));
    }
    match decode_section(id, &mut section, message) {
        Ok(()) => {}
        Err(e) => {
            cursor.pos = section.pos;
            return Err(e);
        }
    }
    if !section.is_at_end() {
        cursor.pos = section.pos;
        return Err(ErrorKind::TrailingBytes);
    }
    Ok(None)
}

// Reads the agent section's body, from `start` to `end` of `cursor`'s bytes, by the identity section's content kind.
fn read_agent_body(
    cursor: &mut Cursor<'_>,
    start: usize,
    end: usize,
    message: &GuiStatusBar,
) -> Result<AgentSection, ErrorKind> {
    let content_kind = match &message.identity {
        Some(identity) => identity.content_kind,
        None => 0,
    };
    let mut section = Cursor {
        bytes: &cursor.bytes[..end],
        pos: start,
    };
    let agent = match decode_agent(content_kind, &mut section) {
        Ok(v) => v,
        Err(e) => {
            cursor.pos = section.pos;
            return Err(e);
        }
    };
    if !section.is_at_end() {
        cursor.pos = section.pos;
        return Err(ErrorKind::TrailingBytes);
    }
    Ok(agent)
}

// Decodes one section other than the agent section into `message`, leaving `section` at the end of what it read. An unknown id is skipped.
fn decode_section(
    id: u8,
    section: &mut Cursor<'_>,
    message: &mut GuiStatusBar,
) -> Result<(), ErrorKind> {
    match id {
        IDENTITY => match decode_gui_status_bar_identity(section) {
            Ok(v) => message.identity = Some(v),
            Err(e) => return Err(e),
        },
        CURSOR => match decode_gui_status_bar_cursor(section) {
            Ok(v) => message.cursor = Some(v),
            Err(e) => return Err(e),
        },
        DIAGNOSTICS => match decode_gui_status_bar_diagnostics(section) {
            Ok(v) => message.diagnostics = Some(v),
            Err(e) => return Err(e),
        },
        LANGUAGE => match decode_gui_status_bar_language(section) {
            Ok(v) => message.language = Some(v),
            Err(e) => return Err(e),
        },
        GIT => match decode_gui_status_bar_git(section) {
            Ok(v) => message.git = Some(v),
            Err(e) => return Err(e),
        },
        FILE => match decode_gui_status_bar_file(section) {
            Ok(v) => message.file = Some(v),
            Err(e) => return Err(e),
        },
        MESSAGE => match decode_gui_status_bar_message(section) {
            Ok(v) => message.message = Some(v),
            Err(e) => return Err(e),
        },
        RECORDING => match decode_gui_status_bar_recording(section) {
            Ok(v) => message.recording = Some(v),
            Err(e) => return Err(e),
        },
        INDENT => match decode_gui_status_bar_indent(section) {
            Ok(v) => message.indent = Some(v),
            Err(e) => return Err(e),
        },
        MODELINE => match decode_modeline(section) {
            Ok(v) => message.modeline = v,
            Err(e) => return Err(e),
        },
        SELECTION => match decode_gui_status_bar_selection(section) {
            Ok(v) => message.selection = Some(v),
            Err(e) => return Err(e),
        },
        PENDING_KEYS => match decode_gui_status_bar_pending_keys(section) {
            Ok(v) => message.pending_keys = Some(v),
            Err(e) => return Err(e),
        },
        OPERATION => match decode_gui_status_bar_operation(section) {
            Ok(v) => message.operation = Some(v),
            Err(e) => return Err(e),
        },
        REVIEW => match decode_gui_status_bar_review(section) {
            Ok(v) => message.review = Some(v),
            Err(e) => return Err(e),
        },
        REVIEW_CONFLICT => match section.read_u32() {
            Ok(v) => message.review_conflict = Some(ReviewConflict { conflict_index: v }),
            Err(e) => return Err(e),
        },
        REVIEW_CONFLICT_KEYS => match decode_review_conflict_keys(section) {
            Ok(v) => message.review_conflict_keys = Some(v),
            Err(e) => return Err(e),
        },
        MESSAGE_ACTIONS => match decode_gui_status_bar_message_actions(section) {
            Ok(v) => message.message_actions = Some(v),
            Err(e) => return Err(e),
        },
        NEEDS_YOU => match section.read_u16() {
            Ok(v) => message.needs_you = Some(NeedsYou { needs_you_count: v }),
            Err(e) => return Err(e),
        },
        _ => section.pos = section.bytes.len(),
    }
    Ok(())
}

// `None` for a modeline in a format this decoder does not read, which frontends ignore.
fn decode_modeline(cursor: &mut Cursor<'_>) -> Result<Option<Modeline>, ErrorKind> {
    let format = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let min_segment_bytes = match format {
        MODELINE_FORMAT_3 => MIN_SEGMENT_BYTES_3,
        MODELINE_FORMAT_4 => MIN_SEGMENT_BYTES_4,
        _ => {
            cursor.pos = cursor.bytes.len();
            return Ok(None);
        }
    };
    let left_count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    let right_count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if left_count + right_count > cursor.remaining() / min_segment_bytes {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let left_segments = match decode_segments(cursor, format, left_count) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let right_segments = match decode_segments(cursor, format, right_count) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(Some(Modeline {
        format,
        left_segments,
        right_segments,
    }))
}

fn decode_segments(
    cursor: &mut Cursor<'_>,
    format: u8,
    count: usize,
) -> Result<Vec<ModelineSegment>, ErrorKind> {
    let mut segments = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match decode_segment(cursor, format) {
            Ok(v) => segments.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(segments)
}

// Reads one segment in `format`, which `decode_modeline` has already checked is 3 or 4.
fn decode_segment(cursor: &mut Cursor<'_>, format: u8) -> Result<ModelineSegment, ErrorKind> {
    let name = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let fg = match cursor.read_u24() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let bg = match cursor.read_u24() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let attrs = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let text = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let target = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let drop = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let flags = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let state = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let compact = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let key = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let (icon, detail) = match decode_icon_and_detail(cursor, format) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ModelineSegment {
        name,
        fg,
        bg,
        attrs,
        text,
        target,
        drop,
        flags,
        state,
        compact,
        key,
        label,
        icon,
        detail,
    })
}

// Format 4's `icon(string8) + detail(string16)`; a format 3 segment has neither, so both are empty.
fn decode_icon_and_detail(
    cursor: &mut Cursor<'_>,
    format: u8,
) -> Result<(Vec<u8>, Vec<u8>), ErrorKind> {
    if format != MODELINE_FORMAT_4 {
        return Ok((Vec::new(), Vec::new()));
    }
    let icon = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let detail = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok((icon, detail))
}

fn decode_review_conflict_keys(cursor: &mut Cursor<'_>) -> Result<ReviewConflictKeys, ErrorKind> {
    let keep_mine_key = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let use_agent_key = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ReviewConflictKeys {
        keep_mine_key,
        use_agent_key,
    })
}

fn decode_agent(content_kind: u8, cursor: &mut Cursor<'_>) -> Result<AgentSection, ErrorKind> {
    match content_kind {
        0 => match decode_activity(cursor) {
            Ok(v) => Ok(AgentSection::Buffer(v)),
            Err(e) => Err(e),
        },
        1 => {
            let model_name = match cursor.read_string8() {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            let message_count = match cursor.read_u32() {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            let session_status = match cursor.read_u8() {
                Ok(v) => match AgentStatus::from_wire(v) {
                    Some(value) => value,
                    None => {
                        cursor.pos -= 1;
                        return Err(ErrorKind::UnknownEnumValue);
                    }
                },
                Err(e) => return Err(e),
            };
            match decode_activity(cursor) {
                Ok(activity) => Ok(AgentSection::Agent(AgentSession {
                    model_name,
                    message_count,
                    session_status,
                    activity,
                })),
                Err(e) => Err(e),
            }
        }
        _ => Err(ErrorKind::UnknownEnumValue),
    }
}

fn decode_activity(cursor: &mut Cursor<'_>) -> Result<AgentActivity, ErrorKind> {
    let agent_status = match cursor.read_u8() {
        Ok(v) => match AgentStatus::from_wire(v) {
            Some(value) => value,
            None => {
                cursor.pos -= 1;
                return Err(ErrorKind::UnknownEnumValue);
            }
        },
        Err(e) => return Err(e),
    };
    let background_count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let background_label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let active_tool_name = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(AgentActivity {
        agent_status,
        background_count,
        background_label,
        active_tool_name,
    })
}

/// The decoded command as the golden fixtures key it: one entry per section sent, named as the section.
#[cfg(test)]
pub fn golden(value: &GuiStatusBar) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::*;
    let int = |v: u64| GoldenValue::Int(v);
    let mut fields: Vec<(&'static str, GoldenValue)> = Vec::new();
    if let Some(v) = &value.identity {
        fields.push(("Identity", golden_gui_status_bar_identity(v)));
    }
    if let Some(v) = &value.cursor {
        fields.push(("Cursor", golden_gui_status_bar_cursor(v)));
    }
    if let Some(v) = &value.diagnostics {
        fields.push(("Diagnostics", golden_gui_status_bar_diagnostics(v)));
    }
    if let Some(v) = &value.language {
        fields.push(("Language", golden_gui_status_bar_language(v)));
    }
    if let Some(v) = &value.git {
        fields.push(("Git", golden_gui_status_bar_git(v)));
    }
    if let Some(v) = &value.file {
        fields.push(("File", golden_gui_status_bar_file(v)));
    }
    if let Some(v) = &value.message {
        fields.push(("Message", golden_gui_status_bar_message(v)));
    }
    if let Some(v) = &value.recording {
        fields.push(("Recording", golden_gui_status_bar_recording(v)));
    }
    if let Some(v) = &value.indent {
        fields.push(("Indent", golden_gui_status_bar_indent(v)));
    }
    if let Some(v) = &value.modeline {
        let list = |segments: &Vec<ModelineSegment>| {
            GoldenValue::List(
                segments
                    .iter()
                    .map(|segment| golden_segment(v.format, segment))
                    .collect(),
            )
        };
        fields.push((
            "Modeline",
            GoldenValue::Map(vec![
                ("Format", int(u64::from(v.format))),
                ("LeftSegments", list(&v.left_segments)),
                ("RightSegments", list(&v.right_segments)),
            ]),
        ));
    }
    if let Some(v) = &value.selection {
        fields.push(("Selection", golden_gui_status_bar_selection(v)));
    }
    if let Some(v) = &value.pending_keys {
        fields.push(("PendingKeys", golden_gui_status_bar_pending_keys(v)));
    }
    if let Some(v) = &value.operation {
        fields.push(("Operation", golden_gui_status_bar_operation(v)));
    }
    if let Some(v) = &value.review {
        fields.push(("Review", golden_gui_status_bar_review(v)));
    }
    if let Some(v) = &value.review_conflict {
        fields.push((
            "ReviewConflict",
            GoldenValue::Map(vec![("ConflictIndex", int(u64::from(v.conflict_index)))]),
        ));
    }
    if let Some(v) = &value.review_conflict_keys {
        fields.push((
            "ReviewConflictKeys",
            GoldenValue::Map(vec![
                ("KeepMineKey", GoldenValue::Bytes(v.keep_mine_key.clone())),
                ("UseAgentKey", GoldenValue::Bytes(v.use_agent_key.clone())),
            ]),
        ));
    }
    if let Some(v) = &value.message_actions {
        fields.push((
            "MessageActions",
            GoldenValue::List(v.iter().map(golden_empty_list_action).collect()),
        ));
    }
    if let Some(v) = &value.needs_you {
        fields.push((
            "NeedsYou",
            GoldenValue::Map(vec![("NeedsYouCount", int(u64::from(v.needs_you_count)))]),
        ));
    }
    if let Some(agent) = &value.agent {
        let activity = |a: &AgentActivity| {
            vec![
                ("AgentStatus", int(u64::from(a.agent_status.to_wire()))),
                ("BackgroundCount", int(u64::from(a.background_count))),
                (
                    "BackgroundLabel",
                    GoldenValue::Bytes(a.background_label.clone()),
                ),
                (
                    "ActiveToolName",
                    GoldenValue::Bytes(a.active_tool_name.clone()),
                ),
            ]
        };
        let map = match agent {
            AgentSection::Buffer(a) => activity(a),
            AgentSection::Agent(s) => {
                let mut map = vec![
                    ("ModelName", GoldenValue::Bytes(s.model_name.clone())),
                    ("MessageCount", int(u64::from(s.message_count))),
                    ("SessionStatus", int(u64::from(s.session_status.to_wire()))),
                ];
                map.extend(activity(&s.activity));
                map
            }
        };
        fields.push(("Agent", GoldenValue::Map(map)));
    }
    GoldenValue::Map(fields)
}

/// One segment as the golden fixtures key it: format 3 has no `Icon` or `Detail` key.
#[cfg(test)]
fn golden_segment(format: u8, value: &ModelineSegment) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    let mut fields = vec![
        ("Name", GoldenValue::Bytes(value.name.clone())),
        ("FG", GoldenValue::Int(u64::from(value.fg))),
        ("BG", GoldenValue::Int(u64::from(value.bg))),
        ("Attrs", GoldenValue::Int(u64::from(value.attrs))),
        ("Text", GoldenValue::Bytes(value.text.clone())),
        ("Target", GoldenValue::Bytes(value.target.clone())),
        ("Drop", GoldenValue::Int(u64::from(value.drop))),
        ("Flags", GoldenValue::Int(u64::from(value.flags))),
        ("State", GoldenValue::Int(u64::from(value.state))),
        ("Compact", GoldenValue::Bytes(value.compact.clone())),
        ("Key", GoldenValue::Bytes(value.key.clone())),
        ("Label", GoldenValue::Bytes(value.label.clone())),
    ];
    if format == MODELINE_FORMAT_4 {
        fields.push(("Icon", GoldenValue::Bytes(value.icon.clone())));
        fields.push(("Detail", GoldenValue::Bytes(value.detail.clone())));
    }
    GoldenValue::Map(fields)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn section(id: u8, body: &[u8]) -> Vec<u8> {
        let mut out = vec![id, 0, body.len() as u8];
        out.extend_from_slice(body);
        out
    }

    #[test]
    fn the_modeline_reads_both_counts_before_either_list() {
        // Format 3, one left segment and no right ones: the counts come first.
        let segment = [
            1, b'm', 0, 0, 0, 0, 0, 0, 1, 0, 1, b'N', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        ];
        let mut body = vec![3, 0, 1, 0, 0];
        body.extend_from_slice(&segment);
        let mut bytes = vec![1];
        bytes.extend(section(MODELINE, &body));
        let value = decode(&mut Cursor::new(&bytes)).expect("decodes");
        let modeline = value.modeline.expect("a modeline");
        assert_eq!(modeline.left_segments.len(), 1);
        assert_eq!(modeline.left_segments[0].name, b"m".to_vec());
        assert_eq!(modeline.left_segments[0].text, b"N".to_vec());
        assert_eq!(modeline.format, MODELINE_FORMAT_3);
        assert!(modeline.left_segments[0].icon.is_empty());
        assert!(modeline.left_segments[0].detail.is_empty());
        assert!(modeline.right_segments.is_empty());
    }

    // A format 4 segment named `name` with text `N`, then the given icon and detail.
    fn format_4_segment(icon: &[u8], detail: &[u8]) -> Vec<u8> {
        let mut out = vec![
            4, b'n', b'a', b'm', b'e', 0, 0, 0, 0, 0, 0, 0, 0, 1, b'N', 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0,
        ];
        out.push(icon.len() as u8);
        out.extend_from_slice(icon);
        out.extend_from_slice(&(detail.len() as u16).to_be_bytes());
        out.extend_from_slice(detail);
        out
    }

    #[test]
    fn a_format_4_modeline_reads_each_segments_icon_and_detail() {
        let mut body = vec![4, 0, 1, 0, 1];
        body.extend(format_4_segment(b"file", b"lib/minga"));
        body.extend(format_4_segment(b"branch", b""));
        let mut bytes = vec![1];
        bytes.extend(section(MODELINE, &body));
        let value = decode(&mut Cursor::new(&bytes)).expect("decodes");
        let modeline = value.modeline.expect("a modeline");
        assert_eq!(modeline.format, MODELINE_FORMAT_4);
        let left = &modeline.left_segments[0];
        assert_eq!(left.name, b"name".to_vec());
        assert_eq!(left.text, b"N".to_vec());
        assert_eq!(left.icon, b"file".to_vec());
        assert_eq!(left.detail, b"lib/minga".to_vec());
        assert_eq!(modeline.right_segments[0].icon, b"branch".to_vec());
        assert!(modeline.right_segments[0].detail.is_empty());
    }

    #[test]
    fn a_format_4_segment_with_no_icon_or_detail_reads_both_empty() {
        let mut body = vec![4, 0, 1, 0, 0];
        body.extend(format_4_segment(b"", b""));
        let mut bytes = vec![1];
        bytes.extend(section(MODELINE, &body));
        let value = decode(&mut Cursor::new(&bytes)).expect("decodes");
        let modeline = value.modeline.expect("a modeline");
        assert_eq!(modeline.left_segments.len(), 1);
        assert!(modeline.left_segments[0].icon.is_empty());
        assert!(modeline.left_segments[0].detail.is_empty());
        assert_eq!(modeline.left_segments[0].text, b"N".to_vec());
    }

    #[test]
    fn a_truncated_format_4_segment_fails_inside_its_section() {
        // The detail claims 9 bytes but the section ends after 3, and the next section's bytes must not be read as the rest.
        let mut body = vec![4, 0, 1, 0, 0];
        body.extend(format_4_segment(b"file", b"lib/minga"));
        body.truncate(body.len() - 6);
        let mut bytes = vec![2];
        bytes.extend(section(MODELINE, &body));
        let section_end = bytes.len();
        bytes.extend(section(NEEDS_YOU, &[0, 2]));
        let mut cursor = Cursor::new(&bytes);
        assert_eq!(decode(&mut cursor), Err(ErrorKind::UnexpectedEnd));
        assert!(cursor.pos <= section_end);
    }

    #[test]
    fn a_format_4_header_over_format_3_segments_is_refused() {
        // A format 3 segment is 3 bytes short of the smallest format 4 one, so the count does not fit the section.
        let segment = [
            1, b'm', 0, 0, 0, 0, 0, 0, 1, 0, 1, b'N', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        ];
        let mut body = vec![4, 0, 1, 0, 0];
        body.extend_from_slice(&segment);
        let mut bytes = vec![1];
        bytes.extend(section(MODELINE, &body));
        assert_eq!(
            decode(&mut Cursor::new(&bytes)),
            Err(ErrorKind::CountExceedsWindow)
        );
    }

    #[test]
    fn a_modeline_in_another_format_is_ignored() {
        let mut bytes = vec![1];
        bytes.extend(section(MODELINE, &[2, 0, 9, 0, 9, 0xAA]));
        let value = decode(&mut Cursor::new(&bytes)).expect("decodes");
        assert_eq!(value.modeline, None);
    }

    #[test]
    fn modeline_counts_past_the_section_are_refused() {
        let mut bytes = vec![1];
        bytes.extend(section(MODELINE, &[3, 0, 1, 0, 1, 0]));
        assert_eq!(
            decode(&mut Cursor::new(&bytes)),
            Err(ErrorKind::CountExceedsWindow)
        );
    }

    #[test]
    fn the_agent_section_follows_the_identity_even_when_sent_first() {
        let agent = [1, b'c', 0, 0, 0, 12, 6, 5, 0, 0, 0, 0, 0];
        let mut bytes = vec![2];
        bytes.extend(section(AGENT, &agent));
        bytes.extend(section(IDENTITY, &[1, 0, 0]));
        let value = decode(&mut Cursor::new(&bytes)).expect("decodes");
        match value.agent {
            Some(AgentSection::Agent(session)) => {
                assert_eq!(session.model_name, b"c".to_vec());
                assert_eq!(session.message_count, 12);
                assert_eq!(session.activity.agent_status, AgentStatus::ApprovalWaiting);
                assert_eq!(session.session_status, AgentStatus::NeedsYou);
            }
            other => panic!("expected the agent variant, got {other:?}"),
        }
    }

    #[test]
    fn agent_and_session_statuses_outside_their_vocabulary_are_refused_where_they_are() {
        // Buffer variant: agent_status 10 is the agent section's first byte, at offset 1 + 3.
        let mut bytes = vec![1];
        bytes.extend(section(AGENT, &[10, 0, 0, 0, 0, 0]));
        let mut cursor = Cursor::new(&bytes);
        assert_eq!(decode(&mut cursor), Err(ErrorKind::UnknownEnumValue));
        assert_eq!(cursor.pos, 4);
        // Agent variant: session_status 10 follows the model name and message count.
        let mut bytes = vec![2];
        bytes.extend(section(IDENTITY, &[1, 0, 0]));
        let agent_at = bytes.len() + 3;
        bytes.extend(section(AGENT, &[0, 0, 0, 0, 0, 10, 0, 0, 0, 0, 0, 0]));
        let mut cursor = Cursor::new(&bytes);
        assert_eq!(decode(&mut cursor), Err(ErrorKind::UnknownEnumValue));
        assert_eq!(cursor.pos, agent_at + 5);
    }

    #[test]
    fn an_unknown_content_kind_is_refused_and_unknown_sections_are_skipped() {
        let mut bytes = vec![3];
        bytes.extend(section(0x7F, &[1, 2, 3]));
        bytes.extend(section(IDENTITY, &[2, 0, 0]));
        bytes.extend(section(AGENT, &[0, 0, 0, 0, 0, 0]));
        assert_eq!(
            decode(&mut Cursor::new(&bytes)),
            Err(ErrorKind::UnknownEnumValue)
        );
    }

    #[test]
    fn bytes_left_in_a_known_section_are_trailing() {
        let mut bytes = vec![1];
        bytes.extend(section(NEEDS_YOU, &[0, 2, 9]));
        assert_eq!(
            decode(&mut Cursor::new(&bytes)),
            Err(ErrorKind::TrailingBytes)
        );
    }
}
