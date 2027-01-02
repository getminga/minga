//! The agent conversation one published frame left, as a [`MingaConversationSnapshot`]: a clone of the committed `minga_model::Conversation`, taken at the same settlement as the chrome snapshot, so the shell never reads chat and chrome from different frames.
//!
//! Cloning a `Conversation` costs the same whatever it holds: it shares the `Arc<Chat>`, the `imbl::Vector` of transcript messages and the peek token with the committed model, so later frames replace the session's conversation and never this one.
//!
//! The chat (`gui_agent_chat`, 0x78) has a header accessor that writes its scalars, strings and child counts, accessors for its optional parts (completion, question card, stop, continue and queue targets, lifecycle, context usage) that return false when the chat holds none, indexed child accessors for its lists, and [`minga_conversation_snapshot_same_chat`], which says whether two snapshots hold the very chat one frame sent (pointer identity of the shared `Chat`), so the shell applies each chat once. Every byte pointer borrows from the snapshot and stays valid until `minga_conversation_snapshot_free`. The chat's strings are held as sent (`minga_model::conversation::Chat`): the ones macOS requires to be UTF-8 refuse their frame otherwise, and the rest (the model, prompt, thinking level, completion, title, context usage, pending model change, thinking options, model pill and stop key hint) may not be UTF-8, so the shell reads display text with U+FFFD and identities as empty.
//!
//! The transcript and the subagent peek's transcript live in the same snapshot; their accessors are in `super::transcript`.

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;

use minga_model::Conversation;
use minga_model::conversation::Chat;

use super::overlays::{NO_BYTES, bytes};
use super::{MingaBytes, MingaCoreHandle};

/// The agent conversation one published frame left (`MingaCore::conversation_snapshot`). It never changes. Every pointer an accessor returns borrows from it and stays valid until `minga_conversation_snapshot_free`.
pub struct MingaConversationSnapshot(pub(crate) Conversation);

/// The committed chat. `visible` false is a hidden chat, every other field then at its default. `status` is the agent status byte and `prompt_vim_mode` the mode byte, both as sent. `pane_label` is 0 when the chat sent no pane label, 1 unfocused, 2 focused. Its composer hints and thinking options are read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaAgentChat {
    pub visible: bool,
    pub status: u8,
    pub model: MingaBytes,
    pub thinking_level: MingaBytes,
    pub prompt: MingaBytes,
    pub prompt_line_count: u8,
    pub prompt_cursor_line: u16,
    pub prompt_cursor_col: u16,
    pub prompt_vim_mode: u8,
    pub prompt_visible_rows: u8,
    pub input_focused: bool,
    pub draft_attachment_count: u8,
    pub draft_attachment_offer: u64,
    pub prompt_presentation: u64,
    pub composer_hint_count: usize,
    pub title: MingaBytes,
    pub pending_model_change: MingaBytes,
    pub thinking_option_count: usize,
    pub pane_label: u8,
    pub model_pill: MingaBytes,
    /// The Stop shortcut the current keyboard scope advertises, as sent; empty for none (section 0x1A).
    pub stop_key_hint: MingaBytes,
    /// The live conversation split's clock anchor in Unix milliseconds; zero for none (section 0x19).
    pub session_started_at_unix_ms: u64,
    /// The active Review shortcut, as sent; empty for none (section 0x19).
    pub reply_review_key: MingaBytes,
    /// Stable entry id holding transcript keyboard focus; 0 for none (section 0x1B).
    pub focused_entry_id: u32,
    /// Focused fenced code block index (-1 for whole entry or activity rail; section 0x1B).
    pub focused_block_index: i32,
    /// Entry id of the activity rail targeted by the one-shot toggle signal; 0 for none (section 0x1B).
    pub rail_toggle_entry_id: u32,
    /// Monotonic generation of the one-shot activity rail toggle signal; 0 for none (section 0x1B).
    pub rail_toggle_gen: u32,
    /// One-shot transcript scroll command (0 none, 1 page_down, 2 page_up, 3 bottom, 4 top; section 0x1B).
    pub scroll_cmd: u8,
    /// Monotonic generation of the one-shot transcript scroll command; 0 for none (section 0x1B).
    pub scroll_gen: u32,
    /// Whether an in-flight stop request for the displayed turn is awaiting settlement (section 0x1E).
    pub stopping: bool,
    /// Number of retained draft text-snapshot items (section 0x20), read by index.
    pub draft_attachment_item_count: usize,
}

