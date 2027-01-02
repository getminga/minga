//! The two transcripts of a [`MingaConversationSnapshot`]: the main transcript (`gui_agent_transcript`, 0x86) and the open subagent peek's child transcript (`gui_subagent_peek_transcript`, 0xB0), with every message the model holds for them.
//!
//! A transcript is read by index. [`minga_conversation_snapshot_transcript`] writes its seeded flag, epoch, truncation and message count; [`minga_conversation_snapshot_message`] returns a borrowed pointer to message `index`, which the body accessors below take. That pointer is the message's identity: it is `Arc::as_ptr` of the shared `minga_model::conversation::Message`, so two snapshots return the same pointer for a message exactly when they share it, and a message a later frame streamed again is a new one. It stays valid, and unique among live messages, while the snapshot that returned it is alive, so a shell that compares identities keeps the older snapshot alive until the comparison is done.
//!
//! [`minga_conversation_snapshot_same_transcript`] says in constant time whether two snapshots hold the very transcript (no frame between them changed it), and [`minga_conversation_snapshot_transcript_overlap`] says which run of the older snapshot's messages the newer one still holds, so a shell rebuilds only the messages a frame added. Every byte pointer borrows from the snapshot and stays valid until `minga_conversation_snapshot_free`. Every string a message holds is valid UTF-8 (`minga_model::conversation::HeldTranscript::messages`).

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;
use std::sync::Arc;

use minga_model::conversation::{HeldTranscript, Message};
use minga_wire::hand::agent_conversation::{
    ApprovalCard, MarkdownBlock, MarkdownContent, MessageBody, Offer, StyledLine, StyledRun,
    ToolCallFooter, ToolCallHeader, TranscriptMessage,
};

use super::conversation::snapshot_conversation;
use super::overlays::{NO_BYTES, bytes};
use super::{MingaBytes, MingaConversationSnapshot};

/// The main transcript, for the `transcript` argument.
pub const MINGA_TRANSCRIPT_MAIN: u8 = 0;
/// The open subagent peek's child transcript, for the `transcript` argument.
pub const MINGA_TRANSCRIPT_PEEK: u8 = 1;

/// One transcript message, borrowed from the snapshot that returned it. Opaque: the pointer names the shared `TranscriptMessage`, and its address is the message's identity.
pub struct MingaTranscriptMessage {
    _opaque: [u8; 0],
}

/// A transcript's state: whether a full replace seeded it, its epoch, whether older messages sit outside the resident window, and how many messages it holds.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaTranscript {
    pub seeded: bool,
    pub epoch: u32,
    pub truncated: bool,
    pub message_count: usize,
}

/// What every message has: its BEAM id, its body type byte as sent (0x01 to 0x10), and the counts its kind's children are read by. `line_count` is a styled assistant's (0x07) lines; `block_count` an assistant markdown message's (0x0A) blocks.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaTranscriptMessageHeader {
    pub id: u32,
    pub kind: u8,
    pub line_count: usize,
    pub block_count: usize,
}

/// The text of a user (0x01), assistant (0x02), thinking (0x03), system (0x05) or sent-now (0x10) message. `collapsed` and `duration_ms` are a thinking message's, `system_level` a system message's (0 info, 1 error).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaTranscriptText {
    pub text: MingaBytes,
    pub collapsed: bool,
    pub duration_ms: u32,
    pub system_level: u8,
}

impl Default for MingaTranscriptText {
    fn default() -> Self {
        Self {
            text: NO_BYTES,
            collapsed: false,
            duration_ms: 0,
            system_level: 0,
        }
    }
}

/// A usage message's token counts and cost in micro-units (0x06).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaTranscriptUsage {
    pub input: u32,
    pub output: u32,
    pub cache_read: u32,
    pub cache_write: u32,
    pub cost_micros: u32,
}

/// A 16-byte opaque offer, as sent.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaOffer {
    pub bytes: [u8; 16],
}

/// A tool call, plain (0x04, 0x0B, 0x0D, 0x0E) or styled (0x08, 0x0C, 0x0F). `status`, `auto_approved` and `preview_kind` are the wire bytes; `state` is the design-token state byte. A plain call's result is `result`; a styled call's is `result_line_count` styled lines. The offers are present when their `has_` flag is: the retained output (0x0B, 0x0C, and 0x0E or 0x0F when the source link carries one), the folder recovery with its action label and key hint (0x0D) and the source link with its label (0x0E, 0x0F).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaTranscriptToolCall {
    pub styled: bool,
    pub status: u8,
    pub error: bool,
    pub collapsed: bool,
    pub duration_ms: u32,
    pub name: MingaBytes,
    pub summary: MingaBytes,
    pub state: u8,
    pub step: MingaBytes,
    pub result: MingaBytes,
    pub result_line_count: usize,
    pub auto_approved: u8,
    pub preview_kind: u8,
    pub preview_line_count: usize,
    pub has_retained_output: bool,
    pub retained_output_offer: MingaOffer,
    pub has_folder_recovery: bool,
    pub folder_recovery_offer: MingaOffer,
    pub folder_recovery_label: MingaBytes,
    pub folder_recovery_key_hint: MingaBytes,
    pub has_source: bool,
    pub source_offer: MingaOffer,
    pub source_label: MingaBytes,
}

