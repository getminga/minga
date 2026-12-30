//! The agent conversation's shared payload: the resident transcript that `gui_agent_transcript` (0x86) and `gui_subagent_peek_transcript` (0xB0) both carry, its 16 message body types, and the small readers `gui_agent_chat` (0x78) uses too.
//!
//! The layout is `docs/GUI_PROTOCOL.md` "0x86 — gui_agent_transcript", written by `Minga.Frontend.Adapter.GUI.AgentChatMessageCodec`. Every tag on the wire (the transcript mode, a body's type, a markdown block's kind, a run's link flag, a source link's retained-output byte) is a Rust `enum` or `Option`, so a reader cannot reach a field its tag left out. Vocabularies this payload owns are closed enums. Two bytes stay raw because another owner defines them: a tool call's `state` is a design-token state id (`docs/design_tokens.toml`), and an approval card's `status` is always 0 today.
//!
//! What a frontend does with a decoded value is the model's business, not this crate's: whether an offer is zero, a label empty, or the store holds `trim_front + base_count` messages.

use crate::codec::{Cursor, ErrorKind};
use crate::generated::enums::AgentApprovalDecision;

/// A 16-byte opaque offer the BEAM hands out and a frontend echoes back unchanged.
pub type Offer = [u8; 16];

/// The only transcript payload version the BEAM writes.
pub const TRANSCRIPT_VERSION: u8 = 1;

/// One decoded transcript payload, shared by `gui_agent_transcript` and `gui_subagent_peek_transcript`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Transcript {
    /// An opaque change token; a different epoch makes the frame authoritative.
    pub epoch: u32,
    /// Older complete messages sit outside the resident window.
    pub truncated: bool,
    /// Whether `messages` replace the store or patch it.
    pub update: TranscriptUpdate,
    pub messages: Vec<TranscriptMessage>,
}

/// The transcript's mode byte and the fields only an append carries.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TranscriptUpdate {
    /// Mode 0: clear the store, then hold `messages` in order.
    FullReplace,
    /// Mode 1: drop `trim_front` messages from the front, keep the first `base_count` of the rest, then upsert `messages` by id.
    Append { trim_front: u32, base_count: u32 },
}

/// One resident message: its stable id and its body.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TranscriptMessage {
    pub id: u32,
    pub body: MessageBody,
}

/// A message body, one variant per body type byte (0x01 to 0x10).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum MessageBody {
    /// 0x01.
    User { text: Vec<u8> },
    /// 0x02.
    Assistant { text: Vec<u8> },
    /// 0x03. `duration_ms` is how long the model thought (protocol 114); an older body without it decodes as 0.
    Thinking {
        collapsed: bool,
        text: Vec<u8>,
        duration_ms: u32,
    },
    /// 0x04.
    ToolCall(ToolCall),
    /// 0x05.
    System { level: SystemLevel, text: Vec<u8> },
    /// 0x06.
    Usage(Usage),
    /// 0x07.
    StyledAssistant { lines: Vec<StyledLine> },
    /// 0x08.
    StyledToolCall(StyledToolCall),
    /// 0x09.
    ApprovalToolCall(ApprovalCard),
    /// 0x0A.
    AssistantMarkdown { blocks: Vec<MarkdownBlock> },
    /// 0x0B.
    ToolCallWithRetainedOutput {
        retained_output_offer: Offer,
        call: ToolCall,
    },
    /// 0x0C.
    StyledToolCallWithRetainedOutput {
        retained_output_offer: Offer,
        call: StyledToolCall,
    },
    /// 0x0D.
    ToolCallWithFolderRecovery {
        folder_recovery_offer: Offer,
        action_label: Vec<u8>,
        key_hint: Vec<u8>,
        call: ToolCall,
    },
    /// 0x0E.
    ToolCallWithSource { source: SourceLink, call: ToolCall },
    /// 0x0F.
    StyledToolCallWithSource {
        source: SourceLink,
        call: StyledToolCall,
    },
    /// 0x10.
    UserSentNow { text: Vec<u8> },
}

/// The in-app file link a finished tool call carries in bodies 0x0E and 0x0F.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SourceLink {
    pub offer: Offer,
    pub label: Vec<u8>,
    /// Present when the retained-output byte is 1.
    pub retained_output_offer: Option<Offer>,
}

/// A plain tool call (body 0x04, and the call inside 0x0B, 0x0D and 0x0E).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ToolCall {
    pub header: ToolCallHeader,
    pub result: Vec<u8>,
    pub footer: ToolCallFooter,
}

/// A styled tool call (body 0x08, and the call inside 0x0C and 0x0F).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StyledToolCall {
    pub header: ToolCallHeader,
    pub lines: Vec<StyledLine>,
    pub footer: ToolCallFooter,
}

/// The fields every tool call starts with.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ToolCallHeader {
    pub status: ToolStatus,
    pub error: bool,
    pub collapsed: bool,
    pub duration_ms: u32,
    pub name: Vec<u8>,
    pub summary: Vec<u8>,
    /// The shared design-token state id the step is drawn in (`Minga.Design.Tokens.state_wire/1`).
    pub state: u8,
    pub step: Vec<u8>,
}

/// The fields every tool call ends with. The preview is optional on the wire; a body with no room for it reads as an args preview with no lines.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ToolCallFooter {
    pub auto_approved: AutoApproval,
    pub preview_kind: PreviewKind,
    pub preview_lines: Vec<Vec<u8>>,
}