impl Default for MingaAgentChat {
    fn default() -> Self {
        Self {
            visible: false,
            status: 0,
            model: NO_BYTES,
            thinking_level: NO_BYTES,
            prompt: NO_BYTES,
            prompt_line_count: 0,
            prompt_cursor_line: 0,
            prompt_cursor_col: 0,
            prompt_vim_mode: 0,
            prompt_visible_rows: 0,
            input_focused: false,
            draft_attachment_count: 0,
            draft_attachment_offer: 0,
            prompt_presentation: 0,
            composer_hint_count: 0,
            title: NO_BYTES,
            pending_model_change: NO_BYTES,
            thinking_option_count: 0,
            pane_label: 0,
            model_pill: NO_BYTES,
            stop_key_hint: NO_BYTES,
            session_started_at_unix_ms: 0,
            reply_review_key: NO_BYTES,
            focused_entry_id: 0,
            focused_block_index: -1,
            rail_toggle_entry_id: 0,
            rail_toggle_gen: 0,
            scroll_cmd: 0,
            scroll_gen: 0,
            stopping: false,
            draft_attachment_item_count: 0,
        }
    }
}

/// The prompt's completion popup. `kind` is the wire byte (0 an `@` mention, 1 a slash command). Its candidates are read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaAgentChatCompletion {
    pub kind: u8,
    pub selected: u8,
    pub anchor_line: u16,
    pub anchor_col: u16,
    pub candidate_count: usize,
    pub note: MingaBytes,
}

/// One completion row. `matches` borrows `match_count` grapheme indices of `name`.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaAgentChatCompletionCandidate {
    pub name: MingaBytes,
    pub detail: MingaBytes,
    pub id: MingaBytes,
    pub tag: MingaBytes,
    pub group: MingaBytes,
    pub matches: *const u16,
    pub match_count: usize,
}

impl Default for MingaAgentChatCompletionCandidate {
    fn default() -> Self {
        Self {
            name: NO_BYTES,
            detail: NO_BYTES,
            id: NO_BYTES,
            tag: NO_BYTES,
            group: NO_BYTES,
            matches: ptr::null(),
            match_count: 0,
        }
    }
}

/// The pending question card. Its steps and options are read by index.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaAgentQuestion {
    pub offer: u64,
    pub focused: bool,
    pub step: u8,
    pub step_count: usize,
    pub prompt: MingaBytes,
    pub multi_select: bool,
    pub option_count: usize,
    pub highlight: u8,
    pub typed: MingaBytes,
    pub editing: bool,
    pub cursor: u16,
    pub submit_label: MingaBytes,
    pub queue_note: MingaBytes,
}

/// One step of a question card.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaAgentQuestionStep {
    pub header: MingaBytes,
    pub answered: bool,
}

/// One option of a question card.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaAgentQuestionOption {
    pub label: MingaBytes,
    pub description: MingaBytes,
    pub recommended: bool,
    pub checked: bool,
}

/// The turn a Stop, Continue or queue control names. `sequence` is the queue position, 0 for Stop and Continue.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaAgentTurnTarget {
    pub session_id: MingaBytes,
    pub request_id: MingaBytes,
    pub sequence: u64,
}

/// What the chat shows instead of a live conversation. `kind` is the wire byte (1 starting, 2 failed, 3 unavailable) and `remedy` the wire byte (0 none, 1 retry, 2 set up a provider).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaAgentChatLifecycle {
    pub kind: u8,
    pub reason: MingaBytes,
    pub remedy: u8,
    pub action_label: MingaBytes,
    pub key_hint: MingaBytes,
    pub headline: MingaBytes,
    pub note: MingaBytes,
}

/// Two strings the BEAM authored: a composer hint (`first` the keys, `second` the action), a thinking option (`first` the level, `second` the label) or the context usage (`first` the label, `second` the detail).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MingaAgentChatPair {
    pub first: MingaBytes,
    pub second: MingaBytes,
}