impl Default for MingaTranscriptToolCall {
    fn default() -> Self {
        Self {
            styled: false,
            status: 0,
            error: false,
            collapsed: false,
            duration_ms: 0,
            name: NO_BYTES,
            summary: NO_BYTES,
            state: 0,
            step: NO_BYTES,
            result: NO_BYTES,
            result_line_count: 0,
            auto_approved: 0,
            preview_kind: 0,
            preview_line_count: 0,
            has_retained_output: false,
            retained_output_offer: MingaOffer::default(),
            has_folder_recovery: false,
            folder_recovery_offer: MingaOffer::default(),
            folder_recovery_label: NO_BYTES,
            folder_recovery_key_hint: NO_BYTES,
            has_source: false,
            source_offer: MingaOffer::default(),
            source_label: NO_BYTES,
        }
    }
}

/// A tool call waiting for the user's decision (0x09). `preview_kind` is the wire byte. Its preview lines, access lines and actions are read by index; the key hint's keys are empty while the card's own keys answer it.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaTranscriptApproval {
    pub status: u8,
    pub name: MingaBytes,
    pub summary: MingaBytes,
    pub tool_call_id: MingaBytes,
    pub session_id: MingaBytes,
    pub request_id: MingaBytes,
    pub preview_kind: u8,
    pub preview_line_count: usize,
    pub access_line_count: usize,
    pub rule_text: MingaBytes,
    pub action_count: usize,
    pub key_hint_keys: MingaBytes,
    pub key_hint_action: MingaBytes,
}

impl Default for MingaTranscriptApproval {
    fn default() -> Self {
        Self {
            status: 0,
            name: NO_BYTES,
            summary: NO_BYTES,
            tool_call_id: NO_BYTES,
            session_id: NO_BYTES,
            request_id: NO_BYTES,
            preview_kind: 0,
            preview_line_count: 0,
            access_line_count: 0,
            rule_text: NO_BYTES,
            action_count: 0,
            key_hint_keys: NO_BYTES,
            key_hint_action: NO_BYTES,
        }
    }
}

/// One control on an approval card: the key that answers it, the `agent_approval_decision` byte it sends, and its words.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaTranscriptApprovalAction {
    pub key: MingaBytes,
    pub decision: u8,
    pub label: MingaBytes,
}

/// One styled run. `fg` and `bg` are 0xRRGGBB; `flags` is the byte as sent (0x01 bold, 0x02 italic, 0x04 underline, 0x08 link, 0x10 code), and `url` is the link's, present exactly when `has_url`.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaTranscriptRun {
    pub text: MingaBytes,
    pub fg: u32,
    pub bg: u32,
    pub flags: u8,
    pub has_url: bool,
    pub url: MingaBytes,
}

impl Default for MingaTranscriptRun {
    fn default() -> Self {
        Self {
            text: NO_BYTES,
            fg: 0,
            bg: 0,
            flags: 0,
            has_url: false,
            url: NO_BYTES,
        }
    }
}

/// One assistant markdown block. `kind` is the kind byte (0x01 paragraph, 0x02 heading, 0x03 list item, 0x04 blockquote, 0x05 rule, 0x06 spacer, 0x07 code block, 0x08 table); each kind's own fields are set and the others zero or empty. Its styled lines (or table rows/cells) are read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaTranscriptMarkdownBlock {
    pub block_id: u32,
    pub kind: u8,
    pub flags: u8,
    pub level: u8,
    pub indent: u8,
    pub ordered: bool,
    pub ordinal: u32,
    pub height: u8,
    pub language: MingaBytes,
    pub label: MingaBytes,
    pub target_path: MingaBytes,
    pub capability_flags: u8,
    pub line_count: usize,
    pub table_column_count: usize,
    pub table_row_count: usize,
}

impl Default for MingaTranscriptMarkdownBlock {
    fn default() -> Self {
        Self {
            block_id: 0,
            kind: 0,
            flags: 0,
            level: 0,
            indent: 0,
            ordered: false,
            ordinal: 0,
            height: 0,
            language: NO_BYTES,
            label: NO_BYTES,
            target_path: NO_BYTES,
            capability_flags: 0,
            line_count: 0,
            table_column_count: 0,
            table_row_count: 0,
        }
    }
}

