//! Tests of the conversation harness itself (criterion 8): seven copies of the reference, each with one deliberate mistake in the agent conversation, and the proof that the generated comparison and a named rule test catch each of them.
//!
//! Every copy applies frames with the reference's own `decide` and then gets one thing wrong. None of the mistakes touches a frame that carries no conversation command, so `frame_model_tests!` passes all seven, which the last test here checks: without the conversation harness nothing would catch them.

use minga_reference::conversation::{apply_transcript, chat_extensions_of, chat_of};
use minga_reference::conversation_rules;
use minga_reference::frame::{Frame, Status};
use minga_reference::harness::{
    ConversationModel, ConversationProto109Model, DEFAULT_FRAMES, DEFAULT_SEEDS, Divergence,
    FrameModel, check_generated, check_generated_conversation, check_generated_conversation_109,
};
use minga_reference::reference::{Decision, decide};
use minga_reference::state::{ChatExtensions, Committed, Conversation, HeldTranscript};
use minga_wire::Command;
use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::hand::agent_conversation::{Transcript, TranscriptUpdate};
use minga_wire::hand::gui_agent_chat::{AgentChatSection, GuiAgentChat};

/// What a copy holds: the two neutral forms.
#[derive(Clone, Default)]
struct Held {
    committed: Committed,
    conversation: Conversation,
    chat_extensions: ChatExtensions,
}

/// What the reference does with a frame, written out so that each copy below can change one line of it.
fn apply_correctly(held: &mut Held, frame: &Frame) -> Option<Status> {
    let last_applied = held.committed.last_applied_frame_seq();
    match decide(&held.committed, &held.conversation, frame) {
        Decision::Drop => None,
        Decision::Reject(reason) => Some(Status::rejected(frame, last_applied, reason)),
        Decision::RefMiss { window_id } => Some(Status::ref_miss(frame, last_applied, window_id)),
        Decision::Publish(committed, conversation) => {
            held.committed = committed;
            held.conversation = *conversation;
            if let Some(chat) = last_chat(frame) {
                held.chat_extensions = chat_extensions_of(chat);
            }
            Some(Status::applied(frame))
        }
    }
}

fn applied(status: &Option<Status>) -> bool {
    status.as_ref().is_some_and(Status::is_applied)
}

/// The same frame with other commands.
fn with_commands(frame: &Frame, commands: Vec<Command>) -> Frame {
    Frame::new(frame.begin().clone(), commands, frame.end().clone())
        .expect("a copy adds no frame markers")
}

/// The main transcript updates of a frame, in order.
fn transcript_updates(frame: &Frame) -> Vec<&Transcript> {
    frame
        .commands()
        .iter()
        .filter_map(|command| match command {
            Command::GuiAgentTranscript(update) => Some(update),
            _ => None,
        })
        .collect()
}

/// The last `gui_agent_chat` of a frame.
fn last_chat(frame: &Frame) -> Option<&GuiAgentChat> {
    frame
        .commands()
        .iter()
        .rev()
        .find_map(|command| match command {
            Command::GuiAgentChat(chat) => Some(chat),
            _ => None,
        })
}

/// The harness must fail for `M`, with a report a person can act on.
fn harness_catches<M: ConversationModel>() -> Divergence {
    let divergence = check_generated_conversation::<M>(DEFAULT_SEEDS, DEFAULT_FRAMES)
        .expect_err("the conversation harness passed a broken copy");
    let report = divergence.to_string();
    assert!(divergence.seed.is_some(), "{report}");
    assert!(!divergence.frames.is_empty(), "{report}");
    assert!(
        divergence.frames.len() <= 12,
        "the failing sequence was not shrunk:\n{report}"
    );
    assert!(report.contains("frame_seq"), "{report}");
    divergence
}

/// The names of the rule tests the copy fails.
fn rule_tests_that_fail<M: ConversationModel>() -> Vec<&'static str> {
    conversation_rules::all::<M>()
        .into_iter()
        .filter(|(_, result)| result.is_err())
        .map(|(name, _)| name)
        .collect()
}

