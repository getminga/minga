//! Criterion 6: the conversation generator produces transcript and chat frames, valid and invalid, and reaches every rule the reference has for them.
//!
//! The sequences are run through the reference and each case is counted from what the frames held and what the reference answered. A case that is never reached fails the test, so the generator cannot quietly stop exercising a rule.

use std::collections::{BTreeMap, BTreeSet};

use minga_reference::conversation::{
    apply_peek, apply_peek_transcript, apply_transcript, chat_is_refused, transcript_is_refused,
};
use minga_reference::frame::{FrameEnd, Status};
use minga_reference::generate_conversation::{
    APPROVAL_STATUSES, BODY_KINDS, ONCE_SECTIONS, REPEATABLE_SECTIONS, SECTION_IDS, TOOL_STATES,
};
use minga_reference::harness::{
    DEFAULT_FRAMES, DEFAULT_SEEDS, generated_conversation_frames, generated_frames,
};
use minga_reference::state::{Conversation, HeldTranscript};
use minga_reference::{Frame, Reference};
use minga_wire::Command;
use minga_wire::generated::enums::FrameRejectionReason as Reason;
use minga_wire::hand::agent_conversation::{
    MessageBody, Transcript, TranscriptMessage, TranscriptUpdate,
};
use minga_wire::hand::gui_agent_chat::{AgentChatSection, GuiAgentChat, PromptCompletion};

/// Every case counted, by name.
#[derive(Debug, Default)]
struct Coverage {
    cases: BTreeMap<&'static str, u64>,
    body_kinds_held: BTreeSet<u8>,
    tool_states_held: BTreeSet<u8>,
    approval_statuses_held: BTreeSet<u8>,
    sections_present: BTreeSet<u8>,
    sections_absent: BTreeSet<u8>,
    sections_repeated: BTreeSet<u8>,
    once_sections_repeated: BTreeSet<u8>,
    /// Rejections of frames that carry a conversation command, by wire reason code.
    rejected: BTreeMap<u8, u64>,
}

impl Coverage {
    fn count(&mut self, case: &'static str) {
        *self.cases.entry(case).or_default() += 1;
    }

    fn seen(&self, case: &str) -> u64 {
        self.cases.get(case).copied().unwrap_or(0)
    }
}

fn is_conversation_command(command: &Command) -> bool {
    matches!(
        command,
        Command::GuiAgentChat(_)
            | Command::GuiAgentTranscript(_)
            | Command::GuiSubagentPeek(_)
            | Command::GuiSubagentPeekTranscript(_)
    )
}

fn tool_state(body: &MessageBody) -> Option<u8> {
    match body {
        MessageBody::ToolCall(call) => Some(call.header.state),
        MessageBody::StyledToolCall(call) => Some(call.header.state),
        MessageBody::ToolCallWithRetainedOutput { call, .. } => Some(call.header.state),
        MessageBody::StyledToolCallWithRetainedOutput { call, .. } => Some(call.header.state),
        MessageBody::ToolCallWithFolderRecovery { call, .. } => Some(call.header.state),
        MessageBody::ToolCallWithSource { call, .. } => Some(call.header.state),
        MessageBody::StyledToolCallWithSource { call, .. } => Some(call.header.state),
        _ => None,
    }
}

fn cover_held(coverage: &mut Coverage, messages: &[TranscriptMessage]) {
    for message in messages {
        coverage.body_kinds_held.insert(message.body.type_byte());
        if let Some(state) = tool_state(&message.body) {
            coverage.tool_states_held.insert(state);
        }
        if let MessageBody::ApprovalToolCall(card) = &message.body {
            coverage.approval_statuses_held.insert(card.status);
        }
    }
    let ids: BTreeSet<u32> = messages.iter().map(|message| message.id).collect();
    if ids.len() < messages.len() {
        coverage.count("a transcript that holds one id twice");
    }
}