/// The transcript `which` names in `snapshot`: the main one, or the open peek's child transcript (`None` while no peek is open).
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL.
unsafe fn held<'a>(
    snapshot: *const MingaConversationSnapshot,
    which: u8,
) -> Option<&'a HeldTranscript> {
    // SAFETY: forwarded from the caller.
    let conversation = unsafe { snapshot_conversation(snapshot) }?;
    match which {
        MINGA_TRANSCRIPT_MAIN => Some(conversation.transcript()),
        MINGA_TRANSCRIPT_PEEK => conversation.peek().map(|peek| peek.transcript()),
        _ => None,
    }
}

/// The identity pointer of a shared message.
fn identity(message: &Message) -> *const MingaTranscriptMessage {
    // Nothing dereferences a `MingaTranscriptMessage`; the pointer only names the shared `TranscriptMessage`, and `read_message` casts it back.
    Arc::as_ptr(message).cast()
}

/// Reads the message behind `message` through `read` and writes the result to `out`, behind the FFI panic guard. Returns whether it wrote.
///
/// # Safety
/// `message` must come from `minga_conversation_snapshot_message` of a live snapshot, or be NULL; `out` must be writable or NULL.
unsafe fn read_message<T>(
    message: *const MingaTranscriptMessage,
    out: *mut T,
    read: impl FnOnce(&TranscriptMessage) -> Option<T>,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if out.is_null() || message.is_null() {
            return false;
        }
        // SAFETY: the caller guarantees `message` names a `TranscriptMessage` its live snapshot shares.
        let message = unsafe { &*message.cast::<TranscriptMessage>() };
        let Some(value) = read(message) else {
            return false;
        };
        // SAFETY: `out` was checked non-null and the caller guarantees it is writable.
        unsafe { out.write(value) };
        true
    }))
    .unwrap_or(false)
}

fn offer(value: &Offer) -> MingaOffer {
    MingaOffer { bytes: *value }
}

fn run(value: &StyledRun) -> MingaTranscriptRun {
    MingaTranscriptRun {
        text: bytes(&value.text),
        fg: value.fg,
        bg: value.bg,
        flags: value.flags,
        has_url: value.url.is_some(),
        url: value.url.as_deref().map_or(NO_BYTES, bytes),
    }
}

/// The header, footer and result of any tool-call body.
struct ToolCallView<'a> {
    header: &'a ToolCallHeader,
    footer: &'a ToolCallFooter,
    result: Option<&'a [u8]>,
    lines: Option<&'a [StyledLine]>,
}

fn tool_call(body: &MessageBody) -> Option<ToolCallView<'_>> {
    match body {
        MessageBody::ToolCall(call)
        | MessageBody::ToolCallWithRetainedOutput { call, .. }
        | MessageBody::ToolCallWithFolderRecovery { call, .. }
        | MessageBody::ToolCallWithSource { call, .. } => Some(ToolCallView {
            header: &call.header,
            footer: &call.footer,
            result: Some(&call.result),
            lines: None,
        }),
        MessageBody::StyledToolCall(call)
        | MessageBody::StyledToolCallWithRetainedOutput { call, .. }
        | MessageBody::StyledToolCallWithSource { call, .. } => Some(ToolCallView {
            header: &call.header,
            footer: &call.footer,
            result: None,
            lines: Some(&call.lines),
        }),
        _ => None,
    }
}

fn styled_lines(body: &MessageBody) -> Option<&[StyledLine]> {
    match body {
        MessageBody::StyledAssistant { lines } => Some(lines),
        _ => tool_call(body)?.lines,
    }
}

fn approval(body: &MessageBody) -> Option<&ApprovalCard> {
    match body {
        MessageBody::ApprovalToolCall(card) => Some(card),
        _ => None,
    }
}

fn markdown_blocks(body: &MessageBody) -> Option<&[MarkdownBlock]> {
    match body {
        MessageBody::AssistantMarkdown { blocks } => Some(blocks),
        _ => None,
    }
}

fn markdown_lines(block: &MarkdownBlock) -> &[StyledLine] {
    match &block.content {
        MarkdownContent::Paragraph { lines }
        | MarkdownContent::Heading { lines, .. }
        | MarkdownContent::ListItem { lines, .. }
        | MarkdownContent::Blockquote { lines }
        | MarkdownContent::CodeBlock { lines, .. } => lines,
        MarkdownContent::Rule | MarkdownContent::Spacer { .. } | MarkdownContent::Table { .. } => {
            &[]
        }
    }
}