macro_rules! copy {
    ($name:ident) => {
        #[derive(Default)]
        struct $name(Held);

        impl FrameModel for $name {
            fn new() -> Self {
                $name::default()
            }

            fn apply(&mut self, frame: &Frame) -> Option<Status> {
                $name::apply_wrongly(&mut self.0, frame)
            }

            fn committed(&self) -> Committed {
                self.0.committed.clone()
            }
        }

        impl ConversationModel for $name {
            fn conversation(&self) -> Conversation {
                self.0.conversation.clone()
            }
        }

        impl ConversationProto109Model for $name {
            fn chat_extensions(&self) -> ChatExtensions {
                self.0.chat_extensions.clone()
            }
        }
    };
}

// Mistake 1: a desynced append is applied anyway. The counts are cut down to what the transcript holds, and an append on a transcript nothing has seeded, or for another epoch, is applied as if it fitted.
copy!(AppliesDesyncedAppend);

impl AppliesDesyncedAppend {
    fn apply_wrongly(held: &mut Held, frame: &Frame) -> Option<Status> {
        let correct = decide(&held.committed, &held.conversation, frame);
        if correct != Decision::Reject(FrameRejectionReason::TranscriptDesync) {
            return apply_correctly(held, frame);
        }
        // Every main transcript update is replaced by a full replace of what the forgiving rule leaves.
        let mut working = held.conversation.transcript.clone();
        let mut commands = Vec::new();
        for command in frame.commands() {
            let Command::GuiAgentTranscript(update) = command else {
                commands.push(command.clone());
                continue;
            };
            working = match update.update {
                TranscriptUpdate::FullReplace => {
                    apply_transcript(&working, update).expect("a full replace always fits")
                }
                TranscriptUpdate::Append {
                    trim_front,
                    base_count,
                } => {
                    let trim = (trim_front as usize).min(working.messages.len());
                    let keep = (base_count as usize).min(working.messages.len() - trim);
                    let mut messages = working.messages[trim..trim + keep].to_vec();
                    messages.extend(update.messages.iter().cloned());
                    HeldTranscript {
                        seeded: true,
                        epoch: if working.seeded {
                            working.epoch
                        } else {
                            update.epoch
                        },
                        truncated: update.truncated,
                        messages,
                    }
                }
            };
            commands.push(Command::GuiAgentTranscript(Transcript {
                epoch: working.epoch,
                truncated: working.truncated,
                update: TranscriptUpdate::FullReplace,
                messages: working.messages.clone(),
            }));
        }
        let forgiving = with_commands(frame, commands);
        let last_applied = held.committed.last_applied_frame_seq();
        match decide(&held.committed, &held.conversation, &forgiving) {
            Decision::Publish(committed, conversation) => {
                held.committed = committed;
                held.conversation = *conversation;
                Some(Status::applied(frame))
            }
            // The desync was in the child transcript, which this copy gets right.
            _ => Some(Status::rejected(
                frame,
                last_applied,
                FrameRejectionReason::TranscriptDesync,
            )),
        }
    }
}

#[test]
fn a_copy_that_applies_a_desynced_append_is_caught() {
    harness_catches::<AppliesDesyncedAppend>();
    assert!(
        rule_tests_that_fail::<AppliesDesyncedAppend>()
            .contains(&"desynced_append_rejects_the_frame")
    );
}

// Mistake 2: a rejected frame keeps the streaming patch. The transcript is patched as the commands arrive, and nothing puts it back when the frame fails.
copy!(RejectedFrameKeepsPatch);

impl RejectedFrameKeepsPatch {
    fn apply_wrongly(held: &mut Held, frame: &Frame) -> Option<Status> {
        let status = apply_correctly(held, frame);
        if !applied(&status) {
            for update in transcript_updates(frame) {
                match apply_transcript(&held.conversation.transcript, update) {
                    Some(next) => held.conversation.transcript = next,
                    None => break,
                }
            }
        }
        status
    }
}