/// Body 0x09: a tool call waiting for the user's decision.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ApprovalCard {
    pub status: u8,
    pub name: Vec<u8>,
    pub summary: Vec<u8>,
    pub tool_call_id: Vec<u8>,
    pub session_id: Vec<u8>,
    pub request_id: Vec<u8>,
    pub preview_kind: PreviewKind,
    pub preview_lines: Vec<Vec<u8>>,
    pub access_lines: Vec<Vec<u8>>,
    pub rule_text: Vec<u8>,
    pub actions: Vec<ApprovalAction>,
    pub key_hint_keys: Vec<u8>,
    pub key_hint_action: Vec<u8>,
}

/// One control on an approval card.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ApprovalAction {
    pub key: Vec<u8>,
    pub decision: AgentApprovalDecision,
    pub label: Vec<u8>,
}

/// Body 0x06: token counts and cost in micro-units.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Usage {
    pub input: u32,
    pub output: u32,
    pub cache_read: u32,
    pub cache_write: u32,
    pub cost_micros: u32,
}

/// One styled line: its runs in order.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StyledLine {
    pub runs: Vec<StyledRun>,
}

/// One styled run. The encoder splits a run longer than 65,535 bytes into several runs with the same style, so a reader sees them as consecutive runs.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StyledRun {
    pub text: Vec<u8>,
    pub fg: u32,
    pub bg: u32,
    /// The flag byte as sent: 0x01 bold, 0x02 italic, 0x04 underline, 0x08 link, 0x10 code.
    pub flags: u8,
    /// The link URL, present exactly when `flags` has 0x08.
    pub url: Option<Vec<u8>>,
}

/// The styled-run flag that says a URL follows.
pub const RUN_FLAG_LINK: u8 = 0x08;

/// One markdown block: its stable id, its flags, and its kind's payload.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MarkdownBlock {
    pub block_id: u32,
    /// Block flag 0x01 marks a complete code block.
    pub flags: u8,
    pub content: MarkdownContent,
}

/// Maximum number of columns a GFM markdown table block may carry on the wire.
pub const MAX_TABLE_COLUMNS: usize = 64;

/// Maximum total cells (header + body) a GFM markdown table block may carry on the wire.
pub const MAX_TABLE_CELLS: usize = 1024;

/// Column alignment for a GFM markdown table block (0x08).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TableAlignment {
    None,
    Left,
    Center,
    Right,
}

impl TableAlignment {
    pub fn from_wire(raw: u8) -> Option<TableAlignment> {
        match raw {
            0 => Some(TableAlignment::None),
            1 => Some(TableAlignment::Left),
            2 => Some(TableAlignment::Center),
            3 => Some(TableAlignment::Right),
            _ => None,
        }
    }

    pub fn to_wire(self) -> u8 {
        match self {
            TableAlignment::None => 0,
            TableAlignment::Left => 1,
            TableAlignment::Center => 2,
            TableAlignment::Right => 3,
        }
    }
}

/// A markdown block's payload, one variant per kind byte (0x01 to 0x08).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum MarkdownContent {
    Paragraph {
        lines: Vec<StyledLine>,
    },
    Heading {
        level: u8,
        lines: Vec<StyledLine>,
    },
    ListItem {
        indent: u8,
        ordered: bool,
        ordinal: u32,
        lines: Vec<StyledLine>,
    },
    Blockquote {
        lines: Vec<StyledLine>,
    },
    Rule,
    Spacer {
        height: u8,
    },
    CodeBlock {
        language: Vec<u8>,
        label: Vec<u8>,
        target_path: Vec<u8>,
        /// 0x01 copy, 0x02 open, 0x04 apply.
        capability_flags: u8,
        lines: Vec<StyledLine>,
    },
    Table {
        alignments: Vec<TableAlignment>,
        header: Vec<StyledLine>,
        rows: Vec<Vec<StyledLine>>,
    },
}

/// A tool call's outcome. `status` is authoritative over the `error` flag.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ToolStatus {
    Running,
    Complete,
    Error,
    Denied,
    Cancelled,
    ApprovalExpired,
}

impl ToolStatus {
    pub fn from_wire(raw: u8) -> Option<ToolStatus> {
        match raw {
            0 => Some(ToolStatus::Running),
            1 => Some(ToolStatus::Complete),
            2 => Some(ToolStatus::Error),
            3 => Some(ToolStatus::Denied),
            4 => Some(ToolStatus::Cancelled),
            5 => Some(ToolStatus::ApprovalExpired),
            _ => None,
        }
    }

    pub fn to_wire(self) -> u8 {
        match self {
            ToolStatus::Running => 0,
            ToolStatus::Complete => 1,
            ToolStatus::Error => 2,
            ToolStatus::Denied => 3,
            ToolStatus::Cancelled => 4,
            ToolStatus::ApprovalExpired => 5,
        }
    }
}

/// What a tool call's or approval card's preview lines show.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PreviewKind {
    Args,
    Diff,
    Command,
    Target,
}

impl PreviewKind {
    pub fn from_wire(raw: u8) -> Option<PreviewKind> {
        match raw {
            0 => Some(PreviewKind::Args),
            1 => Some(PreviewKind::Diff),
            2 => Some(PreviewKind::Command),
            3 => Some(PreviewKind::Target),
            _ => None,
        }
    }

    pub fn to_wire(self) -> u8 {
        match self {
            PreviewKind::Args => 0,
            PreviewKind::Diff => 1,
            PreviewKind::Command => 2,
            PreviewKind::Target => 3,
        }
    }
}

/// Which trust approved a tool call without asking.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AutoApproval {
    No,
    Session,
    Turn,
}

impl AutoApproval {
    pub fn from_wire(raw: u8) -> Option<AutoApproval> {
        match raw {
            0 => Some(AutoApproval::No),
            1 => Some(AutoApproval::Session),
            2 => Some(AutoApproval::Turn),
            _ => None,
        }
    }