/// Persistent working-folder and remote-host attribution for the open chat's composer badge (section 0x1C).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaAgentWorkingFolder {
    pub kind: u8,
    pub label: MingaBytes,
    pub path: MingaBytes,
    pub detail: MingaBytes,
    pub can_move: bool,
    pub remote_host: MingaBytes,
    pub remote_status: u8,
}

impl Default for MingaAgentWorkingFolder {
    fn default() -> Self {
        Self {
            kind: 0,
            label: NO_BYTES,
            path: NO_BYTES,
            detail: NO_BYTES,
            can_move: false,
            remote_host: NO_BYTES,
            remote_status: 0,
        }
    }
}

/// Optional inline recovery action attached to a `gui_agent_transcript` error row (section 0x1D).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaAgentSendErrorRecovery {
    pub message_id: u32,
    pub offer: u64,
    pub kind: u8,
    pub action_label: MingaBytes,
    pub pending: bool,
}

impl Default for MingaAgentSendErrorRecovery {
    fn default() -> Self {
        Self {
            message_id: 0,
            offer: 0,
            kind: 0,
            action_label: NO_BYTES,
            pending: false,
        }
    }
}

/// One retained draft text-snapshot item shown as a chip with filename and Remove action (section 0x20).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaDraftAttachmentItem {
    pub row_id: u64,
    pub kind: u8,
    pub label: MingaBytes,
    pub byte_size: u32,
}

impl Default for MingaDraftAttachmentItem {
    fn default() -> Self {
        Self {
            row_id: 0,
            kind: 0,
            label: NO_BYTES,
            byte_size: 0,
        }
    }
}

/// Secret-free active model route, credential profile, capabilities, context pressure, and session details key hint (section 0x1F).
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct MingaAgentModelRouting {
    pub route_label: MingaBytes,
    pub credential_profile: MingaBytes,
    pub capabilities_label: MingaBytes,
    pub context_pressure_percent: u8,
    pub context_pressure_high: bool,
    pub session_details_hint: MingaBytes,
}

impl Default for MingaAgentModelRouting {
    fn default() -> Self {
        Self {
            route_label: NO_BYTES,
            credential_profile: NO_BYTES,
            capabilities_label: NO_BYTES,
            context_pressure_percent: 255,
            context_pressure_high: false,
            session_details_hint: NO_BYTES,
        }
    }
}

/// Borrows the conversation behind a snapshot pointer, or `None` for NULL.
///
/// # Safety
/// `snapshot`, when non-null, must come from `minga_core_conversation_snapshot` and not yet be freed.
pub(super) unsafe fn snapshot_conversation<'a>(
    snapshot: *const MingaConversationSnapshot,
) -> Option<&'a Conversation> {
    // SAFETY: the caller guarantees a live snapshot or NULL.
    unsafe { snapshot.as_ref() }.map(|s| &s.0)
}

/// Reads `snapshot`'s chat through `read` and writes the result to `out`, behind the FFI panic guard. Returns whether it wrote.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
unsafe fn read_chat<T>(
    snapshot: *const MingaConversationSnapshot,
    out: *mut T,
    read: impl FnOnce(&Chat) -> Option<T>,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if out.is_null() {
            return false;
        }
        // SAFETY: the caller guarantees a live snapshot or NULL.
        let Some(value) = unsafe { snapshot_conversation(snapshot) }.and_then(|c| read(c.chat()))
        else {
            return false;
        };
        // SAFETY: `out` was checked non-null and the caller guarantees it is writable.
        unsafe { out.write(value) };
        true
    }))
    .unwrap_or(false)
}

/// Returns the conversation the session's last published frame left, as a new snapshot the caller owns and frees with `minga_conversation_snapshot_free`. NULL when `handle` is NULL. Take it with `minga_core_chrome_snapshot`, at the same settlement, so both describe the same frame.
///
/// # Safety
/// If `handle` is non-null, it must be a valid handle from `minga_core_new`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_core_conversation_snapshot(
    handle: *const MingaCoreHandle,
) -> *mut MingaConversationSnapshot {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: `handle` is non-null and shared for the duration of this call.
        let core = &unsafe { &*handle }.0;
        Box::into_raw(Box::new(MingaConversationSnapshot(
            core.conversation_snapshot(),
        )))
    }))
    .unwrap_or(ptr::null_mut())
}

