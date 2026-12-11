//! The agent conversation values the macOS decoder refuses although the wire crate decodes them.
//!
//! On macOS such a command fails to decode, so its frame is answered with `decode_failure` (`macos/Sources/Renderer/CommandDispatcher.swift` lines 984 and 996). `crate::frame::validate` does the same with `any_refused`, right after the generation check and before the frame's end, its `frame_seq` and its base are looked at, which is the reference model's order (`rust/reference/src/reference.rs`, `decide_with`, check 2). The checks are the reference's (`rust/reference/src/conversation.rs`, `is_refused`); each names the macOS line it comes from in `macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolDecoder+Agent.swift`.
//!
//! `crate::frame` extracts the plain values below from the decoded wire commands (`Command::GuiAgentChat`, `Command::GuiAgentTranscript` and `Command::GuiSubagentPeekTranscript`) and passes them here, so this module depends on no wire message types, no recursive types and no UTF-8 iterator methods.
//!
//! Two bytes are never a reason to refuse, because macOS refuses neither, and the model holds both as sent: a tool call's `state` (line 791, drawn as working when unknown by `macos/Sources/Views/Agent/AgentToolCallCard.swift` line 42) and an approval card's `status` (line 985 starts reading after it).

/// One conversation command reduced to plain values for refusal checking.
#[derive(Clone, Debug)]
pub enum ConversationCommand {
    /// A `gui_agent_chat` command's sections in wire order.
    Chat(Vec<ChatSection>),
    /// A `gui_agent_transcript` or `gui_subagent_peek_transcript` command's messages in wire order.
    Transcript(Vec<TranscriptEntry>),
}

/// One section of a `gui_agent_chat` command as plain values.
#[derive(Clone, Debug)]
pub struct ChatSection {
    pub id: u8,
    pub text_is_utf8: bool,
    pub payload: ChatSectionPayload,
}

/// The payload fields a `gui_agent_chat` section's refusal rules read.
#[derive(Clone, Debug)]
pub enum ChatSectionPayload {
    Other,
    PendingQuestion(QuestionValues),
    Target {
        session_id_empty: bool,
        request_id_empty: bool,
        /// `None` for stop and continue targets (which have no sequence); `Some(sequence)` for a queue target.
        sequence: Option<u64>,
    },
    Lifecycle {
        has_remedy: bool,
        action_label_empty: bool,
    },
}

/// One `gui_agent_chat` question card (section 0x0B) as plain values.
#[derive(Clone, Debug)]
pub struct QuestionValues {
    pub offer: u64,
    pub focused: bool,
    pub step: u8,
    pub step_header_lens: Vec<usize>,
    pub prompt_len: usize,
    pub options: Vec<QuestionOptionValues>,
    pub highlight: u8,
    pub typed_len: usize,
    /// Scalar count of `typed`, or `None` when `typed` is not UTF-8.
    pub typed_scalar_count: Option<usize>,
    pub editing: bool,
    pub cursor: u16,
    pub submit_label_len: usize,
    pub queue_note_len: usize,
}

/// One option of a question card as plain values.
#[derive(Clone, Copy, Debug)]
pub struct QuestionOptionValues {
    pub label_empty: bool,
    pub label_len: usize,
    pub description_len: usize,
}

/// One transcript message as plain values.
#[derive(Clone, Debug)]
pub struct TranscriptEntry {
    pub id: u32,
    pub text_is_utf8: bool,
    pub payload: TranscriptPayload,
}

/// The payload fields a transcript message's refusal rules read.
#[derive(Clone, Debug)]
pub enum TranscriptPayload {
    Other,
    NeedsNonZeroId,
    FolderRecovery {
        offer: [u8; 16],
    },
    Source {
        offer: [u8; 16],
        label_empty: bool,
        retained_output_offer: Option<[u8; 16]>,
    },
    Approval {
        tool_call_id_empty: bool,
        session_id_empty: bool,
        request_id_empty: bool,
        actions: Vec<ApprovalActionValues>,
    },
}

/// One approval action as plain values.
#[derive(Clone, Copy, Debug)]
pub struct ApprovalActionValues {
    pub key_empty: bool,
    pub decision_is_unknown: bool,
}

/// Whether any of a frame's commands is one `any_refused_values` refuses.
pub fn any_refused(commands: &[minga_wire::Command]) -> bool {
    any_refused_values(&crate::conversation::refusal_commands(commands))
}

/// Whether any of a frame's extracted conversation commands is one `is_refused` refuses.
pub fn any_refused_values(commands: &[ConversationCommand]) -> bool {
    let mut index = 0;
    while index < commands.len() {
        if is_refused(&commands[index]) {
            return true;
        }
        index += 1;
    }
    false
}