    pub fn to_wire(self) -> u8 {
        match self {
            AutoApproval::No => 0,
            AutoApproval::Session => 1,
            AutoApproval::Turn => 2,
        }
    }
}

/// A system message's level.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SystemLevel {
    Info,
    Error,
}

impl SystemLevel {
    pub fn from_wire(raw: u8) -> Option<SystemLevel> {
        match raw {
            0 => Some(SystemLevel::Info),
            1 => Some(SystemLevel::Error),
            _ => None,
        }
    }

    pub fn to_wire(self) -> u8 {
        match self {
            SystemLevel::Info => 0,
            SystemLevel::Error => 1,
        }
    }
}

impl MessageBody {
    /// The body's type byte.
    pub fn type_byte(&self) -> u8 {
        match self {
            MessageBody::User { .. } => 0x01,
            MessageBody::Assistant { .. } => 0x02,
            MessageBody::Thinking { .. } => 0x03,
            MessageBody::ToolCall(_) => 0x04,
            MessageBody::System { .. } => 0x05,
            MessageBody::Usage(_) => 0x06,
            MessageBody::StyledAssistant { .. } => 0x07,
            MessageBody::StyledToolCall(_) => 0x08,
            MessageBody::ApprovalToolCall(_) => 0x09,
            MessageBody::AssistantMarkdown { .. } => 0x0A,
            MessageBody::ToolCallWithRetainedOutput { .. } => 0x0B,
            MessageBody::StyledToolCallWithRetainedOutput { .. } => 0x0C,
            MessageBody::ToolCallWithFolderRecovery { .. } => 0x0D,
            MessageBody::ToolCallWithSource { .. } => 0x0E,
            MessageBody::StyledToolCallWithSource { .. } => 0x0F,
            MessageBody::UserSentNow { .. } => 0x10,
        }
    }
}

impl MarkdownContent {
    /// The block's kind byte.
    pub fn kind_byte(&self) -> u8 {
        match self {
            MarkdownContent::Paragraph { .. } => 0x01,
            MarkdownContent::Heading { .. } => 0x02,
            MarkdownContent::ListItem { .. } => 0x03,
            MarkdownContent::Blockquote { .. } => 0x04,
            MarkdownContent::Rule => 0x05,
            MarkdownContent::Spacer { .. } => 0x06,
            MarkdownContent::CodeBlock { .. } => 0x07,
            MarkdownContent::Table { .. } => 0x08,
        }
    }
}

// ── Shared readers ──────────────────────────────────────────────────────────

/// A boolean byte. The protocol sends only 0 and 1, so any other value is `UnknownEnumValue`.
pub fn read_bool(cursor: &mut Cursor<'_>) -> Result<bool, ErrorKind> {
    match cursor.read_u8() {
        Ok(0) => Ok(false),
        Ok(1) => Ok(true),
        Ok(_) => Err(ErrorKind::UnknownEnumValue),
        Err(e) => Err(e),
    }
}