#[test]
fn a_copy_whose_rejected_frame_keeps_the_streaming_patch_is_caught() {
    harness_catches::<RejectedFrameKeepsPatch>();
    let failing = rule_tests_that_fail::<RejectedFrameKeepsPatch>();
    assert!(failing.contains(&"a_frame_that_fails_keeps_no_conversation_change"));
    assert!(failing.contains(&"desynced_append_rejects_the_frame"));
}

// Mistake 3: hiding the chat keeps the transcript, so an append the BEAM builds on an empty store is applied to the old messages.
copy!(HiddenChatKeepsTranscript);

impl HiddenChatKeepsTranscript {
    fn apply_wrongly(held: &mut Held, frame: &Frame) -> Option<Status> {
        let mut transcript = held.conversation.transcript.clone();
        let status = apply_correctly(held, frame);
        if applied(&status) && last_chat(frame).is_some_and(|chat| !chat_of(chat).visible) {
            for update in transcript_updates(frame) {
                transcript = apply_transcript(&transcript, update)
                    .expect("the frame was applied, so its updates fit");
            }
            held.conversation.transcript = transcript;
        }
        status
    }
}

#[test]
fn a_copy_that_keeps_the_transcript_of_a_hidden_chat_is_caught() {
    harness_catches::<HiddenChatKeepsTranscript>();
    assert!(
        rule_tests_that_fail::<HiddenChatKeepsTranscript>()
            .contains(&"a_hidden_chat_drops_the_transcript")
    );
}

// Mistake 4: a chat section that is absent keeps its old value. The chat is merged into the one held, not replaced by it.
copy!(MergesChatSections);

impl MergesChatSections {
    fn apply_wrongly(held: &mut Held, frame: &Frame) -> Option<Status> {
        let old = held.conversation.chat.clone();
        let status = apply_correctly(held, frame);
        let Some(chat) = last_chat(frame) else {
            return status;
        };
        if !applied(&status) || !held.conversation.chat.visible {
            return status;
        }
        let carries = |id: u8| chat.sections.iter().any(|section| section.id() == id);
        let merged = &mut held.conversation.chat;
        if !carries(0x02) {
            merged.model = old.model;
        }
        if !carries(0x0B) {
            merged.question = old.question;
        }
        if !carries(0x0C) {
            merged.stop_target = old.stop_target;
        }
        if !carries(0x0F) {
            merged.lifecycle = old.lifecycle;
        }
        if !carries(0x12) {
            merged.title = old.title;
        }
        status
    }
}

#[test]
fn a_copy_that_merges_chat_sections_is_caught() {
    harness_catches::<MergesChatSections>();
    assert!(
        rule_tests_that_fail::<MergesChatSections>().contains(&"chat_sections_absent_and_repeated")
    );
}

// Mistake 5: an append is an upsert by id over the whole remainder. A message whose id is held is patched where it is, and the messages after `base_count` are kept.
copy!(UpsertsById);

impl UpsertsById {
    fn apply_wrongly(held: &mut Held, frame: &Frame) -> Option<Status> {
        let mut transcript = held.conversation.transcript.clone();
        let status = apply_correctly(held, frame);
        if !applied(&status) || !held.conversation.transcript.seeded {
            return status;
        }
        for update in transcript_updates(frame) {
            match update.update {
                TranscriptUpdate::FullReplace => {
                    transcript =
                        apply_transcript(&transcript, update).expect("a full replace always fits");
                }
                TranscriptUpdate::Append { trim_front, .. } => {
                    transcript.messages.drain(..trim_front as usize);
                    transcript.truncated = update.truncated;
                    for message in &update.messages {
                        match transcript
                            .messages
                            .iter_mut()
                            .find(|held| held.id == message.id)
                        {
                            Some(held) => *held = message.clone(),
                            None => transcript.messages.push(message.clone()),
                        }
                    }
                }
            }
        }
        held.conversation.transcript = transcript;
        status
    }
}