fn table_cell(
    block: &MarkdownBlock,
    is_header: bool,
    row: usize,
    column: usize,
) -> Option<&StyledLine> {
    let MarkdownContent::Table { header, rows, .. } = &block.content else {
        return None;
    };
    if is_header {
        if row == 0 { header.get(column) } else { None }
    } else {
        rows.get(row)?.get(column)
    }
}

/// Writes the transcript `transcript` names (`MINGA_TRANSCRIPT_MAIN` or `MINGA_TRANSCRIPT_PEEK`). Returns false for a NULL snapshot or `out`, an unknown `transcript`, or the peek's while no peek is open.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_transcript(
    snapshot: *const MingaConversationSnapshot,
    transcript: u8,
    out: *mut MingaTranscript,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: forwarded from the caller.
        let Some(held) = (unsafe { held(snapshot, transcript) }) else {
            return false;
        };
        if out.is_null() {
            return false;
        }
        // SAFETY: `out` was checked non-null and the caller guarantees it is writable.
        unsafe {
            out.write(MingaTranscript {
                seeded: held.seeded(),
                epoch: held.epoch(),
                truncated: held.truncated(),
                message_count: held.messages().len(),
            });
        }
        true
    }))
    .unwrap_or(false)
}

/// The details a `gui_agent_transcript_details` (0xB9) gave one message: `has_diff` with the exact line counts (the wire flag 1; any other value is no counts), the file an edit approval names, the Unix-millisecond start of a running tool (0 for none), the Stop key, the BEAM-formatted local time, the reply footer: `footer_kind` as sent (0 none, 1 waiting, 2 changed; any other kind is held and names no footer) with its label and duration, the entry's Unix-millisecond wall-clock timestamp (0 when absent), and the authoritative 1-based user turn number (`0` for non-user entries or when unset). The texts are held as sent and may not be UTF-8; empty means absent.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaTranscriptDetails {
    pub has_diff: bool,
    pub lines_added: u32,
    pub lines_removed: u32,
    pub edit_filename: MingaBytes,
    pub started_at_unix_ms: u64,
    pub stop_key: MingaBytes,
    pub timestamp: MingaBytes,
    pub footer_kind: u8,
    pub footer_label: MingaBytes,
    pub footer_duration: MingaBytes,
    pub occurred_at_unix_ms: u64,
    pub turn_number: u32,
}

impl Default for MingaTranscriptDetails {
    fn default() -> Self {
        Self {
            has_diff: false,
            lines_added: 0,
            lines_removed: 0,
            edit_filename: NO_BYTES,
            started_at_unix_ms: 0,
            stop_key: NO_BYTES,
            timestamp: NO_BYTES,
            footer_kind: 0,
            footer_label: NO_BYTES,
            footer_duration: NO_BYTES,
            occurred_at_unix_ms: 0,
            turn_number: 0,
        }
    }
}

/// Writes the details of message `index` of the transcript `transcript` names. Returns false when there is no such message, it has no details, or `snapshot` or `out` is NULL. A message's details belong to the update that sent it, so a message's identity also names its details: a message a later frame sent again is a new one.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_message_details(
    snapshot: *const MingaConversationSnapshot,
    transcript: u8,
    index: usize,
    out: *mut MingaTranscriptDetails,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: forwarded from the caller.
        let Some(details) = (unsafe { held(snapshot, transcript) })
            .and_then(|held| held.details().get(index))
            .and_then(Option::as_ref)
        else {
            return false;
        };
        if out.is_null() {
            return false;
        }
        // SAFETY: `out` was checked non-null and the caller guarantees it is writable.
        unsafe {
            out.write(MingaTranscriptDetails {
                has_diff: details.has_diff == 1,
                lines_added: details.lines_added,
                lines_removed: details.lines_removed,
                edit_filename: bytes(&details.edit_filename),
                started_at_unix_ms: details.started_at_unix_ms,
                stop_key: bytes(&details.stop_key),
                timestamp: bytes(&details.timestamp),
                footer_kind: details.footer_kind,
                footer_label: bytes(&details.footer_label),
                footer_duration: bytes(&details.footer_duration),
                occurred_at_unix_ms: details.occurred_at_unix_ms,
                turn_number: details.turn_number,
            });
        }
        true
    }))
    .unwrap_or(false)
}

/// Returns message `index` of the transcript `transcript` names, borrowed from `snapshot` until it is freed, or NULL when there is no such message. The pointer is the message's identity: another snapshot returns the same pointer exactly when it shares the message.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_message(
    snapshot: *const MingaConversationSnapshot,
    transcript: u8,
    index: usize,
) -> *const MingaTranscriptMessage {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: forwarded from the caller.
        unsafe { held(snapshot, transcript) }
            .and_then(|held| held.messages().get(index))
            .map_or(ptr::null(), identity)
    }))
    .unwrap_or(ptr::null())
}