/// A 16-byte offer.
pub fn read_offer(cursor: &mut Cursor<'_>) -> Result<Offer, ErrorKind> {
    if cursor.remaining() < 16 {
        return Err(ErrorKind::UnexpectedEnd);
    }
    let mut offer = [0u8; 16];
    let mut index = 0;
    while index < 16 {
        match cursor.read_u8() {
            Ok(b) => offer[index] = b,
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(offer)
}

/// A u16 count of string16 lines, as preview and access lines are sent.
pub fn read_string16_list(cursor: &mut Cursor<'_>) -> Result<Vec<Vec<u8>>, ErrorKind> {
    let count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if count > cursor.remaining() / 2 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut lines = Vec::new();
    let mut index = 0;
    while index < count {
        match cursor.read_string16() {
            Ok(v) => lines.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(lines)
}

/// Fails with `TrailingBytes` unless `cursor` has read every byte of its window.
pub fn expect_end(cursor: &Cursor<'_>) -> Result<(), ErrorKind> {
    if cursor.is_at_end() {
        Ok(())
    } else {
        Err(ErrorKind::TrailingBytes)
    }
}

// ── Transcript ──────────────────────────────────────────────────────────────

/// Decodes a transcript payload. `cursor` starts at the version byte and its bytes end where the command ends.
pub fn decode_transcript(cursor: &mut Cursor<'_>) -> Result<Transcript, ErrorKind> {
    match cursor.read_u8() {
        Ok(TRANSCRIPT_VERSION) => {}
        Ok(_) => return Err(ErrorKind::UnknownEnumValue),
        Err(e) => return Err(e),
    }
    let mode = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let epoch = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let truncated = match read_bool(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let update = match mode {
        0 => TranscriptUpdate::FullReplace,
        1 => {
            let trim_front = match cursor.read_u32() {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            let base_count = match cursor.read_u32() {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            TranscriptUpdate::Append {
                trim_front,
                base_count,
            }
        }
        _ => return Err(ErrorKind::UnknownEnumValue),
    };
    let count = match cursor.read_u32() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // Each message is at least its id and its body length.
    if count > cursor.remaining() / 8 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut messages = Vec::new();
    let mut index = 0;
    while index < count {
        match read_message(cursor) {
            Ok(m) => messages.push(m),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(Transcript {
        epoch,
        truncated,
        update,
        messages,
    })
}

// A message is id:u32 + body_len:u32 + body; the body is read inside its own window so it cannot run into the next message.
fn read_message(cursor: &mut Cursor<'_>) -> Result<TranscriptMessage, ErrorKind> {
    let id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let len = match cursor.read_u32() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    let mut window = match cursor.window(len) {
        Ok(w) => w,
        Err(e) => return Err(e),
    };
    let decoded = read_body(&mut window);
    // The window keeps the packet's offsets, so moving to where it stopped makes an error point at the failing byte.
    cursor.pos = window.pos;
    match decoded {
        Ok(body) => match expect_end(&window) {
            Ok(()) => Ok(TranscriptMessage { id, body }),
            Err(e) => Err(e),
        },
        Err(e) => Err(e),
    }
}

/// Decodes one message body: its type byte and that type's fields. `cursor`'s bytes end where the body ends; the caller checks nothing is left.
pub fn read_body(cursor: &mut Cursor<'_>) -> Result<MessageBody, ErrorKind> {
    let kind = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match kind {
        0x01 => match cursor.read_string32() {
            Ok(text) => Ok(MessageBody::User { text }),
            Err(e) => Err(e),
        },
        0x02 => match cursor.read_string32() {
            Ok(text) => Ok(MessageBody::Assistant { text }),
            Err(e) => Err(e),
        },
        0x03 => read_thinking(cursor),
        0x04 => match read_tool_call(cursor) {
            Ok(call) => Ok(MessageBody::ToolCall(call)),
            Err(e) => Err(e),
        },
        0x05 => read_system(cursor),
        0x06 => match read_usage(cursor) {
            Ok(usage) => Ok(MessageBody::Usage(usage)),
            Err(e) => Err(e),
        },
        0x07 => match read_styled_lines(cursor) {
            Ok(lines) => Ok(MessageBody::StyledAssistant { lines }),
            Err(e) => Err(e),
        },
        0x08 => match read_styled_tool_call(cursor) {
            Ok(call) => Ok(MessageBody::StyledToolCall(call)),
            Err(e) => Err(e),
        },
        0x09 => match read_approval(cursor) {
            Ok(card) => Ok(MessageBody::ApprovalToolCall(card)),
            Err(e) => Err(e),
        },
        0x0A => match read_markdown_blocks(cursor) {
            Ok(blocks) => Ok(MessageBody::AssistantMarkdown { blocks }),
            Err(e) => Err(e),
        },
        0x0B => read_tool_call_with_retained_output(cursor),
        0x0C => read_styled_tool_call_with_retained_output(cursor),
        0x0D => read_tool_call_with_folder_recovery(cursor),
        0x0E => read_tool_call_with_source(cursor),
        0x0F => read_styled_tool_call_with_source(cursor),
        0x10 => match cursor.read_string32() {
            Ok(text) => Ok(MessageBody::UserSentNow { text }),
            Err(e) => Err(e),
        },
        _ => Err(ErrorKind::UnknownEnumValue),
    }
}

fn read_thinking(cursor: &mut Cursor<'_>) -> Result<MessageBody, ErrorKind> {
    let collapsed = match read_bool(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let text = match cursor.read_string32() {
        Ok(text) => text,
        Err(e) => return Err(e),
    };
    // A u32 `duration_ms` follows the text. A body that stops after the text is the older shape and decodes with a duration of 0, so the decoder accepts both.
    if cursor.is_at_end() {
        return Ok(MessageBody::Thinking {
            collapsed,
            text,
            duration_ms: 0,
        });
    }
    // Explicit `match` rather than `?`, like the rest of this file: the Aeneas totality proof cannot split the `?` desugaring.
    match cursor.read_u32() {
        Ok(duration_ms) => Ok(MessageBody::Thinking {
            collapsed,
            text,
            duration_ms,
        }),
        Err(e) => Err(e),
    }
}

fn read_system(cursor: &mut Cursor<'_>) -> Result<MessageBody, ErrorKind> {
    let level = match cursor.read_u8() {
        Ok(raw) => match SystemLevel::from_wire(raw) {
            Some(level) => level,
            None => return Err(ErrorKind::UnknownEnumValue),
        },
        Err(e) => return Err(e),
    };
    match cursor.read_string32() {
        Ok(text) => Ok(MessageBody::System { level, text }),
        Err(e) => Err(e),
    }
}

fn read_usage(cursor: &mut Cursor<'_>) -> Result<Usage, ErrorKind> {
    let input = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let output = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let cache_read = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let cache_write = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let cost_micros = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(Usage {
        input,
        output,
        cache_read,
        cache_write,
        cost_micros,
    })
}

// ── Tool calls ──────────────────────────────────────────────────────────────

fn read_tool_call_header(cursor: &mut Cursor<'_>) -> Result<ToolCallHeader, ErrorKind> {
    let status = match cursor.read_u8() {
        Ok(raw) => match ToolStatus::from_wire(raw) {
            Some(status) => status,
            None => return Err(ErrorKind::UnknownEnumValue),
        },
        Err(e) => return Err(e),
    };
    let error = match read_bool(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let collapsed = match read_bool(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let duration_ms = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let name = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let summary = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let state = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let step = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ToolCallHeader {
        status,
        error,
        collapsed,
        duration_ms,
        name,
        summary,
        state,
        step,
    })
}

fn read_preview_kind(cursor: &mut Cursor<'_>) -> Result<PreviewKind, ErrorKind> {
    match cursor.read_u8() {
        Ok(raw) => match PreviewKind::from_wire(raw) {
            Some(kind) => Ok(kind),
            None => Err(ErrorKind::UnknownEnumValue),
        },
        Err(e) => Err(e),
    }
}

// auto_approved:u8, then the optional preview: preview_kind:u8 + u16 count of string16 lines.
fn read_tool_call_footer(cursor: &mut Cursor<'_>) -> Result<ToolCallFooter, ErrorKind> {
    let auto_approved = match cursor.read_u8() {
        Ok(raw) => match AutoApproval::from_wire(raw) {
            Some(scope) => scope,
            None => return Err(ErrorKind::UnknownEnumValue),
        },
        Err(e) => return Err(e),
    };
    if cursor.is_at_end() {
        return Ok(ToolCallFooter {
            auto_approved,
            preview_kind: PreviewKind::Args,
            preview_lines: Vec::new(),
        });
    }
    let preview_kind = match read_preview_kind(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let preview_lines = match read_string16_list(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ToolCallFooter {
        auto_approved,
        preview_kind,
        preview_lines,
    })
}

fn read_tool_call(cursor: &mut Cursor<'_>) -> Result<ToolCall, ErrorKind> {
    let header = match read_tool_call_header(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let result = match cursor.read_string32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let footer = match read_tool_call_footer(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ToolCall {
        header,
        result,
        footer,
    })
}

fn read_styled_tool_call(cursor: &mut Cursor<'_>) -> Result<StyledToolCall, ErrorKind> {
    let header = match read_tool_call_header(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let lines = match read_styled_lines(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let footer = match read_tool_call_footer(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(StyledToolCall {
        header,
        lines,
        footer,
    })
}

fn read_tool_call_with_retained_output(cursor: &mut Cursor<'_>) -> Result<MessageBody, ErrorKind> {
    let retained_output_offer = match read_offer(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match read_tool_call(cursor) {
        Ok(call) => Ok(MessageBody::ToolCallWithRetainedOutput {
            retained_output_offer,
            call,
        }),
        Err(e) => Err(e),
    }
}

fn read_styled_tool_call_with_retained_output(
    cursor: &mut Cursor<'_>,
) -> Result<MessageBody, ErrorKind> {
    let retained_output_offer = match read_offer(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match read_styled_tool_call(cursor) {
        Ok(call) => Ok(MessageBody::StyledToolCallWithRetainedOutput {
            retained_output_offer,
            call,
        }),
        Err(e) => Err(e),
    }
}

fn read_tool_call_with_folder_recovery(cursor: &mut Cursor<'_>) -> Result<MessageBody, ErrorKind> {
    let folder_recovery_offer = match read_offer(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let action_label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let key_hint = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match read_tool_call(cursor) {
        Ok(call) => Ok(MessageBody::ToolCallWithFolderRecovery {
            folder_recovery_offer,
            action_label,
            key_hint,
            call,
        }),
        Err(e) => Err(e),
    }
}

// source_offer:16 + source_label:string16 + retained_output_present:u8 (0 or 1) + retained_output_offer:16 when present.
fn read_source_link(cursor: &mut Cursor<'_>) -> Result<SourceLink, ErrorKind> {
    let offer = match read_offer(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let present = match read_bool(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let retained_output_offer = if present {
        match read_offer(cursor) {
            Ok(v) => Some(v),
            Err(e) => return Err(e),
        }
    } else {
        None
    };
    Ok(SourceLink {
        offer,
        label,
        retained_output_offer,
    })
}

fn read_tool_call_with_source(cursor: &mut Cursor<'_>) -> Result<MessageBody, ErrorKind> {
    let source = match read_source_link(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match read_tool_call(cursor) {
        Ok(call) => Ok(MessageBody::ToolCallWithSource { source, call }),
        Err(e) => Err(e),
    }
}

fn read_styled_tool_call_with_source(cursor: &mut Cursor<'_>) -> Result<MessageBody, ErrorKind> {
    let source = match read_source_link(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match read_styled_tool_call(cursor) {
        Ok(call) => Ok(MessageBody::StyledToolCallWithSource { source, call }),
        Err(e) => Err(e),
    }
}

// ── Approval card ───────────────────────────────────────────────────────────

fn read_approval(cursor: &mut Cursor<'_>) -> Result<ApprovalCard, ErrorKind> {
    let status = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let name = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let summary = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let tool_call_id = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let session_id = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let request_id = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let preview_kind = match read_preview_kind(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let preview_lines = match read_string16_list(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let access_lines = match read_string16_list(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let rule_text = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let actions = match read_approval_actions(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    // The key hint comes once, after the action list (the #5429 docs fix).
    let key_hint_keys = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let key_hint_action = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ApprovalCard {
        status,
        name,
        summary,
        tool_call_id,
        session_id,
        request_id,
        preview_kind,
        preview_lines,
        access_lines,
        rule_text,
        actions,
        key_hint_keys,
        key_hint_action,
    })
}

// A u8 count, so 255 actions at most; each is key:string8 + decision:u8 + label:string16.
fn read_approval_actions(cursor: &mut Cursor<'_>) -> Result<Vec<ApprovalAction>, ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if count > cursor.remaining() / 4 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut actions = Vec::new();
    let mut index = 0;
    while index < count {
        match read_approval_action(cursor) {
            Ok(v) => actions.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(actions)
}

fn read_approval_action(cursor: &mut Cursor<'_>) -> Result<ApprovalAction, ErrorKind> {
    let key = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let decision = match cursor.read_u8() {
        Ok(raw) => match AgentApprovalDecision::from_wire(raw) {
            Some(d) => d,
            None => return Err(ErrorKind::UnknownEnumValue),
        },
        Err(e) => return Err(e),
    };
    let label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ApprovalAction {
        key,
        decision,
        label,
    })
}

// ── Styled lines ────────────────────────────────────────────────────────────

/// A u16 count of styled lines, each a u16 count of runs.
pub fn read_styled_lines(cursor: &mut Cursor<'_>) -> Result<Vec<StyledLine>, ErrorKind> {
    let count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if count > cursor.remaining() / 2 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut lines = Vec::new();
    let mut index = 0;
    while index < count {
        match read_styled_line(cursor) {
            Ok(v) => lines.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(lines)
}

// A helper keeps `return` out of nested loops, which #5399 found Aeneas cannot translate.
fn read_styled_line(cursor: &mut Cursor<'_>) -> Result<StyledLine, ErrorKind> {
    let count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A run is at least text_len:2 + fg:3 + bg:3 + flags:1.
    if count > cursor.remaining() / 9 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut runs = Vec::new();
    let mut index = 0;
    while index < count {
        match read_styled_run(cursor) {
            Ok(v) => runs.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(StyledLine { runs })
}

fn read_styled_run(cursor: &mut Cursor<'_>) -> Result<StyledRun, ErrorKind> {
    let text = match cursor.read_string16() {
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
    let flags = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let url = if flags & RUN_FLAG_LINK != 0 {
        match cursor.read_string16() {
            Ok(v) => Some(v),
            Err(e) => return Err(e),
        }
    } else {
        None
    };
    Ok(StyledRun {
        text,
        fg,
        bg,
        flags,
        url,
    })
}

// ── Markdown ────────────────────────────────────────────────────────────────

fn read_markdown_blocks(cursor: &mut Cursor<'_>) -> Result<Vec<MarkdownBlock>, ErrorKind> {
    let count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A block is at least block_id:4 + kind:1 + flags:1.
    if count > cursor.remaining() / 6 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut blocks = Vec::new();
    let mut index = 0;
    while index < count {
        match read_markdown_block(cursor) {
            Ok(v) => blocks.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(blocks)
}

fn read_markdown_block(cursor: &mut Cursor<'_>) -> Result<MarkdownBlock, ErrorKind> {
    let block_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let kind = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let flags = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let content = match kind {
        0x01 => match read_styled_lines(cursor) {
            Ok(lines) => MarkdownContent::Paragraph { lines },
            Err(e) => return Err(e),
        },
        0x02 => match read_heading(cursor) {
            Ok(v) => v,
            Err(e) => return Err(e),
        },
        0x03 => match read_list_item(cursor) {
            Ok(v) => v,
            Err(e) => return Err(e),
        },
        0x04 => match read_styled_lines(cursor) {
            Ok(lines) => MarkdownContent::Blockquote { lines },
            Err(e) => return Err(e),
        },
        0x05 => MarkdownContent::Rule,
        0x06 => match cursor.read_u8() {
            Ok(height) => MarkdownContent::Spacer { height },
            Err(e) => return Err(e),
        },
        0x07 => match read_code_block(cursor) {
            Ok(v) => v,
            Err(e) => return Err(e),
        },
        0x08 => match read_table(cursor) {
            Ok(v) => v,
            Err(e) => return Err(e),
        },
        _ => return Err(ErrorKind::UnknownEnumValue),
    };
    Ok(MarkdownBlock {
        block_id,
        flags,
        content,
    })
}

fn read_heading(cursor: &mut Cursor<'_>) -> Result<MarkdownContent, ErrorKind> {
    let level = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match read_styled_lines(cursor) {
        Ok(lines) => Ok(MarkdownContent::Heading { level, lines }),
        Err(e) => Err(e),
    }
}

fn read_list_item(cursor: &mut Cursor<'_>) -> Result<MarkdownContent, ErrorKind> {
    let indent = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let ordered = match read_bool(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let ordinal = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match read_styled_lines(cursor) {
        Ok(lines) => Ok(MarkdownContent::ListItem {
            indent,
            ordered,
            ordinal,
            lines,
        }),
        Err(e) => Err(e),
    }
}

fn read_code_block(cursor: &mut Cursor<'_>) -> Result<MarkdownContent, ErrorKind> {
    let language = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let target_path = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let capability_flags = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match read_styled_lines(cursor) {
        Ok(lines) => Ok(MarkdownContent::CodeBlock {
            language,
            label,
            target_path,
            capability_flags,
            lines,
        }),
        Err(e) => Err(e),
    }
}

fn read_table(cursor: &mut Cursor<'_>) -> Result<MarkdownContent, ErrorKind> {
    let column_count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if column_count == 0 || column_count > MAX_TABLE_COLUMNS {
        return Err(ErrorKind::UnknownEnumValue);
    }
    let alignments = match read_table_alignments(cursor, column_count) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let header = match read_table_row(cursor, column_count) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let row_count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if row_count >= MAX_TABLE_CELLS || row_count + 1 > MAX_TABLE_CELLS / column_count {
        return Err(ErrorKind::CountExceedsWindow);
    }
    match read_table_rows(cursor, row_count, column_count) {
        Ok(rows) => Ok(MarkdownContent::Table {
            alignments,
            header,
            rows,
        }),
        Err(e) => Err(e),
    }
}

fn read_table_alignments(
    cursor: &mut Cursor<'_>,
    column_count: usize,
) -> Result<Vec<TableAlignment>, ErrorKind> {
    if column_count > cursor.remaining() {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut alignments = Vec::new();
    let mut index = 0;
    while index < column_count {
        match read_table_alignment(cursor) {
            Ok(v) => alignments.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(alignments)
}

fn read_table_alignment(cursor: &mut Cursor<'_>) -> Result<TableAlignment, ErrorKind> {
    match cursor.read_u8() {
        Ok(raw) => match TableAlignment::from_wire(raw) {
            Some(v) => Ok(v),
            None => Err(ErrorKind::UnknownEnumValue),
        },
        Err(e) => Err(e),
    }
}

fn read_table_row(
    cursor: &mut Cursor<'_>,
    column_count: usize,
) -> Result<Vec<StyledLine>, ErrorKind> {
    // Each cell is at least run_count: u16 (2 bytes).
    if column_count > cursor.remaining() / 2 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut cells = Vec::new();
    let mut index = 0;
    while index < column_count {
        match read_styled_line(cursor) {
            Ok(v) => cells.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(cells)
}

fn read_table_rows(
    cursor: &mut Cursor<'_>,
    row_count: usize,
    column_count: usize,
) -> Result<Vec<Vec<StyledLine>>, ErrorKind> {
    if column_count == 0 || column_count > MAX_TABLE_COLUMNS {
        return Err(ErrorKind::UnknownEnumValue);
    }
    // Check `row_count * column_count * 2 <= remaining` without multiplying:
    // `column_count` is guaranteed in 1..=64 here so the Lean totality proof holds locally.
    if row_count > (cursor.remaining() / 2) / column_count {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut rows = Vec::new();
    let mut index = 0;
    while index < row_count {
        match read_table_row(cursor, column_count) {
            Ok(v) => rows.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(rows)
}

#[cfg(test)]
mod tests;

// ── Golden values ───────────────────────────────────────────────────────────

/// Test-only: a transcript as the golden fixtures' `expected` value, keyed as `test/support/protocol_golden/messages/agent.ex` writes it.
#[cfg(test)]
pub(crate) mod golden {
    use super::*;
    use crate::generated::golden::GoldenValue;

    pub(crate) fn int(v: impl Into<u64>) -> GoldenValue {
        GoldenValue::Int(v.into())
    }

    pub(crate) fn flag(v: bool) -> GoldenValue {
        GoldenValue::Int(u64::from(v))
    }

    pub(crate) fn bytes(v: &[u8]) -> GoldenValue {
        GoldenValue::Bytes(v.to_vec())
    }

    pub(crate) fn texts(lines: &[Vec<u8>]) -> GoldenValue {
        GoldenValue::List(lines.iter().map(|l| bytes(l)).collect())
    }

    pub(crate) fn transcript(t: &Transcript) -> GoldenValue {
        let mut fields = vec![("Version", int(TRANSCRIPT_VERSION))];
        match t.update {
            TranscriptUpdate::FullReplace => {
                fields.push(("Mode", int(0u8)));
                fields.push(("Epoch", int(t.epoch)));
                fields.push(("Truncated", flag(t.truncated)));
            }
            TranscriptUpdate::Append {
                trim_front,
                base_count,
            } => {
                fields.push(("Mode", int(1u8)));
                fields.push(("Epoch", int(t.epoch)));
                fields.push(("Truncated", flag(t.truncated)));
                fields.push(("TrimFront", int(trim_front)));
                fields.push(("BaseCount", int(base_count)));
            }
        }
        let messages = t
            .messages
            .iter()
            .map(|m| GoldenValue::Map(vec![("ID", int(m.id)), ("Body", body(&m.body))]))
            .collect();
        fields.push(("Messages", GoldenValue::List(messages)));
        GoldenValue::Map(fields)
    }

    fn body(b: &MessageBody) -> GoldenValue {
        let mut fields = vec![("Type", int(b.type_byte()))];
        match b {
            MessageBody::User { text }
            | MessageBody::Assistant { text }
            | MessageBody::UserSentNow { text } => {
                fields.push(("Text", bytes(text)));
            }
            MessageBody::Thinking {
                collapsed,
                text,
                duration_ms,
            } => {
                fields.push(("Collapsed", flag(*collapsed)));
                fields.push(("Text", bytes(text)));
                fields.push(("DurationMs", int(*duration_ms)));
            }
            MessageBody::ToolCall(call) => tool_call(&mut fields, call),
            MessageBody::System { level, text } => {
                fields.push(("Level", int(level.to_wire())));
                fields.push(("Text", bytes(text)));
            }
            MessageBody::Usage(u) => {
                fields.push(("Input", int(u.input)));
                fields.push(("Output", int(u.output)));
                fields.push(("CacheRead", int(u.cache_read)));
                fields.push(("CacheWrite", int(u.cache_write)));
                fields.push(("CostMicros", int(u.cost_micros)));
            }
            MessageBody::StyledAssistant { lines } => fields.push(("Lines", styled_lines(lines))),
            MessageBody::StyledToolCall(call) => styled_tool_call(&mut fields, call),
            MessageBody::ApprovalToolCall(card) => approval(&mut fields, card),
            MessageBody::AssistantMarkdown { blocks } => fields.push((
                "Blocks",
                GoldenValue::List(blocks.iter().map(markdown_block).collect()),
            )),
            MessageBody::ToolCallWithRetainedOutput {
                retained_output_offer,
                call,
            } => {
                fields.push(("RetainedOutputOffer", bytes(retained_output_offer)));
                tool_call(&mut fields, call);
            }
            MessageBody::StyledToolCallWithRetainedOutput {
                retained_output_offer,
                call,
            } => {
                fields.push(("RetainedOutputOffer", bytes(retained_output_offer)));
                styled_tool_call(&mut fields, call);
            }
            MessageBody::ToolCallWithFolderRecovery {
                folder_recovery_offer,
                action_label,
                key_hint,
                call,
            } => {
                fields.push(("FolderRecoveryOffer", bytes(folder_recovery_offer)));
                fields.push(("ActionLabel", bytes(action_label)));
                fields.push(("KeyHint", bytes(key_hint)));
                tool_call(&mut fields, call);
            }
            MessageBody::ToolCallWithSource { source, call } => {
                source_link(&mut fields, source);
                tool_call(&mut fields, call);
            }
            MessageBody::StyledToolCallWithSource { source, call } => {
                source_link(&mut fields, source);
                styled_tool_call(&mut fields, call);
            }
        }
        GoldenValue::Map(fields)
    }

    type Fields = Vec<(&'static str, GoldenValue)>;

    fn source_link(fields: &mut Fields, source: &SourceLink) {
        fields.push(("SourceOffer", bytes(&source.offer)));
        fields.push(("SourceLabel", bytes(&source.label)));
        fields.push((
            "RetainedOutputPresent",
            flag(source.retained_output_offer.is_some()),
        ));
        if let Some(offer) = &source.retained_output_offer {
            fields.push(("RetainedOutputOffer", bytes(offer)));
        }
    }

    fn tool_call_header(fields: &mut Fields, h: &ToolCallHeader) {
        fields.push(("Status", int(h.status.to_wire())));
        fields.push(("Error", flag(h.error)));
        fields.push(("Collapsed", flag(h.collapsed)));
        fields.push(("DurationMs", int(h.duration_ms)));
        fields.push(("Name", bytes(&h.name)));
        fields.push(("Summary", bytes(&h.summary)));
        fields.push(("State", int(h.state)));
        fields.push(("Step", bytes(&h.step)));
    }

    fn tool_call_footer(fields: &mut Fields, f: &ToolCallFooter) {
        fields.push(("AutoApproved", int(f.auto_approved.to_wire())));
        fields.push(("PreviewKind", int(f.preview_kind.to_wire())));
        fields.push(("PreviewLines", texts(&f.preview_lines)));
    }

    fn tool_call(fields: &mut Fields, call: &ToolCall) {
        tool_call_header(fields, &call.header);
        fields.push(("Result", bytes(&call.result)));
        tool_call_footer(fields, &call.footer);
    }

    fn styled_tool_call(fields: &mut Fields, call: &StyledToolCall) {
        tool_call_header(fields, &call.header);
        fields.push(("Lines", styled_lines(&call.lines)));
        tool_call_footer(fields, &call.footer);
    }

    fn approval(fields: &mut Fields, card: &ApprovalCard) {
        fields.push(("Status", int(card.status)));
        fields.push(("Name", bytes(&card.name)));
        fields.push(("Summary", bytes(&card.summary)));
        fields.push(("ToolCallID", bytes(&card.tool_call_id)));
        fields.push(("SessionID", bytes(&card.session_id)));
        fields.push(("RequestID", bytes(&card.request_id)));
        fields.push(("PreviewKind", int(card.preview_kind.to_wire())));
        fields.push(("PreviewLines", texts(&card.preview_lines)));
        fields.push(("AccessLines", texts(&card.access_lines)));
        fields.push(("RuleText", bytes(&card.rule_text)));
        let actions = card
            .actions
            .iter()
            .map(|a| {
                GoldenValue::Map(vec![
                    ("Key", bytes(&a.key)),
                    ("Decision", int(a.decision.to_wire())),
                    ("Label", bytes(&a.label)),
                ])
            })
            .collect();
        fields.push(("Actions", GoldenValue::List(actions)));
        fields.push(("KeyHintKeys", bytes(&card.key_hint_keys)));
        fields.push(("KeyHintAction", bytes(&card.key_hint_action)));
    }

    fn styled_lines(lines: &[StyledLine]) -> GoldenValue {
        GoldenValue::List(
            lines
                .iter()
                .map(|line| {
                    GoldenValue::Map(vec![(
                        "Runs",
                        GoldenValue::List(line.runs.iter().map(styled_run).collect()),
                    )])
                })
                .collect(),
        )
    }

    fn styled_run(run: &StyledRun) -> GoldenValue {
        let mut fields = vec![
            ("Text", bytes(&run.text)),
            ("FG", int(run.fg)),
            ("BG", int(run.bg)),
            ("Flags", int(run.flags)),
        ];
        if let Some(url) = &run.url {
            fields.push(("URL", bytes(url)));
        }
        GoldenValue::Map(fields)
    }

    fn markdown_block(block: &MarkdownBlock) -> GoldenValue {
        let mut fields = vec![
            ("BlockID", int(block.block_id)),
            ("Kind", int(block.content.kind_byte())),
            ("Flags", int(block.flags)),
        ];
        match &block.content {
            MarkdownContent::Paragraph { lines } | MarkdownContent::Blockquote { lines } => {
                fields.push(("Lines", styled_lines(lines)));
            }
            MarkdownContent::Heading { level, lines } => {
                fields.push(("Level", int(*level)));
                fields.push(("Lines", styled_lines(lines)));
            }
            MarkdownContent::ListItem {
                indent,
                ordered,
                ordinal,
                lines,
            } => {
                fields.push(("Indent", int(*indent)));
                fields.push(("Ordered", flag(*ordered)));
                fields.push(("Ordinal", int(*ordinal)));
                fields.push(("Lines", styled_lines(lines)));
            }
            MarkdownContent::Rule => {}
            MarkdownContent::Spacer { height } => fields.push(("Height", int(*height))),
            MarkdownContent::CodeBlock {
                language,
                label,
                target_path,
                capability_flags,
                lines,
            } => {
                fields.push(("Language", bytes(language)));
                fields.push(("Label", bytes(label)));
                fields.push(("TargetPath", bytes(target_path)));
                fields.push(("CapabilityFlags", int(*capability_flags)));
                fields.push(("Lines", styled_lines(lines)));
            }
            MarkdownContent::Table {
                alignments,
                header,
                rows,
            } => {
                fields.push(("ColumnCount", int(alignments.len() as u64)));
                fields.push((
                    "Alignments",
                    GoldenValue::List(alignments.iter().map(|a| int(a.to_wire())).collect()),
                ));
                fields.push(("HeaderCells", styled_lines(header)));
                fields.push(("RowCount", int(rows.len() as u64)));
                fields.push((
                    "Rows",
                    GoldenValue::List(rows.iter().map(|row| styled_lines(row)).collect()),
                ));
            }
        }
        GoldenValue::Map(fields)
    }
}