#[test]
fn a_copy_that_upserts_by_id_is_caught() {
    harness_catches::<UpsertsById>();
    assert!(rule_tests_that_fail::<UpsertsById>().contains(&"append_patches_trims_and_truncates"));
}

// Mistake 6: a keyframe starts from the retained subagent peek, so a child transcript survives the keyframe that should have dropped it.
copy!(KeyframeKeepsPeek);

impl KeyframeKeepsPeek {
    fn apply_wrongly(held: &mut Held, frame: &Frame) -> Option<Status> {
        let peek = held.conversation.peek.clone();
        let status = apply_correctly(held, frame);
        let names_peek = frame.commands().iter().any(|command| {
            matches!(
                command,
                Command::GuiSubagentPeek(_) | Command::GuiSubagentPeekTranscript(_)
            )
        });
        if applied(&status) && frame.is_keyframe() && !names_peek {
            held.conversation.peek = peek;
        }
        status
    }
}

#[test]
fn a_copy_whose_keyframe_keeps_the_peek_is_caught() {
    harness_catches::<KeyframeKeepsPeek>();
    assert!(
        rule_tests_that_fail::<KeyframeKeepsPeek>()
            .contains(&"a_keyframe_keeps_the_transcript_and_drops_the_peek")
    );
}

// Mistake 7: a repeated question card, stop target, prompt presentation, queue target or continue target is accepted, and the last one is granted.
copy!(GrantsRepeatedTargets);

impl GrantsRepeatedTargets {
    fn apply_wrongly(held: &mut Held, frame: &Frame) -> Option<Status> {
        let mut commands = Vec::new();
        for command in frame.commands() {
            let Command::GuiAgentChat(chat) = command else {
                commands.push(command.clone());
                continue;
            };
            // Keep the last of each once-only section, where it stands.
            let mut sections: Vec<AgentChatSection> = Vec::new();
            for (index, section) in chat.sections.iter().enumerate() {
                let once = matches!(section.id(), 0x0B | 0x0C | 0x0D | 0x0E | 0x11);
                let repeated_later = chat.sections[index + 1..]
                    .iter()
                    .any(|later| later.id() == section.id());
                if !(once && repeated_later) {
                    sections.push(section.clone());
                }
            }
            commands.push(Command::GuiAgentChat(GuiAgentChat { sections }));
        }
        apply_correctly(held, &with_commands(frame, commands))
    }
}

#[test]
fn a_copy_that_grants_repeated_targets_is_caught() {
    harness_catches::<GrantsRepeatedTargets>();
    assert!(
        rule_tests_that_fail::<GrantsRepeatedTargets>()
            .contains(&"refused_conversation_values_reject_the_frame")
    );
}

#[test]
fn the_reference_fails_none_of_the_rule_tests() {
    assert!(rule_tests_that_fail::<minga_reference::Reference>().is_empty());
}

/// The mistakes are in the conversation only. On the frames `frame_model_tests!` generates, which carry no conversation command, every copy is the reference, so only the conversation harness can tell them apart.
#[test]
fn the_frame_harness_alone_catches_none_of_them() {
    fn passes<M: FrameModel>() {
        if let Err(divergence) = check_generated::<M>(60, DEFAULT_FRAMES) {
            panic!("{divergence}");
        }
    }
    passes::<AppliesDesyncedAppend>();
    passes::<RejectedFrameKeepsPatch>();
    passes::<HiddenChatKeepsTranscript>();
    passes::<MergesChatSections>();
    passes::<UpsertsById>();
    passes::<KeyframeKeepsPeek>();
    passes::<GrantsRepeatedTargets>();
}

// ── Protocol 107 to 109 extension broken copies ─────────────────────────────