/// Writes up to `capacity` message pointers of the transcript `transcript` names, starting at message `start`, into `out`, and returns how many it wrote (0 past the end or for a missing transcript). Reads a run of messages in one call, as `minga_conversation_snapshot_message` would one by one.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must have room for `capacity` pointers, or be NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_messages(
    snapshot: *const MingaConversationSnapshot,
    transcript: u8,
    start: usize,
    out: *mut *const MingaTranscriptMessage,
    capacity: usize,
) -> usize {
    catch_unwind(AssertUnwindSafe(|| {
        if out.is_null() || capacity == 0 {
            return 0;
        }
        // SAFETY: forwarded from the caller.
        let Some(held) = (unsafe { held(snapshot, transcript) }) else {
            return 0;
        };
        let messages = held.messages();
        if start >= messages.len() {
            return 0;
        }
        let mut written = 0;
        for message in messages.focus().narrow(start..).into_iter().take(capacity) {
            // SAFETY: `written < capacity`, and the caller guarantees `out` has room for `capacity` pointers.
            unsafe { out.add(written).write(identity(message)) };
            written += 1;
        }
        written
    }))
    .unwrap_or(0)
}

/// Whether both snapshots hold the very transcript `transcript` names, so no frame between them changed it: the same seeded flag, epoch, truncation and shared message sequence, or both without an open peek. Constant time (a sequence `imbl` keeps inline, at most 64 messages, is compared message by message). A NULL `previous` stands for a fresh session's conversation (an unseeded, empty main transcript and no peek). A false answer may still name equal transcripts; `minga_conversation_snapshot_transcript_overlap` says what they share.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_same_transcript(
    snapshot: *const MingaConversationSnapshot,
    previous: *const MingaConversationSnapshot,
    transcript: u8,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees live snapshots or NULL.
        if unsafe { snapshot_conversation(snapshot) }.is_none() {
            return false;
        }
        let fresh = HeldTranscript::default();
        // SAFETY: as above.
        let current = unsafe { held(snapshot, transcript) };
        // SAFETY: as above.
        let before = if previous.is_null() {
            (transcript == MINGA_TRANSCRIPT_MAIN).then_some(&fresh)
        } else {
            unsafe { held(previous, transcript) }
        };
        match (current, before) {
            (None, None) => transcript == MINGA_TRANSCRIPT_PEEK,
            (Some(current), Some(before)) => {
                current.seeded() == before.seeded()
                    && current.epoch() == before.epoch()
                    && current.truncated() == before.truncated()
                    && same_messages(current, before)
            }
            _ => false,
        }
    }))
    .unwrap_or(false)
}

/// Up to this many messages are compared one by one; `imbl` keeps so few messages inline, without a shared allocation `ptr_eq` could compare.
const COMPARED_ONE_BY_ONE: usize = 64;

/// Whether both hold the very shared message sequence: the same tree (`ptr_eq`, constant time), or, for a short sequence `imbl` may keep inline, the same messages one by one.
fn same_messages(current: &HeldTranscript, before: &HeldTranscript) -> bool {
    let (current, before) = (current.messages(), before.messages());
    if current.ptr_eq(before) {
        return true;
    }
    current.len() == before.len()
        && current.len() <= COMPARED_ONE_BY_ONE
        && current
            .iter()
            .zip(before.iter())
            .all(|(a, b)| Arc::ptr_eq(a, b))
}

/// Writes which run of `previous`'s messages the transcript `transcript` names in `snapshot` still starts with: `previous`'s messages `trim_front ..< trim_front + kept` are `snapshot`'s first `kept` messages, the very same shared messages, and none of `previous`'s other messages is among them. Every message of `snapshot` past `kept` is one the shell has not seen in `previous` at that place. A transcript with no messages, a missing one, or a NULL `previous` keeps nothing (0, 0). Each kept message is compared, so the answer holds whatever the frames between did; the cost is one pointer comparison per message up to the end of the run.
///
/// # Safety
/// Both must be live snapshots or NULL; the outputs must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_transcript_overlap(
    snapshot: *const MingaConversationSnapshot,
    previous: *const MingaConversationSnapshot,
    transcript: u8,
    out_trim_front: *mut usize,
    out_kept: *mut usize,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if out_trim_front.is_null() || out_kept.is_null() {
            return false;
        }
        // SAFETY: the caller guarantees live snapshots or NULL.
        if unsafe { snapshot_conversation(snapshot) }.is_none() {
            return false;
        }
        // SAFETY: as above.
        let current = unsafe { held(snapshot, transcript) };
        // SAFETY: as above.
        let before = unsafe { held(previous, transcript) };
        let (trim_front, kept) = match (current, before) {
            (Some(current), Some(before)) => overlap(current, before),
            _ => (0, 0),
        };
        // SAFETY: both were checked non-null and the caller guarantees they are writable.
        unsafe {
            out_trim_front.write(trim_front);
            out_kept.write(kept);
        }
        true
    }))
    .unwrap_or(false)
}