/// Whether the macOS decoder refuses this conversation command.
pub fn is_refused(command: &ConversationCommand) -> bool {
    match command {
        ConversationCommand::Chat(sections) => chat_is_refused(sections),
        ConversationCommand::Transcript(messages) => transcript_is_refused(messages),
    }
}

/// Whether a `gui_agent_chat` is refused, visible or not: a second question card (0x0B), stop target (0x0C), prompt presentation (0x0D), queue target (0x0E) or continue target (0x11) (lines 130, 198, 204, 212 and 241), or one section `section_is_refused` refuses.
pub fn chat_is_refused(sections: &[ChatSection]) -> bool {
    let mut seen: u8 = 0;
    let mut index = 0;
    while index < sections.len() {
        let once = once_bit(sections[index].id);
        if seen & once != 0 || section_is_refused(&sections[index]) {
            return true;
        }
        seen |= once;
        index += 1;
    }
    false
}

/// The bit that tracks a section that may appear once, or 0 for a section that may repeat.
fn once_bit(id: u8) -> u8 {
    match id {
        0x0B => 0x01,
        0x0C => 0x02,
        0x0D => 0x04,
        0x0E => 0x08,
        0x11 => 0x10,
        _ => 0,
    }
}

/// A section with a string macOS requires to be UTF-8 that is not; a question card `question_is_refused` refuses; a stop or continue target with an empty session id or request id (lines 198 and 241); a queue target with either empty or sequence 0 (lines 212 to 216); a lifecycle whose remedy needs an action and whose action label is empty (lines 264 and 265). A prompt presentation of 0 is accepted and means none (lines 204 and 205).
fn section_is_refused(section: &ChatSection) -> bool {
    !section.text_is_utf8 || section_value_is_refused(&section.payload)
}

fn section_value_is_refused(payload: &ChatSectionPayload) -> bool {
    match payload {
        ChatSectionPayload::PendingQuestion(question) => question_is_refused(question),
        ChatSectionPayload::Target {
            session_id_empty,
            request_id_empty,
            sequence,
        } => {
            let zero_sequence = match sequence {
                Some(seq) => *seq == 0,
                None => false,
            };
            *session_id_empty || *request_id_empty || zero_sequence
        }
        ChatSectionPayload::Lifecycle {
            has_remedy,
            action_label_empty,
        } => *has_remedy && *action_label_empty,
        ChatSectionPayload::Other => false,
    }
}

/// Whether a question card is refused (lines 130 to 187). Lengths are in UTF-8 bytes: offer 0; no steps or more than four; `step` past the step count, or not 0 on a card of one step; a step header over 64 bytes, a prompt or typed answer over 4,096, a submit label or queue note over 128; more than eight options, an option label empty or over 256 bytes, or a description over 4,096; `highlight` past the option count; editing while not focused or while `highlight` is not the typed answer; or a cursor past the end of the typed answer in Unicode scalar values.
pub fn question_is_refused(question: &QuestionValues) -> bool {
    let steps = question.step_header_lens.len();
    let options = question.options.len();
    let highlight = question.highlight as usize;
    let cursor_past = match question.typed_scalar_count {
        Some(count) => question.cursor as usize > count,
        None => true,
    };
    question.offer == 0
        || steps < 1
        || steps > 4
        || question.step as usize > steps
        || (steps == 1 && question.step != 0)
        || any_step_header_too_long(&question.step_header_lens)
        || question.prompt_len > 4096
        || options > 8
        || any_option_refused(&question.options)
        || highlight > options
        || question.typed_len > 4096
        || (question.editing && !(question.focused && highlight == options))
        || cursor_past
        || question.submit_label_len > 128
        || question.queue_note_len > 128
}

fn any_step_header_too_long(lens: &[usize]) -> bool {
    let mut index = 0;
    while index < lens.len() {
        if lens[index] > 64 {
            return true;
        }
        index += 1;
    }
    false
}

fn any_option_refused(options: &[QuestionOptionValues]) -> bool {
    let mut index = 0;
    while index < options.len() {
        let option = &options[index];
        if option.label_empty || option.label_len > 256 || option.description_len > 4096 {
            return true;
        }
        index += 1;
    }
    false
}

/// Whether a transcript update is refused: whether any of its messages is.
pub fn transcript_is_refused(messages: &[TranscriptEntry]) -> bool {
    let mut index = 0;
    while index < messages.len() {
        if message_is_refused(&messages[index]) {
            return true;
        }
        index += 1;
    }
    false
}