/// Counts what one transcript update is, against the transcript it is staged on. `fits` is whether the reference's rule lets it through.
fn cover_update(
    coverage: &mut Coverage,
    held: &HeldTranscript,
    update: &Transcript,
    fits: bool,
    child: bool,
) {
    let len = held.messages.len() as u64;
    match update.update {
        TranscriptUpdate::FullReplace => {
            coverage.count(if child {
                "a full replace of the child transcript"
            } else {
                "a full replace"
            });
            if update.messages.is_empty() {
                coverage.count("a full replace with no messages");
            }
            if held.seeded && update.epoch == held.epoch {
                coverage.count("a full replace in the held epoch");
            }
            if held.seeded && update.epoch != held.epoch {
                coverage.count("a full replace in another epoch");
            }
        }
        TranscriptUpdate::Append {
            trim_front,
            base_count,
        } => {
            let trim = u64::from(trim_front);
            let keep = u64::from(base_count);
            if !fits {
                if !held.seeded {
                    coverage.count("an append on a transcript nothing has seeded");
                } else if update.epoch != held.epoch {
                    coverage.count("an append for another epoch");
                } else if trim_front.checked_add(base_count).is_none() {
                    coverage.count("counts whose sum wraps in 32 bits");
                } else if trim > len {
                    coverage.count("a trim longer than the transcript");
                } else {
                    coverage.count("a base longer than what the trim leaves");
                }
                return;
            }
            coverage.count(if child {
                "an append to the child transcript"
            } else {
                "an append"
            });
            if len == 0 {
                coverage.count("an append on a transcript that is seeded and empty");
            }
            if trim > 0 {
                coverage.count("a trim from the front");
            }
            let remainder = len - trim;
            match update.messages.first() {
                None if keep < remainder => coverage.count("a truncation alone"),
                None if update.truncated != held.truncated => {
                    coverage.count("an append that only changes the truncated flag");
                }
                None => {}
                Some(first) => {
                    let patched = held.messages.get((trim + keep) as usize);
                    match patched {
                        Some(patched) if patched.id == first.id && keep + 1 == remainder => {
                            coverage.count("a streaming patch of the last message");
                        }
                        Some(patched) if patched.id == first.id => {
                            coverage.count("a patch for a message that is not the last");
                            if update.messages.len() == 1 {
                                coverage.count("a patch that drops the messages after it");
                            }
                        }
                        Some(_) => {}
                        None => coverage.count("an append of new messages"),
                    }
                }
            }
        }
    }
}

/// Counts what one `gui_agent_chat` is.
fn cover_chat(coverage: &mut Coverage, chat: &GuiAgentChat, applied: bool) {
    if chat_is_refused(chat) {
        coverage.count("a chat the decoder refuses");
        for id in ONCE_SECTIONS {
            if chat.sections.iter().filter(|s| s.id() == id).count() > 1 {
                coverage.once_sections_repeated.insert(id);
            }
        }
        return;
    }
    if !applied {
        return;
    }
    let header_visible = chat
        .sections
        .iter()
        .rev()
        .find_map(|section| match section {
            AgentChatSection::Header(header) => Some(header.visible != 0),
            _ => None,
        });
    match header_visible {
        None if chat.sections.is_empty() => coverage.count("a hidden chat with no sections"),
        None => coverage.count("a hidden chat with sections and no header"),
        Some(false) => coverage.count("a hidden chat whose header says hidden"),
        Some(true) => {
            coverage.count("a visible chat");
            for id in SECTION_IDS {
                let times = chat.sections.iter().filter(|s| s.id() == id).count();
                match times {
                    0 => coverage.sections_absent.insert(id),
                    1 => coverage.sections_present.insert(id),
                    _ => coverage.sections_repeated.insert(id),
                };
            }
            let completions: Vec<bool> = chat
                .sections
                .iter()
                .filter_map(|section| match section {
                    AgentChatSection::Completion(PromptCompletion::Visible(_)) => Some(true),
                    AgentChatSection::Completion(PromptCompletion::Hidden) => Some(false),
                    _ => None,
                })
                .collect();
            if completions.len() > 1
                && completions.first() == Some(&true)
                && completions.last() == Some(&false)
            {
                coverage.count("a hidden completion after a visible one");
            }
            let header_visible_byte =
                chat.sections
                    .iter()
                    .rev()
                    .find_map(|section| match section {
                        AgentChatSection::Header(header) => Some(header.visible),
                        _ => None,
                    });
            if header_visible_byte.is_some_and(|byte| byte > 1) {
                coverage.count("a header whose visible byte is above 1");
            }
            let mut has_group = false;
            let mut has_matches = false;
            for section in &chat.sections {
                match section {
                    AgentChatSection::Completion(PromptCompletion::Visible(list)) => {
                        for candidate in &list.candidates {
                            if !candidate.group.is_empty() {
                                has_group = true;
                            }
                            if !candidate.matches.is_empty() {
                                has_matches = true;
                            }
                        }
                    }
                    AgentChatSection::PaneLabel(label) => {
                        if label.focused == 0 {
                            coverage.count("a pane label unfocused");
                        } else {
                            coverage.count("a pane label focused");
                            if label.focused > 1 {
                                coverage.count("a pane label with focused byte above 1");
                            }
                        }
                    }
                    _ => {}
                }
            }
            if has_group {
                coverage.count("a completion candidate with a group");
            }
            if has_matches {
                coverage.count("a completion candidate with match positions");
            }
        }
    }
}