/// Frees a snapshot. Safe with NULL.
///
/// # Safety
/// If `snapshot` is non-null, it must come from `minga_core_conversation_snapshot` and not yet be freed. No pointer borrowed from it may be used afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_free(
    snapshot: *mut MingaConversationSnapshot,
) {
    if snapshot.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: allocated by `Box::into_raw` in `minga_core_conversation_snapshot` and non-null.
        drop(unsafe { Box::from_raw(snapshot) });
    }));
}

/// Writes the committed chat, hidden or not. Returns false only for a NULL snapshot or `out`.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_chat(
    snapshot: *const MingaConversationSnapshot,
    out: *mut MingaAgentChat,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_chat(snapshot, out, |chat| {
            Some(MingaAgentChat {
                visible: chat.visible,
                status: chat.status,
                model: bytes(&chat.model),
                thinking_level: bytes(&chat.thinking_level),
                prompt: bytes(&chat.prompt.prompt),
                prompt_line_count: chat.prompt.line_count,
                prompt_cursor_line: chat.prompt.cursor_line,
                prompt_cursor_col: chat.prompt.cursor_col,
                prompt_vim_mode: chat.prompt.vim_mode,
                prompt_visible_rows: chat.prompt.visible_rows,
                input_focused: chat.input_focused,
                draft_attachment_count: chat.draft_attachments.count,
                draft_attachment_offer: chat.draft_attachments.offer,
                prompt_presentation: chat.prompt_presentation,
                composer_hint_count: chat.composer_hints.len(),
                title: bytes(&chat.title),
                pending_model_change: bytes(&chat.pending_model_change),
                thinking_option_count: chat.thinking_options.len(),
                pane_label: match chat.pane_label {
                    None => 0,
                    Some(false) => 1,
                    Some(true) => 2,
                },
                model_pill: bytes(&chat.model_pill),
                stop_key_hint: bytes(&chat.stop_key_hint),
                session_started_at_unix_ms: chat.session_started_at_unix_ms,
                reply_review_key: bytes(&chat.reply_review_key),
                focused_entry_id: chat.focused_entry_id,
                focused_block_index: chat.focused_block_index,
                rail_toggle_entry_id: chat.rail_toggle_entry_id,
                rail_toggle_gen: chat.rail_toggle_gen,
                scroll_cmd: chat.scroll_cmd,
                scroll_gen: chat.scroll_gen,
                stopping: chat.stopping,
                draft_attachment_item_count: chat.draft_attachment_items.len(),
            })
        })
    }
}

/// Writes the prompt's completion popup. Returns false when the chat holds none.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_chat_completion(
    snapshot: *const MingaConversationSnapshot,
    out: *mut MingaAgentChatCompletion,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_chat(snapshot, out, |chat| {
            let list = chat.completion.as_ref()?;
            Some(MingaAgentChatCompletion {
                kind: list.kind.to_wire(),
                selected: list.selected,
                anchor_line: list.anchor_line,
                anchor_col: list.anchor_col,
                candidate_count: list.candidates.len(),
                note: bytes(&list.note),
            })
        })
    }
}

/// Writes completion candidate `index`. Returns false when there is no such candidate.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_chat_completion_candidate(
    snapshot: *const MingaConversationSnapshot,
    index: usize,
    out: *mut MingaAgentChatCompletionCandidate,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_chat(snapshot, out, |chat| {
            let candidate = chat.completion.as_ref()?.candidates.get(index)?;
            Some(MingaAgentChatCompletionCandidate {
                name: bytes(&candidate.name),
                detail: bytes(&candidate.detail),
                id: bytes(&candidate.id),
                tag: bytes(&candidate.tag),
                group: bytes(&candidate.group),
                matches: candidate.matches.as_ptr(),
                match_count: candidate.matches.len(),
            })
        })
    }
}

/// Writes the pending question card. Returns false when the chat holds none.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_chat_question(
    snapshot: *const MingaConversationSnapshot,
    out: *mut MingaAgentQuestion,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_chat(snapshot, out, |chat| {
            let card = chat.question.as_ref()?;
            Some(MingaAgentQuestion {
                offer: card.offer,
                focused: card.focused,
                step: card.step,
                step_count: card.steps.len(),
                prompt: bytes(&card.prompt),
                multi_select: card.multi_select,
                option_count: card.options.len(),
                highlight: card.highlight,
                typed: bytes(&card.typed),
                editing: card.editing,
                cursor: card.cursor,
                submit_label: bytes(&card.submit_label),
                queue_note: bytes(&card.queue_note),
            })
        })
    }
}