fn harness_catches_109<M: ConversationProto109Model>() -> Divergence {
    let divergence = check_generated_conversation_109::<M>(DEFAULT_SEEDS, DEFAULT_FRAMES)
        .expect_err("the proto 109 conversation harness passed a broken copy");
    let report = divergence.to_string();
    assert!(divergence.seed.is_some(), "{report}");
    assert!(!divergence.frames.is_empty(), "{report}");
    assert!(
        divergence.frames.len() <= 12,
        "the failing sequence was not shrunk:\n{report}"
    );
    divergence
}

fn rule_tests_109_that_fail<M: ConversationProto109Model>() -> Vec<&'static str> {
    conversation_rules::all_proto_109::<M>()
        .into_iter()
        .filter(|(_, result)| result.is_err())
        .map(|(name, _)| name)
        .collect()
}

// Extension mistake 1: absent 0x14 to 0x17 sections keep their old values instead of resetting.
copy!(MergesChatExtensions);

impl MergesChatExtensions {
    fn apply_wrongly(held: &mut Held, frame: &Frame) -> Option<Status> {
        let old = held.chat_extensions.clone();
        let status = apply_correctly(held, frame);
        let Some(chat) = last_chat(frame) else {
            return status;
        };
        if !applied(&status) || !held.conversation.chat.visible {
            return status;
        }
        let carries = |id: u8| chat.sections.iter().any(|section| section.id() == id);
        if !carries(0x14) {
            held.chat_extensions.pending_model_change = old.pending_model_change;
        }
        if !carries(0x15) {
            held.chat_extensions.thinking_options = old.thinking_options;
        }
        if !carries(0x16) {
            held.chat_extensions.pane_label = old.pane_label;
        }
        if !carries(0x17) {
            held.chat_extensions.model_pill = old.model_pill;
        }
        status
    }
}

#[test]
fn a_copy_that_merges_chat_extensions_is_caught() {
    harness_catches_109::<MergesChatExtensions>();
    assert!(
        rule_tests_109_that_fail::<MergesChatExtensions>()
            .contains(&"chat_extensions_absent_and_repeated")
    );
}

// Extension mistake 2: a keyframe with no gui_agent_chat clears ChatExtensions instead of keeping them.
copy!(KeyframeDropsChatExtensions);

impl KeyframeDropsChatExtensions {
    fn apply_wrongly(held: &mut Held, frame: &Frame) -> Option<Status> {
        let status = apply_correctly(held, frame);
        if applied(&status) && frame.is_keyframe() && last_chat(frame).is_none() {
            held.chat_extensions = ChatExtensions::default();
        }
        status
    }
}

#[test]
fn a_copy_whose_keyframe_drops_chat_extensions_is_caught() {
    harness_catches_109::<KeyframeDropsChatExtensions>();
    assert!(
        rule_tests_109_that_fail::<KeyframeDropsChatExtensions>()
            .contains(&"chat_extensions_absent_and_repeated")
    );
}

// Extension mistake 3: PaneLabel focused == 0 is conflated with an absent PaneLabel (None).
copy!(CollapsesUnfocusedPaneLabel);

impl CollapsesUnfocusedPaneLabel {
    fn apply_wrongly(held: &mut Held, frame: &Frame) -> Option<Status> {
        let status = apply_correctly(held, frame);
        if applied(&status) && held.chat_extensions.pane_label == Some(false) {
            held.chat_extensions.pane_label = None;
        }
        status
    }
}

#[test]
fn a_copy_that_collapses_unfocused_pane_label_is_caught() {
    harness_catches_109::<CollapsesUnfocusedPaneLabel>();
    assert!(
        rule_tests_109_that_fail::<CollapsesUnfocusedPaneLabel>()
            .contains(&"chat_extensions_absent_and_repeated")
    );
}

#[test]
fn the_reference_fails_none_of_the_proto_109_rule_tests() {
    assert!(rule_tests_109_that_fail::<minga_reference::Reference>().is_empty());
}