/// Where `current`'s first message sits in `before` (searched from the front, as the BEAM trims only the front) and how many messages from there both share, compared one by one.
fn overlap(current: &HeldTranscript, before: &HeldTranscript) -> (usize, usize) {
    let (current, before) = (current.messages(), before.messages());
    let Some(first) = current.front() else {
        return (0, 0);
    };
    let Some(trim_front) = before.iter().position(|m| Arc::ptr_eq(m, first)) else {
        return (0, 0);
    };
    let kept = current
        .iter()
        .zip(before.focus().narrow(trim_front..))
        .take_while(|(a, b)| Arc::ptr_eq(a, b))
        .count();
    (trim_front, kept)
}

/// Writes the open peek's child token, the opaque key that names which subagent the child transcript belongs to. Returns false while no peek is open.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_peek_token(
    snapshot: *const MingaConversationSnapshot,
    out: *mut MingaBytes,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: forwarded from the caller.
        let Some(peek) = unsafe { snapshot_conversation(snapshot) }.and_then(|c| c.peek()) else {
            return false;
        };
        if out.is_null() {
            return false;
        }
        // SAFETY: `out` was checked non-null and the caller guarantees it is writable.
        unsafe { out.write(bytes(peek.token())) };
        true
    }))
    .unwrap_or(false)
}

/// Writes `message`'s id, body type byte and child counts.
///
/// # Safety
/// `message` must come from `minga_conversation_snapshot_message` of a live snapshot, or be NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_transcript_message_header(
    message: *const MingaTranscriptMessage,
    out: *mut MingaTranscriptMessageHeader,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_message(message, out, |m| {
            Some(MingaTranscriptMessageHeader {
                id: m.id,
                kind: m.body.type_byte(),
                line_count: match &m.body {
                    MessageBody::StyledAssistant { lines } => lines.len(),
                    _ => 0,
                },
                block_count: markdown_blocks(&m.body).map_or(0, <[_]>::len),
            })
        })
    }
}

/// Writes the text of a user, assistant, thinking, system or sent-now message. Returns false for any other kind.
///
/// # Safety
/// As `minga_transcript_message_header`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_transcript_message_text(
    message: *const MingaTranscriptMessage,
    out: *mut MingaTranscriptText,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_message(message, out, |m| {
            let plain = |text: &[u8]| MingaTranscriptText {
                text: bytes(text),
                ..MingaTranscriptText::default()
            };
            match &m.body {
                MessageBody::User { text }
                | MessageBody::Assistant { text }
                | MessageBody::UserSentNow { text } => Some(plain(text)),
                MessageBody::Thinking {
                    collapsed,
                    text,
                    duration_ms,
                } => Some(MingaTranscriptText {
                    collapsed: *collapsed,
                    duration_ms: *duration_ms,
                    ..plain(text)
                }),
                MessageBody::System { level, text } => Some(MingaTranscriptText {
                    system_level: level.to_wire(),
                    ..plain(text)
                }),
                _ => None,
            }
        })
    }
}

/// Writes a usage message's counts. Returns false for any other kind.
///
/// # Safety
/// As `minga_transcript_message_header`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_transcript_message_usage(
    message: *const MingaTranscriptMessage,
    out: *mut MingaTranscriptUsage,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_message(message, out, |m| match &m.body {
            MessageBody::Usage(usage) => Some(MingaTranscriptUsage {
                input: usage.input,
                output: usage.output,
                cache_read: usage.cache_read,
                cache_write: usage.cache_write,
                cost_micros: usage.cost_micros,
            }),
            _ => None,
        })
    }
}