/// Writes question step `index`. Returns false when there is no such step.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_chat_question_step(
    snapshot: *const MingaConversationSnapshot,
    index: usize,
    out: *mut MingaAgentQuestionStep,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_chat(snapshot, out, |chat| {
            let step = chat.question.as_ref()?.steps.get(index)?;
            Some(MingaAgentQuestionStep {
                header: bytes(&step.header),
                answered: step.answered,
            })
        })
    }
}

/// Writes question option `index`. Returns false when there is no such option.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_chat_question_option(
    snapshot: *const MingaConversationSnapshot,
    index: usize,
    out: *mut MingaAgentQuestionOption,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_chat(snapshot, out, |chat| {
            let option = chat.question.as_ref()?.options.get(index)?;
            Some(MingaAgentQuestionOption {
                label: bytes(&option.label),
                description: bytes(&option.description),
                recommended: option.recommended,
                checked: option.checked,
            })
        })
    }
}

/// Writes the turn the Stop control stops. Returns false when the chat names none.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_chat_stop_target(
    snapshot: *const MingaConversationSnapshot,
    out: *mut MingaAgentTurnTarget,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_chat(snapshot, out, |chat| {
            let target = chat.stop_target.as_ref()?;
            Some(MingaAgentTurnTarget {
                session_id: bytes(&target.session_id),
                request_id: bytes(&target.request_id),
                sequence: 0,
            })
        })
    }
}

/// Writes the turn the Continue control continues. Returns false when the chat names none.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_chat_continue_target(
    snapshot: *const MingaConversationSnapshot,
    out: *mut MingaAgentTurnTarget,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_chat(snapshot, out, |chat| {
            let target = chat.continue_target.as_ref()?;
            Some(MingaAgentTurnTarget {
                session_id: bytes(&target.session_id),
                request_id: bytes(&target.request_id),
                sequence: 0,
            })
        })
    }
}

/// Writes the turn and position a queued message goes after. Returns false when the chat names none.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_chat_queue_target(
    snapshot: *const MingaConversationSnapshot,
    out: *mut MingaAgentTurnTarget,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_chat(snapshot, out, |chat| {
            let target = chat.queue_target.as_ref()?;
            Some(MingaAgentTurnTarget {
                session_id: bytes(&target.session_id),
                request_id: bytes(&target.request_id),
                sequence: target.sequence,
            })
        })
    }
}

/// Writes the lifecycle notice. Returns false during a live conversation.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_chat_lifecycle(
    snapshot: *const MingaConversationSnapshot,
    out: *mut MingaAgentChatLifecycle,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_chat(snapshot, out, |chat| {
            let lifecycle = chat.lifecycle.as_ref()?;
            Some(MingaAgentChatLifecycle {
                kind: lifecycle.kind.to_wire(),
                reason: bytes(&lifecycle.reason),
                remedy: lifecycle.remedy.to_wire(),
                action_label: bytes(&lifecycle.action_label),
                key_hint: bytes(&lifecycle.key_hint),
                headline: bytes(&lifecycle.headline),
                note: bytes(&lifecycle.note),
            })
        })
    }
}

/// Writes composer hint `index`: the keys, then the action. Returns false when there is no such hint.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_chat_composer_hint(
    snapshot: *const MingaConversationSnapshot,
    index: usize,
    out: *mut MingaAgentChatPair,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_chat(snapshot, out, |chat| {
            let hint = chat.composer_hints.get(index)?;
            Some(MingaAgentChatPair {
                first: bytes(&hint.keys),
                second: bytes(&hint.action),
            })
        })
    }
}

/// Writes thinking option `index`: the level, then the label. Returns false when there is no such option.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_chat_thinking_option(
    snapshot: *const MingaConversationSnapshot,
    index: usize,
    out: *mut MingaAgentChatPair,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_chat(snapshot, out, |chat| {
            let option = chat.thinking_options.get(index)?;
            Some(MingaAgentChatPair {
                first: bytes(&option.level),
                second: bytes(&option.label),
            })
        })
    }
}