fn cover(coverage: &mut Coverage, frames: &[Frame]) {
    let mut reference = Reference::new();
    for frame in frames {
        let before: Conversation = reference.conversation().clone();
        let status = reference.apply(frame);
        let after = reference.conversation().clone();
        let carries = frame.commands().iter().any(is_conversation_command);
        if !carries {
            coverage.count("a frame with no conversation command");
            continue;
        }
        let applied = status.as_ref().is_some_and(Status::is_applied);
        let reason = status.as_ref().and_then(Status::reason);
        match &status {
            Some(Status::Applied(_)) if frame.is_keyframe() => {
                coverage.count("an applied keyframe with the conversation");
            }
            Some(Status::Applied(_)) => coverage.count("an applied delta with the conversation"),
            Some(Status::Rejected(rejected)) => {
                *coverage.rejected.entry(rejected.reason).or_default() += 1;
            }
            Some(Status::RefMiss(_)) => coverage.count("a reference miss with the conversation"),
            None => coverage.count("a dropped frame with the conversation"),
        }
        if !applied && before != after {
            panic!("a frame that was not applied changed the reference's conversation");
        }

        // Walk the frame the way the reference stages it, to see what each command was.
        let refused = frame.commands().iter().any(|command| match command {
            Command::GuiAgentChat(chat) => chat_is_refused(chat),
            Command::GuiAgentTranscript(update) | Command::GuiSubagentPeekTranscript(update) => {
                transcript_is_refused(update)
            }
            _ => false,
        });
        if refused {
            assert_eq!(reason, status.is_some().then_some(Reason::DecodeFailure));
            if matches!(frame.end(), FrameEnd::Commit(_)) {
                coverage.count("a whole frame refused for a conversation value");
            }
            for command in frame.commands() {
                match command {
                    Command::GuiAgentChat(chat) => cover_chat(coverage, chat, false),
                    Command::GuiAgentTranscript(update)
                    | Command::GuiSubagentPeekTranscript(update)
                        if transcript_is_refused(update) =>
                    {
                        coverage.count("a transcript the decoder refuses");
                    }
                    _ => {}
                }
            }
            continue;
        }

        let staged = applied || reason == Some(Reason::TranscriptDesync);
        if !staged {
            continue;
        }
        let mut working = before.clone();
        if frame.is_keyframe() {
            if before.peek.is_some() && applied {
                coverage.count("a keyframe that starts with no peek");
            }
            working.peek = None;
        }
        let mut hides = false;
        for command in frame.commands() {
            match command {
                Command::GuiAgentTranscript(update) => {
                    let next = apply_transcript(&working.transcript, update);
                    cover_update(coverage, &working.transcript, update, next.is_some(), false);
                    match next {
                        Some(next) => working.transcript = next,
                        None => break,
                    }
                }
                Command::GuiSubagentPeek(peek) => {
                    let next = apply_peek(&working.peek, peek);
                    match (&working.peek, &next) {
                        (Some(old), Some(new)) if old.token != new.token => {
                            coverage.count("a pane that changes child");
                            if old.transcript.seeded {
                                coverage.count("a child transcript dropped for another child");
                            }
                        }
                        (Some(_), Some(_)) => coverage.count("the same child's pane again"),
                        (Some(_), None) => coverage.count("a pane that closes"),
                        (None, Some(_)) => coverage.count("a pane that opens"),
                        (None, None) => {}
                    }
                    working.peek = next;
                }
                Command::GuiSubagentPeekTranscript(update) => {
                    let Some(peek) = &working.peek else {
                        coverage.count("a child transcript with no pane open");
                        break;
                    };
                    let next = apply_peek_transcript(&working.peek, update);
                    cover_update(coverage, &peek.transcript, update, next.is_some(), true);
                    match next {
                        Some(next) => working.peek = Some(next),
                        None => break,
                    }
                }
                Command::GuiAgentChat(chat) => {
                    cover_chat(coverage, chat, applied);
                    hides = !minga_reference::conversation::chat_of(chat).visible;
                }
                _ => {}
            }
        }
        if applied {
            if hides && working.transcript.seeded {
                coverage.count("a hidden chat that drops a seeded transcript");
                assert!(!after.transcript.seeded);
            }
            cover_held(coverage, &after.transcript.messages);
            if let Some(peek) = &after.peek {
                cover_held(coverage, &peek.transcript.messages);
            }
        }
    }
}