/// Whether one transcript message is refused (lines 693 to 756 for the offers, 983 to 1060 for the approval card): a string that is not UTF-8; message id 0 on bodies 0x0B to 0x0F (lines 704, 711 and 724); an all-zero folder recovery offer (line 714); a source link with an all-zero offer, an empty label, or an all-zero retained-output offer (lines 727, 730 and 741); an approval card `approval_is_refused` refuses. The retained-output offer of bodies 0x0B and 0x0C may be all zero (line 707).
pub fn message_is_refused(message: &TranscriptEntry) -> bool {
    !message.text_is_utf8 || message_value_is_refused(message)
}

fn message_value_is_refused(message: &TranscriptEntry) -> bool {
    match &message.payload {
        TranscriptPayload::Other => false,
        TranscriptPayload::NeedsNonZeroId => message.id == 0,
        TranscriptPayload::FolderRecovery { offer } => message.id == 0 || is_zero(offer),
        TranscriptPayload::Source {
            offer,
            label_empty,
            retained_output_offer,
        } => message.id == 0 || source_is_refused(offer, *label_empty, retained_output_offer),
        TranscriptPayload::Approval {
            tool_call_id_empty,
            session_id_empty,
            request_id_empty,
            actions,
        } => approval_is_refused(
            *tool_call_id_empty,
            *session_id_empty,
            *request_id_empty,
            actions,
        ),
    }
}

fn is_zero(offer: &[u8; 16]) -> bool {
    let mut index = 0;
    while index < offer.len() {
        if offer[index] != 0 {
            return false;
        }
        index += 1;
    }
    true
}

fn source_is_refused(
    offer: &[u8; 16],
    label_empty: bool,
    retained_output_offer: &Option<[u8; 16]>,
) -> bool {
    let retained_is_zero = match retained_output_offer {
        Some(retained) => is_zero(retained),
        None => false,
    };
    is_zero(offer) || label_empty || retained_is_zero
}

/// An approval card with an empty tool call id, session id or request id (line 991), or an action `any_action_refused` refuses. Its `status` byte is never looked at.
fn approval_is_refused(
    tool_call_id_empty: bool,
    session_id_empty: bool,
    request_id_empty: bool,
    actions: &[ApprovalActionValues],
) -> bool {
    tool_call_id_empty || session_id_empty || request_id_empty || any_action_refused(actions)
}

/// An action with an empty key (line 1037) or decision 0 (lines 1050 to 1058).
fn any_action_refused(actions: &[ApprovalActionValues]) -> bool {
    let mut index = 0;
    while index < actions.len() {
        if actions[index].key_empty || actions[index].decision_is_unknown {
            return true;
        }
        index += 1;
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    fn valid_question() -> QuestionValues {
        QuestionValues {
            offer: 1,
            focused: true,
            step: 0,
            step_header_lens: vec![4],
            prompt_len: 6,
            options: vec![QuestionOptionValues {
                label_empty: false,
                label_len: 3,
                description_len: 4,
            }],
            highlight: 0,
            typed_len: 0,
            typed_scalar_count: Some(0),
            editing: false,
            cursor: 0,
            submit_label_len: 6,
            queue_note_len: 0,
        }
    }

    #[test]
    fn duplicate_once_sections_and_bad_targets_are_refused() {
        let target = ChatSection {
            id: 0x0C,
            text_is_utf8: true,
            payload: ChatSectionPayload::Target {
                session_id_empty: false,
                request_id_empty: false,
                sequence: None,
            },
        };
        assert!(!any_refused_values(&[ConversationCommand::Chat(vec![
            target.clone()
        ])]));
        assert!(any_refused_values(&[ConversationCommand::Chat(vec![
            target.clone(),
            target
        ])]));

        let zero_queue = ChatSection {
            id: 0x0E,
            text_is_utf8: true,
            payload: ChatSectionPayload::Target {
                session_id_empty: false,
                request_id_empty: false,
                sequence: Some(0),
            },
        };
        assert!(any_refused_values(&[ConversationCommand::Chat(vec![
            zero_queue
        ])]));
    }

    #[test]
    fn question_and_transcript_checks_enforce_plain_invariants() {
        let mut q = valid_question();
        assert!(!question_is_refused(&q));
        q.cursor = 1;
        assert!(question_is_refused(&q));

        let unknown_action = TranscriptEntry {
            id: 1,
            text_is_utf8: true,
            payload: TranscriptPayload::Approval {
                tool_call_id_empty: false,
                session_id_empty: false,
                request_id_empty: false,
                actions: vec![ApprovalActionValues {
                    key_empty: false,
                    decision_is_unknown: true,
                }],
            },
        };
        assert!(any_refused_values(&[ConversationCommand::Transcript(
            vec![unknown_action]
        )]));
    }
}