/// Writes the context usage: the label, then the detail. Returns false before the chat reports any.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_chat_context_usage(
    snapshot: *const MingaConversationSnapshot,
    out: *mut MingaAgentChatPair,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_chat(snapshot, out, |chat| {
            let usage = chat.context_usage.as_ref()?;
            Some(MingaAgentChatPair {
                first: bytes(&usage.label),
                second: bytes(&usage.detail),
            })
        })
    }
}

/// Writes the working-folder and remote-host attribution (section 0x1C). Returns false when absent.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_chat_working_folder(
    snapshot: *const MingaConversationSnapshot,
    out: *mut MingaAgentWorkingFolder,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_chat(snapshot, out, |chat| {
            let folder = chat.working_folder.as_ref()?;
            Some(MingaAgentWorkingFolder {
                kind: folder.kind.to_wire(),
                label: bytes(&folder.label),
                path: bytes(&folder.path),
                detail: bytes(&folder.detail),
                can_move: folder.can_move != 0,
                remote_host: bytes(&folder.remote_host),
                remote_status: folder.remote_status.to_wire(),
            })
        })
    }
}

/// Writes the active send-error recovery offer (section 0x1D). Returns false when absent.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_chat_send_error_recovery(
    snapshot: *const MingaConversationSnapshot,
    out: *mut MingaAgentSendErrorRecovery,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_chat(snapshot, out, |chat| {
            let recovery = chat.send_error_recovery.as_ref()?;
            Some(MingaAgentSendErrorRecovery {
                message_id: recovery.message_id,
                offer: recovery.offer,
                kind: recovery.kind.to_wire(),
                action_label: bytes(&recovery.action_label),
                pending: recovery.pending != 0,
            })
        })
    }
}

/// Writes retained draft text-snapshot item `index` (section 0x20). Returns false when there is no such item.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_chat_draft_attachment_item(
    snapshot: *const MingaConversationSnapshot,
    index: usize,
    out: *mut MingaDraftAttachmentItem,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_chat(snapshot, out, |chat| {
            let item = chat.draft_attachment_items.get(index)?;
            Some(MingaDraftAttachmentItem {
                row_id: item.row_id,
                kind: item.kind.to_wire(),
                label: bytes(&item.label),
                byte_size: item.byte_size,
            })
        })
    }
}

/// Writes the secret-free model routing, credential profile, capabilities, context pressure, and session details key hint (section 0x1F). Returns false when absent.
///
/// # Safety
/// `snapshot` must be a live snapshot or NULL; `out` must be writable or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_chat_model_routing(
    snapshot: *const MingaConversationSnapshot,
    out: *mut MingaAgentModelRouting,
) -> bool {
    // SAFETY: forwarded from the caller.
    unsafe {
        read_chat(snapshot, out, |chat| {
            let routing = chat.model_routing.as_ref()?;
            Some(MingaAgentModelRouting {
                route_label: bytes(&routing.route_label),
                credential_profile: bytes(&routing.credential_profile),
                capabilities_label: bytes(&routing.capabilities_label),
                context_pressure_percent: routing.context_pressure_percent,
                context_pressure_high: routing.context_pressure_high != 0,
                session_details_hint: bytes(&routing.session_details_hint),
            })
        })
    }
}

/// Whether both hold the very chat one `gui_agent_chat` set, so no frame between them sent the chat again (even unchanged). A NULL `previous` stands for the conversation a fresh session starts with, whose chat is hidden: a hidden chat is the same as it, a visible one is not.
///
/// # Safety
/// Both must be live snapshots or NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn minga_conversation_snapshot_same_chat(
    snapshot: *const MingaConversationSnapshot,
    previous: *const MingaConversationSnapshot,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: the caller guarantees live snapshots or NULL.
        let (Some(current), previous) = (unsafe { snapshot_conversation(snapshot) }, unsafe {
            snapshot_conversation(previous)
        }) else {
            return false;
        };
        match previous {
            // Both borrow the shared `Chat` behind one `Arc` exactly when they hold the same one.
            Some(previous) => ptr::eq(current.chat(), previous.chat()),
            None => *current.chat() == Chat::default(),
        }
    }))
    .unwrap_or(false)
}