/// Writes a tool call, plain or styled, with the offers its body type carries. Returns false for any other kind.
///
/// # Safety
/// As `minga_transcript_message_header`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_transcript_message_tool_call(
    message: *const MingaTranscriptMessage,
    out: *mut MingaTranscriptToolCall,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_message(message, out, |m| {
            let view = tool_call(&m.body)?;
            let mut call = MingaTranscriptToolCall {
                styled: view.lines.is_some(),
                status: view.header.status.to_wire(),
                error: view.header.error,
                collapsed: view.header.collapsed,
                duration_ms: view.header.duration_ms,
                name: bytes(&view.header.name),
                summary: bytes(&view.header.summary),
                state: view.header.state,
                step: bytes(&view.header.step),
                result: view.result.map_or(NO_BYTES, bytes),
                result_line_count: view.lines.map_or(0, <[_]>::len),
                auto_approved: view.footer.auto_approved.to_wire(),
                preview_kind: view.footer.preview_kind.to_wire(),
                preview_line_count: view.footer.preview_lines.len(),
                ..MingaTranscriptToolCall::default()
            };
            match &m.body {
                MessageBody::ToolCallWithRetainedOutput {
                    retained_output_offer,
                    ..
                }
                | MessageBody::StyledToolCallWithRetainedOutput {
                    retained_output_offer,
                    ..
                } => {
                    call.has_retained_output = true;
                    call.retained_output_offer = offer(retained_output_offer);
                }
                MessageBody::ToolCallWithFolderRecovery {
                    folder_recovery_offer,
                    action_label,
                    key_hint,
                    ..
                } => {
                    call.has_folder_recovery = true;
                    call.folder_recovery_offer = offer(folder_recovery_offer);
                    call.folder_recovery_label = bytes(action_label);
                    call.folder_recovery_key_hint = bytes(key_hint);
                }
                MessageBody::ToolCallWithSource { source, .. }
                | MessageBody::StyledToolCallWithSource { source, .. } => {
                    call.has_source = true;
                    call.source_offer = offer(&source.offer);
                    call.source_label = bytes(&source.label);
                    if let Some(retained) = &source.retained_output_offer {
                        call.has_retained_output = true;
                        call.retained_output_offer = offer(retained);
                    }
                }
                _ => {}
            }
            Some(call)
        })
    }
}

/// Writes preview line `index` of a tool call or an approval card. Returns false when there is no such line.
///
/// # Safety
/// As `minga_transcript_message_header`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_transcript_message_preview_line(
    message: *const MingaTranscriptMessage,
    index: usize,
    out: *mut MingaBytes,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_message(message, out, |m| {
            let lines = match approval(&m.body) {
                Some(card) => &card.preview_lines,
                None => &tool_call(&m.body)?.footer.preview_lines,
            };
            lines.get(index).map(|line| bytes(line))
        })
    }
}

/// Writes how many runs styled line `line` has: a styled assistant's line, or a styled tool call's result line. Returns false when there is no such line.
///
/// # Safety
/// As `minga_transcript_message_header`; `out_run_count` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_transcript_message_styled_line(
    message: *const MingaTranscriptMessage,
    line: usize,
    out_run_count: *mut usize,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_message(message, out_run_count, |m| {
            Some(styled_lines(&m.body)?.get(line)?.runs.len())
        })
    }
}

/// Writes run `run` of styled line `line`. Returns false when there is no such run.
///
/// # Safety
/// As `minga_transcript_message_header`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_transcript_message_styled_run(
    message: *const MingaTranscriptMessage,
    line: usize,
    run_index: usize,
    out: *mut MingaTranscriptRun,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_message(message, out, |m| {
            Some(run(styled_lines(&m.body)?
                .get(line)?
                .runs
                .get(run_index)?))
        })
    }
}

/// Writes an approval card. Returns false for any other kind.
///
/// # Safety
/// As `minga_transcript_message_header`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_transcript_message_approval(
    message: *const MingaTranscriptMessage,
    out: *mut MingaTranscriptApproval,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_message(message, out, |m| {
            let card = approval(&m.body)?;
            Some(MingaTranscriptApproval {
                status: card.status,
                name: bytes(&card.name),
                summary: bytes(&card.summary),
                tool_call_id: bytes(&card.tool_call_id),
                session_id: bytes(&card.session_id),
                request_id: bytes(&card.request_id),
                preview_kind: card.preview_kind.to_wire(),
                preview_line_count: card.preview_lines.len(),
                access_line_count: card.access_lines.len(),
                rule_text: bytes(&card.rule_text),
                action_count: card.actions.len(),
                key_hint_keys: bytes(&card.key_hint_keys),
                key_hint_action: bytes(&card.key_hint_action),
            })
        })
    }
}

/// Writes access line `index` of an approval card. Returns false when there is no such line.
///
/// # Safety
/// As `minga_transcript_message_header`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_transcript_message_approval_access_line(
    message: *const MingaTranscriptMessage,
    index: usize,
    out: *mut MingaBytes,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_message(message, out, |m| {
            approval(&m.body)?
                .access_lines
                .get(index)
                .map(|line| bytes(line))
        })
    }
}

/// Writes action `index` of an approval card. Returns false when there is no such action.
///
/// # Safety
/// As `minga_transcript_message_header`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_transcript_message_approval_action(
    message: *const MingaTranscriptMessage,
    index: usize,
    out: *mut MingaTranscriptApprovalAction,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_message(message, out, |m| {
            let action = approval(&m.body)?.actions.get(index)?;
            Some(MingaTranscriptApprovalAction {
                key: bytes(&action.key),
                decision: action.decision.to_wire(),
                label: bytes(&action.label),
            })
        })
    }
}