#[test]
fn the_conversation_generator_reaches_every_rule() {
    let mut coverage = Coverage::default();
    for seed in 0..DEFAULT_SEEDS {
        cover(
            &mut coverage,
            &generated_conversation_frames(seed, DEFAULT_FRAMES),
        );
    }
    let report = format!("{coverage:#?}");

    let at_least: [(&str, u64); 36] = [
        ("an applied keyframe with the conversation", 500),
        ("an applied delta with the conversation", 2000),
        ("a reference miss with the conversation", 50),
        ("a dropped frame with the conversation", 20),
        ("a full replace", 500),
        ("a full replace with no messages", 50),
        ("a full replace in the held epoch", 30),
        ("a full replace in another epoch", 100),
        ("a full replace of the child transcript", 100),
        ("an append", 500),
        ("an append to the child transcript", 50),
        ("an append on a transcript that is seeded and empty", 30),
        ("an append of new messages", 200),
        ("a streaming patch of the last message", 200),
        ("a patch for a message that is not the last", 30),
        ("a patch that drops the messages after it", 15),
        ("a trim from the front", 100),
        ("a truncation alone", 50),
        ("an append that only changes the truncated flag", 50),
        ("a transcript that holds one id twice", 10),
        ("an append on a transcript nothing has seeded", 50),
        ("an append for another epoch", 20),
        ("a trim longer than the transcript", 10),
        ("a base longer than what the trim leaves", 10),
        ("counts whose sum wraps in 32 bits", 10),
        ("a transcript the decoder refuses", 20),
        ("a chat the decoder refuses", 100),
        ("a whole frame refused for a conversation value", 100),
        ("a visible chat", 1000),
        ("a hidden chat with no sections", 100),
        ("a hidden chat with sections and no header", 50),
        ("a hidden chat whose header says hidden", 50),
        ("a hidden completion after a visible one", 3),
        ("a hidden chat that drops a seeded transcript", 100),
        ("a child transcript with no pane open", 50),
        ("a child transcript dropped for another child", 30),
    ];
    for (case, least) in at_least {
        assert!(
            coverage.seen(case) >= least,
            "{case}: seen {} times, expected at least {least}\n{report}",
            coverage.seen(case)
        );
    }
    for case in [
        "a pane that opens",
        "a pane that closes",
        "the same child's pane again",
        "a pane that changes child",
        "a keyframe that starts with no peek",
        "a header whose visible byte is above 1",
        "a completion candidate with a group",
        "a completion candidate with match positions",
        "a pane label focused",
        "a pane label unfocused",
        "a pane label with focused byte above 1",
    ] {
        assert!(coverage.seen(case) >= 20, "{case}\n{report}");
    }

    // Reason 11 for a desync, reason 12 for a refused value, and the reasons that have nothing to do with the conversation, on frames that carry it.
    for reason in [
        Reason::TranscriptDesync,
        Reason::DecodeFailure,
        Reason::Truncation,
        Reason::CommitSequenceMismatch,
        Reason::FrameSequenceNotIncreasing,
        Reason::BaseSequenceMismatch,
        Reason::MissingTheme,
        Reason::IncompleteTheme,
        Reason::MissingWindowReference,
        Reason::WindowEpochMismatch,
        Reason::InvalidRetainedRows,
        Reason::MissingFontResource,
        Reason::InvalidRowSplice,
    ] {
        let seen = coverage
            .rejected
            .get(&reason.to_wire())
            .copied()
            .unwrap_or(0);
        assert!(
            seen >= 5,
            "{reason:?} on a frame that carries the conversation: seen {seen} times\n{report}"
        );
    }

    let every = |set: &BTreeSet<u8>, all: &[u8]| all.iter().all(|item| set.contains(item));
    assert!(every(&coverage.body_kinds_held, &BODY_KINDS), "{report}");
    assert!(every(&coverage.tool_states_held, &TOOL_STATES), "{report}");
    assert!(
        every(&coverage.approval_statuses_held, &APPROVAL_STATUSES),
        "{report}"
    );
    assert!(every(&coverage.sections_present, &SECTION_IDS), "{report}");
    let optional: Vec<u8> = SECTION_IDS
        .iter()
        .copied()
        .filter(|id| *id != 0x01)
        .collect();
    assert!(every(&coverage.sections_absent, &optional), "{report}");
    assert!(
        every(&coverage.sections_repeated, &REPEATABLE_SECTIONS),
        "{report}"
    );
    assert!(
        every(&coverage.once_sections_repeated, &ONCE_SECTIONS),
        "{report}"
    );
}

/// The conversation is added to the frames the frame generator makes, not generated in their place: with its conversation commands taken out, the first frame of a sequence is the first frame `generated_frames` makes for the same seed. Later frames may differ, because the frame generator follows what the reference committed and a conversation fault changes that.
#[test]
fn the_first_frame_is_the_frame_generators_own() {
    for seed in 0..DEFAULT_SEEDS {
        let plain = generated_frames(seed, 1);
        let with = generated_conversation_frames(seed, 1);
        let stripped: Vec<Command> = with[0]
            .commands()
            .iter()
            .filter(|command| !is_conversation_command(command))
            .cloned()
            .collect();
        assert_eq!(stripped, plain[0].commands(), "seed {seed}");
        assert_eq!(with[0].begin(), plain[0].begin(), "seed {seed}");
        assert_eq!(with[0].end(), plain[0].end(), "seed {seed}");
    }
}