/// Writes markdown block `block` of an assistant markdown message. Returns false when there is no such block.
///
/// # Safety
/// As `minga_transcript_message_header`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_transcript_message_markdown_block(
    message: *const MingaTranscriptMessage,
    block: usize,
    out: *mut MingaTranscriptMarkdownBlock,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_message(message, out, |m| {
            let block = markdown_blocks(&m.body)?.get(block)?;
            let mut out = MingaTranscriptMarkdownBlock {
                block_id: block.block_id,
                kind: block.content.kind_byte(),
                flags: block.flags,
                line_count: markdown_lines(block).len(),
                ..MingaTranscriptMarkdownBlock::default()
            };
            match &block.content {
                MarkdownContent::Heading { level, .. } => out.level = *level,
                MarkdownContent::ListItem {
                    indent,
                    ordered,
                    ordinal,
                    ..
                } => {
                    out.indent = *indent;
                    out.ordered = *ordered;
                    out.ordinal = *ordinal;
                }
                MarkdownContent::Spacer { height } => out.height = *height,
                MarkdownContent::CodeBlock {
                    language,
                    label,
                    target_path,
                    capability_flags,
                    ..
                } => {
                    out.language = bytes(language);
                    out.label = bytes(label);
                    out.target_path = bytes(target_path);
                    out.capability_flags = *capability_flags;
                }
                MarkdownContent::Table {
                    alignments, rows, ..
                } => {
                    out.table_column_count = alignments.len();
                    out.table_row_count = rows.len();
                }
                MarkdownContent::Paragraph { .. }
                | MarkdownContent::Blockquote { .. }
                | MarkdownContent::Rule => {}
            }
            Some(out)
        })
    }
}

/// Writes how many runs line `line` of markdown block `block` has. Returns false when there is no such line.
///
/// # Safety
/// As `minga_transcript_message_header`; `out_run_count` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_transcript_message_markdown_line(
    message: *const MingaTranscriptMessage,
    block: usize,
    line: usize,
    out_run_count: *mut usize,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_message(message, out_run_count, |m| {
            let block = markdown_blocks(&m.body)?.get(block)?;
            Some(markdown_lines(block).get(line)?.runs.len())
        })
    }
}

/// Writes run `run` of line `line` of markdown block `block`. Returns false when there is no such run.
///
/// # Safety
/// As `minga_transcript_message_header`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_transcript_message_markdown_run(
    message: *const MingaTranscriptMessage,
    block: usize,
    line: usize,
    run_index: usize,
    out: *mut MingaTranscriptRun,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_message(message, out, |m| {
            let block = markdown_blocks(&m.body)?.get(block)?;
            Some(run(markdown_lines(block).get(line)?.runs.get(run_index)?))
        })
    }
}

/// Writes the alignment byte (0 none, 1 left, 2 center, 3 right) for column `column` of markdown table block `block`. Returns false when there is no such table or column.
///
/// # Safety
/// As `minga_transcript_message_header`; `out_alignment` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_transcript_message_markdown_table_alignment(
    message: *const MingaTranscriptMessage,
    block: usize,
    column: usize,
    out_alignment: *mut u8,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_message(message, out_alignment, |m| {
            let block = markdown_blocks(&m.body)?.get(block)?;
            let MarkdownContent::Table { alignments, .. } = &block.content else {
                return None;
            };
            Some(alignments.get(column)?.to_wire())
        })
    }
}

/// Writes how many runs cell `(is_header, row, column)` of markdown table block `block` has. For header cells `is_header` is true and `row` must be 0. Returns false when there is no such table or cell.
///
/// # Safety
/// As `minga_transcript_message_header`; `out_run_count` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_transcript_message_markdown_table_cell(
    message: *const MingaTranscriptMessage,
    block: usize,
    is_header: bool,
    row: usize,
    column: usize,
    out_run_count: *mut usize,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_message(message, out_run_count, |m| {
            let block = markdown_blocks(&m.body)?.get(block)?;
            Some(table_cell(block, is_header, row, column)?.runs.len())
        })
    }
}

/// Writes run `run_index` of cell `(is_header, row, column)` of markdown table block `block`. Returns false when there is no such table, cell, or run.
///
/// # Safety
/// As `minga_transcript_message_header`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_transcript_message_markdown_table_cell_run(
    message: *const MingaTranscriptMessage,
    block: usize,
    is_header: bool,
    row: usize,
    column: usize,
    run_index: usize,
    out: *mut MingaTranscriptRun,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_message(message, out, |m| {
            let block = markdown_blocks(&m.body)?.get(block)?;
            Some(run(table_cell(block, is_header, row, column)?
                .runs
                .get(run_index)?))
        })
    }
}
