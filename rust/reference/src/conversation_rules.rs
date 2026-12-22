//! The rules of the agent conversation as tests written against the `ConversationModel` trait.
//!
//! Each function builds its frames by hand, says what status each one must get and what conversation the model must then hold, and returns the first thing that was wrong. None of them runs the reference: what they expect is written out, so they also hold the reference to the rules (`tests/conversation.rs` runs them on it). A model that fails the generated comparison usually fails one of these too, and the name says which rule it broke.
//!
//! `conversation_model_tests!` turns them into `#[test]` functions for a model type, together with the generated comparison and the corpus replay.

use minga_wire::Command;
use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::generated::messages::{
    GuiAgentChatHeader, GuiAgentChatModelPill, GuiAgentChatPaneLabel,
    GuiAgentChatPendingModelChange, GuiAgentChatThinkingOptions, ThinkingOption,
};
use minga_wire::hand::agent_conversation::{MessageBody, TranscriptMessage};
use minga_wire::hand::gui_agent_chat::{
    AgentChatSection, CompletionCandidate, CompletionList, CompletionTrigger, PromptCompletion,
};

use crate::build::{indent_guides, theme};
use crate::conversation::{chat_extensions_of, chat_of};
use crate::frame::{Frame, Status};
use crate::generate_conversation::{
    APPROVAL_STATUSES, BODY_KINDS, REFUSED_MESSAGES, REFUSED_SECTIONS, TOOL_STATES, append,
    approval_card, body, chat_command, full_replace, message, peek_command,
    peek_transcript_command, refused_message, refused_sections, section, transcript_command, user,
    visible_header,
};
use crate::harness::{
    ConversationModel, ConversationProto109Model, chat_extensions_difference,
    conversation_difference, first_difference,
};
use crate::state::{Chat, ChatExtensions, Committed, Conversation, HeldTranscript, Peek};

/// A model under test, the conversation it must hold, and the frame numbers of a BEAM that never repeats one.
struct Script<M: ConversationModel> {
    model: M,
    expected: Conversation,
    name: &'static str,
    /// The last `frame_seq` used.
    frame_seq: u32,
    /// The committed `frame_seq`, 0 before the first applied frame.
    committed_seq: u32,
}

impl<M: ConversationModel> Script<M> {
    /// A new model, which must hold no conversation.
    fn new(name: &'static str) -> Result<Script<M>, String> {
        let script = Script {
            model: M::new(),
            expected: Conversation::default(),
            name,
            frame_seq: 0,
            committed_seq: 0,
        };
        script.check_conversation("a new model")?;
        Ok(script)
    }

    fn check_conversation(&self, what: &str) -> Result<(), String> {
        match conversation_difference(&self.expected, &self.model.conversation()) {
            None => Ok(()),
            Some(difference) => Err(format!(
                "{}: after {what}, the conversation is wrong: {difference}",
                self.name
            )),
        }
    }

    /// A keyframe with a complete theme and these commands after it.
    fn keyframe(&mut self, commands: Vec<Command>) -> Frame {
        self.frame_seq += 1;
        Frame::committed(1, self.frame_seq, 0, [vec![theme(1)], commands].concat())
    }

    /// A delta on the committed frame with these commands.
    fn delta(&mut self, commands: Vec<Command>) -> Frame {
        self.frame_seq += 1;
        Frame::committed(1, self.frame_seq, self.committed_seq, commands)
    }

    /// The frame must be answered with `frame_applied` and leave `expected` as the conversation.
    fn applies(&mut self, what: &str, frame: &Frame, expected: Conversation) -> Result<(), String> {
        let status = self.model.apply(frame);
        if status != Some(Status::applied(frame)) {
            return Err(format!(
                "{}: {what} was answered with {status:?}, expected frame_applied",
                self.name
            ));
        }
        self.committed_seq = frame.frame_seq();
        self.expected = expected;
        self.check_conversation(what)
    }

    /// The frame must be answered with `expected`, which is not `frame_applied`, and change neither the conversation nor the committed state.
    fn refuses(
        &mut self,
        what: &str,
        frame: &Frame,
        expected: Option<Status>,
    ) -> Result<(), String> {
        let before: Committed = self.model.committed();
        let status = self.model.apply(frame);
        if status != expected {
            return Err(format!(
                "{}: {what} was answered with {status:?}, expected {expected:?}",
                self.name
            ));
        }
        if let Some(difference) = first_difference(&before, &self.model.committed()) {
            return Err(format!(
                "{}: {what} was not applied but the committed state changed: {difference}",
                self.name
            ));
        }
        self.check_conversation(what)
    }

    /// The frame must be answered with `frame_rejected` for `reason`, and change nothing.
    fn rejects(
        &mut self,
        what: &str,
        frame: &Frame,
        reason: FrameRejectionReason,
    ) -> Result<(), String> {
        let expected = Some(Status::rejected(frame, self.committed_seq, reason));
        self.refuses(what, frame, expected)
    }
}

impl<M: ConversationProto109Model> Script<M> {
    fn check_extensions(&self, what: &str, expected: &ChatExtensions) -> Result<(), String> {
        match chat_extensions_difference(expected, &self.model.chat_extensions()) {
            None => Ok(()),
            Some(difference) => Err(format!(
                "{}: after {what}, the chat extensions are wrong: {difference}",
                self.name
            )),
        }
    }

    fn applies_with_extensions(
        &mut self,
        what: &str,
        frame: &Frame,
        expected: Conversation,
        expected_ext: &ChatExtensions,
    ) -> Result<(), String> {
        self.applies(what, frame, expected)?;
        self.check_extensions(what, expected_ext)
    }

    fn rejects_keeping_extensions(
        &mut self,
        what: &str,
        frame: &Frame,
        reason: FrameRejectionReason,
        expected_ext: &ChatExtensions,
    ) -> Result<(), String> {
        self.rejects(what, frame, reason)?;
        self.check_extensions(what, expected_ext)
    }
}

fn seeded(epoch: u32, truncated: bool, messages: Vec<TranscriptMessage>) -> HeldTranscript {
    HeldTranscript {
        seeded: true,
        epoch,
        truncated,
        messages,
    }
}

fn with_transcript(transcript: HeldTranscript) -> Conversation {
    Conversation {
        transcript,
        ..Conversation::default()
    }
}

/// A full replace sets the transcript, whatever was held: the messages in order, the epoch, the flag. Every body type is held as sent, and so is a full replace with no messages, which leaves a transcript that is seeded and empty.
pub fn full_replace_sets_the_transcript<M: ConversationModel>() -> Result<(), String> {
    let mut script = Script::<M>::new("full_replace_sets_the_transcript")?;

    let every_body: Vec<TranscriptMessage> = BODY_KINDS
        .iter()
        .enumerate()
        .map(|(index, kind)| message(index as u32 + 1, *kind, index as u64))
        .collect();
    let frame = script.keyframe(vec![transcript_command(full_replace(
        7,
        true,
        every_body.clone(),
    ))]);
    script.applies(
        "a full replace with one message of every body type",
        &frame,
        with_transcript(seeded(7, true, every_body)),
    )?;

    let other = vec![user(40, "second"), user(41, "third")];
    let frame = script.delta(vec![transcript_command(full_replace(
        7,
        false,
        other.clone(),
    ))]);
    script.applies(
        "a full replace in the same epoch",
        &frame,
        with_transcript(seeded(7, false, other)),
    )?;

    let frame = script.delta(vec![transcript_command(full_replace(9, false, Vec::new()))]);
    script.applies(
        "a full replace with no messages",
        &frame,
        with_transcript(seeded(9, false, Vec::new())),
    )?;

    let frame = script.delta(vec![transcript_command(append(
        9,
        false,
        0,
        0,
        vec![user(50, "first")],
    ))]);
    script.applies(
        "an append on a transcript that is seeded and empty",
        &frame,
        with_transcript(seeded(9, false, vec![user(50, "first")])),
    )
}

/// An append drops `trim_front` messages from the front, keeps the next `base_count`, drops the rest, and adds its messages at the end. The streaming patch, new messages, a front trim, a truncation alone, a flag alone and a patch for a message that is not last are all that one rule.
pub fn append_patches_trims_and_truncates<M: ConversationModel>() -> Result<(), String> {
    let mut script = Script::<M>::new("append_patches_trims_and_truncates")?;

    let frame = script.keyframe(vec![transcript_command(full_replace(
        3,
        false,
        vec![user(1, "one"), user(2, "two"), user(3, "thr")],
    ))]);
    script.applies(
        "the seed",
        &frame,
        with_transcript(seeded(
            3,
            false,
            vec![user(1, "one"), user(2, "two"), user(3, "thr")],
        )),
    )?;

    let frame = script.delta(vec![transcript_command(append(
        3,
        false,
        0,
        2,
        vec![user(3, "three"), user(4, "four")],
    ))]);
    script.applies(
        "a streaming patch of the last message with a new message after it",
        &frame,
        with_transcript(seeded(
            3,
            false,
            vec![
                user(1, "one"),
                user(2, "two"),
                user(3, "three"),
                user(4, "four"),
            ],
        )),
    )?;

    let frame = script.delta(vec![transcript_command(append(
        3,
        true,
        2,
        2,
        vec![user(5, "five")],
    ))]);
    script.applies(
        "a trim of two from the front with a new message",
        &frame,
        with_transcript(seeded(
            3,
            true,
            vec![user(3, "three"), user(4, "four"), user(5, "five")],
        )),
    )?;

    let frame = script.delta(vec![transcript_command(append(3, true, 0, 2, Vec::new()))]);
    script.applies(
        "a truncation alone",
        &frame,
        with_transcript(seeded(3, true, vec![user(3, "three"), user(4, "four")])),
    )?;

    let frame = script.delta(vec![transcript_command(append(3, false, 0, 2, Vec::new()))]);
    script.applies(
        "an append that only changes the truncated flag",
        &frame,
        with_transcript(seeded(3, false, vec![user(3, "three"), user(4, "four")])),
    )?;

    let frame = script.delta(vec![transcript_command(append(
        3,
        false,
        0,
        2,
        vec![user(6, "six"), user(7, "seven")],
    ))]);
    script.applies(
        "two new messages",
        &frame,
        with_transcript(seeded(
            3,
            false,
            vec![
                user(3, "three"),
                user(4, "four"),
                user(6, "six"),
                user(7, "seven"),
            ],
        )),
    )?;

    // The store is positional. A patch for message 4, which is not last, keeps one message and replaces everything after it: messages 6 and 7 go, because the append did not send them again.
    let frame = script.delta(vec![transcript_command(append(
        3,
        false,
        0,
        1,
        vec![user(4, "FOUR")],
    ))]);
    script.applies(
        "a patch for a message that is not the last",
        &frame,
        with_transcript(seeded(3, false, vec![user(3, "three"), user(4, "FOUR")])),
    )?;

    // An id the kept messages already hold is not looked for. The message is added at the end.
    let frame = script.delta(vec![transcript_command(append(
        3,
        false,
        0,
        2,
        vec![user(3, "again")],
    ))]);
    script.applies(
        "an append whose message has an id that is already held",
        &frame,
        with_transcript(seeded(
            3,
            false,
            vec![user(3, "three"), user(4, "FOUR"), user(3, "again")],
        )),
    )?;

    // Two updates in one frame: the second is applied to what the first left.
    let frame = script.delta(vec![
        transcript_command(append(3, false, 3, 0, vec![user(8, "eight")])),
        transcript_command(append(3, false, 0, 1, vec![user(9, "nine")])),
    ]);
    script.applies(
        "two appends in one frame",
        &frame,
        with_transcript(seeded(3, false, vec![user(8, "eight"), user(9, "nine")])),
    )
}

/// An append that does not fit the transcript the frontend holds rejects the whole frame with `transcript_desync` and changes nothing, and the full replace the BEAM then sends in a keyframe applies.
pub fn desynced_append_rejects_the_frame<M: ConversationModel>() -> Result<(), String> {
    let mut script = Script::<M>::new("desynced_append_rejects_the_frame")?;
    let desync = FrameRejectionReason::TranscriptDesync;

    let frame = script.keyframe(vec![transcript_command(append(
        1,
        false,
        0,
        0,
        vec![user(1, "one")],
    ))]);
    script.rejects("an append before any full replace", &frame, desync)?;

    let held = vec![user(1, "one"), user(2, "two")];
    let frame = script.keyframe(vec![transcript_command(full_replace(
        4,
        false,
        held.clone(),
    ))]);
    script.applies(
        "the seed",
        &frame,
        with_transcript(seeded(4, false, held.clone())),
    )?;

    // Each of these frames also carries a theme, which must not be installed either.
    let cases: Vec<(&str, u32, u32, u32)> = vec![
        ("an append for another epoch", 5, 0, 2),
        ("an append that keeps more than is held", 4, 0, 3),
        ("an append that trims more than is held", 4, 3, 0),
        (
            "an append whose trim and base together pass the end",
            4,
            2,
            1,
        ),
        (
            "an append whose counts only fit when added with wrapping",
            4,
            u32::MAX,
            1,
        ),
        ("an append with the largest counts", 4, u32::MAX, u32::MAX),
    ];
    for (what, epoch, trim_front, base_count) in cases {
        let frame = script.delta(vec![
            theme(2),
            transcript_command(append(
                epoch,
                true,
                trim_front,
                base_count,
                vec![user(3, "three")],
            )),
        ]);
        script.rejects(what, &frame, desync)?;
    }

    // An update that fits, followed in the same frame by one that does not: the first must not stay.
    let frame = script.delta(vec![
        transcript_command(append(4, false, 0, 1, vec![user(2, "TWO")])),
        transcript_command(append(4, false, 0, 9, Vec::new())),
    ]);
    script.rejects(
        "a streaming patch followed by a desynced append",
        &frame,
        desync,
    )?;

    let recovered = vec![user(1, "one"), user(2, "two"), user(3, "three")];
    let frame = script.keyframe(vec![transcript_command(full_replace(
        4,
        false,
        recovered.clone(),
    ))]);
    script.applies(
        "the recovery keyframe with a full replace",
        &frame,
        with_transcript(seeded(4, false, recovered)),
    )
}

/// A frame rejected, missed or dropped for a reason that has nothing to do with the conversation leaves the conversation as it was: no streaming patch, no new chat, no peek.
pub fn a_frame_that_fails_keeps_no_conversation_change<M: ConversationModel>() -> Result<(), String>
{
    let mut script = Script::<M>::new("a_frame_that_fails_keeps_no_conversation_change")?;
    let held = vec![user(1, "one"), user(2, "tw")];
    let frame = script.keyframe(vec![
        transcript_command(full_replace(2, false, held.clone())),
        chat_command(vec![visible_header(1)]),
    ]);
    let before = Conversation {
        chat: Chat {
            visible: true,
            status: 1,
            ..Chat::default()
        },
        transcript: seeded(2, false, held),
        peek: None,
    };
    script.applies("the seed", &frame, before)?;

    // What every failing frame below carries: a streaming patch, another chat, and a peek with a transcript.
    let changes = || {
        vec![
            transcript_command(append(2, false, 0, 1, vec![user(2, "two")])),
            chat_command(vec![visible_header(2), section(0x02, 1)]),
            peek_command(Some("child-a")),
            peek_transcript_command(full_replace(1, false, vec![user(1, "child")])),
        ]
    };

    script.frame_seq += 1;
    let wrong_base = Frame::committed(1, script.frame_seq, script.committed_seq + 7, changes());
    script.rejects(
        "a delta on the wrong base",
        &wrong_base,
        FrameRejectionReason::BaseSequenceMismatch,
    )?;

    script.frame_seq += 1;
    let no_theme = Frame::committed(1, script.frame_seq, 0, changes());
    script.rejects(
        "a keyframe with no theme",
        &no_theme,
        FrameRejectionReason::MissingTheme,
    )?;

    let missing_window = script.delta([changes(), vec![indent_guides(77)]].concat());
    let miss = Some(Status::ref_miss(&missing_window, script.committed_seq, 77));
    script.refuses(
        "a delta that names a window nothing holds",
        &missing_window,
        miss,
    )?;

    let truncated = script
        .delta(changes())
        .with_end(crate::frame::FrameEnd::Truncated);
    script.rejects(
        "a truncated frame",
        &truncated,
        FrameRejectionReason::Truncation,
    )?;

    let repeated = Frame::committed(1, script.committed_seq, script.committed_seq, changes());
    script.rejects(
        "a frame whose frame_seq is not new",
        &repeated,
        FrameRejectionReason::FrameSequenceNotIncreasing,
    )?;

    // The patch still fits afterwards, which it would not if any of the frames above had applied it.
    let frame = script.delta(vec![transcript_command(append(
        2,
        false,
        0,
        1,
        vec![user(2, "two")],
    ))]);
    let mut after = script.expected.clone();
    after.transcript.messages = vec![user(1, "one"), user(2, "two")];
    script.applies("the same patch in a frame that is valid", &frame, after)
}

/// A frame whose last `gui_agent_chat` leaves the chat hidden drops the main transcript, wherever in the frame the transcript command is, and the next append is then a desync.
pub fn a_hidden_chat_drops_the_transcript<M: ConversationModel>() -> Result<(), String> {
    let mut script = Script::<M>::new("a_hidden_chat_drops_the_transcript")?;
    let held = vec![user(1, "one")];
    let visible = Chat {
        visible: true,
        ..Chat::default()
    };

    // The transcript may be seeded while the chat is hidden, as long as no frame hides the chat again.
    let frame = script.keyframe(vec![transcript_command(full_replace(
        1,
        false,
        held.clone(),
    ))]);
    script.applies(
        "a full replace while the chat is hidden",
        &frame,
        with_transcript(seeded(1, false, held.clone())),
    )?;

    let frame = script.delta(vec![chat_command(vec![visible_header(0)])]);
    script.applies(
        "a visible chat",
        &frame,
        Conversation {
            chat: visible.clone(),
            transcript: seeded(1, false, held.clone()),
            peek: None,
        },
    )?;

    // Hidden then visible in one frame: the last one counts, and the transcript stays.
    let frame = script.delta(vec![
        chat_command(Vec::new()),
        chat_command(vec![visible_header(0)]),
    ]);
    script.applies(
        "a hidden chat replaced by a visible one in the same frame",
        &frame,
        Conversation {
            chat: visible.clone(),
            transcript: seeded(1, false, held.clone()),
            peek: None,
        },
    )?;

    // The append fits while the frame stages, and the frame applies. The hidden chat then drops the transcript.
    let frame = script.delta(vec![
        chat_command(Vec::new()),
        transcript_command(append(1, false, 0, 1, vec![user(2, "two")])),
    ]);
    script.applies(
        "a hidden chat with an append after it",
        &frame,
        Conversation::default(),
    )?;

    let frame = script.delta(vec![
        chat_command(vec![visible_header(0)]),
        transcript_command(append(1, false, 0, 1, vec![user(2, "two")])),
    ]);
    script.rejects(
        "an append after the chat was hidden",
        &frame,
        FrameRejectionReason::TranscriptDesync,
    )?;

    let frame = script.keyframe(vec![
        chat_command(vec![visible_header(0)]),
        transcript_command(full_replace(1, false, held.clone())),
    ]);
    script.applies(
        "the full replace the BEAM sends when the chat is shown again",
        &frame,
        Conversation {
            chat: visible,
            transcript: seeded(1, false, held.clone()),
            peek: None,
        },
    )?;

    // A header that says hidden, with other sections, is hidden too, and so is a command with no header.
    let frame = script.delta(vec![chat_command(vec![
        section(0x02, 1),
        AgentChatSection::Header(GuiAgentChatHeader {
            visible: 0,
            status: 4,
        }),
    ])]);
    script.applies(
        "a chat whose header says hidden",
        &frame,
        Conversation::default(),
    )?;

    let frame = script.delta(vec![
        transcript_command(full_replace(1, false, held)),
        chat_command(vec![section(0x02, 1), section(0x12, 1)]),
    ]);
    script.applies(
        "a full replace in a frame whose chat has no header",
        &frame,
        Conversation::default(),
    )
}

/// A keyframe keeps the chat and the main transcript, and starts with no subagent peek.
pub fn a_keyframe_keeps_the_transcript_and_drops_the_peek<M: ConversationModel>()
-> Result<(), String> {
    let mut script = Script::<M>::new("a_keyframe_keeps_the_transcript_and_drops_the_peek")?;
    let chat = Chat {
        visible: true,
        status: 2,
        ..Chat::default()
    };
    let frame = script.keyframe(vec![
        chat_command(vec![visible_header(2)]),
        transcript_command(full_replace(1, false, vec![user(1, "one")])),
        peek_command(Some("child-a")),
        peek_transcript_command(full_replace(8, false, vec![user(1, "child")])),
    ]);
    script.applies(
        "a keyframe with a chat, a transcript and a peek",
        &frame,
        Conversation {
            chat: chat.clone(),
            transcript: seeded(1, false, vec![user(1, "one")]),
            peek: Some(Peek {
                token: b"child-a".to_vec(),
                transcript: seeded(8, false, vec![user(1, "child")]),
            }),
        },
    )?;

    let frame = script.keyframe(vec![transcript_command(append(
        1,
        false,
        0,
        1,
        vec![user(2, "two")],
    ))]);
    let kept = Conversation {
        chat,
        transcript: seeded(1, false, vec![user(1, "one"), user(2, "two")]),
        peek: None,
    };
    script.applies(
        "a keyframe with an append and no peek",
        &frame,
        kept.clone(),
    )?;

    let frame = script.keyframe(vec![peek_transcript_command(full_replace(
        8,
        false,
        vec![user(1, "child")],
    ))]);
    script.rejects(
        "a keyframe with a child transcript and no pane",
        &frame,
        FrameRejectionReason::TranscriptDesync,
    )?;

    let frame = script.delta(vec![peek_transcript_command(append(
        8,
        false,
        0,
        1,
        vec![user(2, "more")],
    ))]);
    script.rejects(
        "a delta that appends to the peek the keyframe dropped",
        &frame,
        FrameRejectionReason::TranscriptDesync,
    )
}

/// The child transcript belongs to the open pane. It needs a pane, its first update is a full replace, the same token keeps it, and another token or no pane drops it.
pub fn the_peek_transcript_follows_its_pane<M: ConversationModel>() -> Result<(), String> {
    let mut script = Script::<M>::new("the_peek_transcript_follows_its_pane")?;
    let desync = FrameRejectionReason::TranscriptDesync;
    let peek = |token: &str, transcript: HeldTranscript| Conversation {
        peek: Some(Peek {
            token: token.as_bytes().to_vec(),
            transcript,
        }),
        ..Conversation::default()
    };

    let frame = script.keyframe(vec![peek_command(Some("child-a"))]);
    script.applies(
        "a pane with no transcript yet",
        &frame,
        peek("child-a", HeldTranscript::default()),
    )?;

    let frame = script.delta(vec![peek_transcript_command(append(
        0,
        false,
        0,
        0,
        vec![user(1, "one")],
    ))]);
    script.rejects("an append as the child's first update", &frame, desync)?;

    let frame = script.delta(vec![peek_transcript_command(full_replace(
        5,
        false,
        vec![user(1, "one")],
    ))]);
    script.applies(
        "the child's full replace",
        &frame,
        peek("child-a", seeded(5, false, vec![user(1, "one")])),
    )?;

    let frame = script.delta(vec![
        peek_command(Some("child-a")),
        peek_transcript_command(append(5, false, 0, 1, vec![user(2, "two")])),
    ]);
    let both = vec![user(1, "one"), user(2, "two")];
    script.applies(
        "the same child again, with an append",
        &frame,
        peek("child-a", seeded(5, false, both.clone())),
    )?;

    // The main transcript and the child's are two stores: an update for one never fits the other by accident.
    let frame = script.delta(vec![transcript_command(append(5, false, 0, 2, Vec::new()))]);
    script.rejects(
        "an append to the main transcript, which is not seeded",
        &frame,
        desync,
    )?;

    // Another child with the same epoch and the same message ids still starts from nothing.
    let frame = script.delta(vec![
        peek_command(Some("child-b")),
        peek_transcript_command(append(5, false, 0, 2, vec![user(3, "three")])),
    ]);
    script.rejects(
        "an append right after the pane changes child",
        &frame,
        desync,
    )?;

    // The transcript command comes first here, so it is applied to the old child, and the new pane then drops it.
    let frame = script.delta(vec![
        peek_transcript_command(append(5, false, 0, 2, vec![user(3, "three")])),
        peek_command(Some("child-b")),
    ]);
    script.applies(
        "an append followed by another child's pane",
        &frame,
        peek("child-b", HeldTranscript::default()),
    )?;

    let frame = script.delta(vec![peek_transcript_command(full_replace(
        5,
        true,
        both.clone(),
    ))]);
    script.applies(
        "the new child's full replace",
        &frame,
        peek("child-b", seeded(5, true, both)),
    )?;

    let frame = script.delta(vec![peek_command(None)]);
    script.applies("the pane closes", &frame, Conversation::default())?;

    let frame = script.delta(vec![peek_transcript_command(full_replace(
        5,
        false,
        Vec::new(),
    ))]);
    script.rejects("a full replace with no pane open", &frame, desync)
}

/// One `gui_agent_chat` is the whole chat. An absent section takes its default, a section that may repeat takes its last value, a hidden completion does not take back a visible one, and the pending banner is dropped.
pub fn chat_sections_absent_and_repeated<M: ConversationModel>() -> Result<(), String> {
    let mut script = Script::<M>::new("chat_sections_absent_and_repeated")?;

    // Every section once. What is expected is read off the sections one by one here, not through `chat_of`.
    let mut all: Vec<AgentChatSection> = crate::generate_conversation::SECTION_IDS
        .iter()
        .map(|id| section(*id, 1))
        .collect();
    all.reverse();
    let mut expected = Chat::default();
    for part in &all {
        match part {
            AgentChatSection::Header(header) => {
                expected.visible = true;
                expected.status = header.status;
            }
            AgentChatSection::Model { model } => expected.model = model.clone(),
            AgentChatSection::Prompt(prompt) => expected.prompt = prompt.clone(),
            AgentChatSection::Pending(_) => {}
            AgentChatSection::Completion(PromptCompletion::Visible(list)) => {
                expected.completion = Some(list.clone());
            }
            AgentChatSection::Completion(PromptCompletion::Hidden) => {}
            AgentChatSection::Thinking { level } => expected.thinking_level = level.clone(),
            AgentChatSection::InputFocused(focused) => expected.input_focused = *focused,
            AgentChatSection::DraftAttachments(draft) => expected.draft_attachments = draft.clone(),
            AgentChatSection::PendingQuestion(card) => expected.question = Some(card.clone()),
            AgentChatSection::StopTarget(target) => expected.stop_target = Some(target.clone()),
            AgentChatSection::PromptPresentation(presentation) => {
                expected.prompt_presentation = presentation.generation;
            }
            AgentChatSection::QueueTarget(target) => expected.queue_target = Some(target.clone()),
            AgentChatSection::Lifecycle(lifecycle) => expected.lifecycle = Some(lifecycle.clone()),
            AgentChatSection::ComposerHints(hints) => expected.composer_hints = hints.hints.clone(),
            AgentChatSection::ContinueTarget(target) => {
                expected.continue_target = Some(target.clone());
            }
            AgentChatSection::ConversationTitle(title) => expected.title = title.title.clone(),
            AgentChatSection::ContextUsage(usage) => expected.context_usage = Some(usage.clone()),
            AgentChatSection::PendingModelChange(_)
            | AgentChatSection::ThinkingOptions(_)
            | AgentChatSection::PaneLabel(_)
            | AgentChatSection::ModelPill(_) => {}
            #[allow(unreachable_patterns)]
            _ => {}
        }
    }
    if expected.completion.is_none() || expected.question.is_none() || expected.model.is_empty() {
        return Err("the test's own sections are not the ones it means to send".to_string());
    }
    let frame = script.keyframe(vec![chat_command(all)]);
    script.applies(
        "a chat with every section, in descending id order",
        &frame,
        Conversation {
            chat: expected.clone(),
            ..Conversation::default()
        },
    )?;

    // The next chat has a header only. Nothing of the chat before it survives.
    let frame = script.delta(vec![chat_command(vec![visible_header(5)])]);
    script.applies(
        "a chat with only a header",
        &frame,
        Conversation {
            chat: Chat {
                visible: true,
                status: 5,
                ..Chat::default()
            },
            ..Conversation::default()
        },
    )?;

    // Repeats: the last model and the last title count; the hidden completion after the visible one changes nothing.
    let visible_completion = section(0x07, 1);
    let hidden_completion = section(0x07, 0);
    let AgentChatSection::Completion(PromptCompletion::Visible(list)) = &visible_completion else {
        return Err("section(0x07, 1) is not a visible completion".to_string());
    };
    if hidden_completion != AgentChatSection::Completion(PromptCompletion::Hidden) {
        return Err("section(0x07, 0) is not a hidden completion".to_string());
    }
    let frame = script.delta(vec![chat_command(vec![
        section(0x02, 1),
        visible_header(1),
        visible_completion.clone(),
        section(0x12, 3),
        section(0x02, 2),
        hidden_completion,
        visible_header(6),
        section(0x12, 4),
        section(0x04, 1),
    ])]);
    let AgentChatSection::Model { model } = section(0x02, 2) else {
        return Err("section(0x02, 2) is not a model".to_string());
    };
    let AgentChatSection::ConversationTitle(title) = section(0x12, 4) else {
        return Err("section(0x12, 4) is not a title".to_string());
    };
    let repeated = Chat {
        visible: true,
        status: 6,
        model,
        title: title.title,
        completion: Some(list.clone()),
        ..Chat::default()
    };
    script.applies(
        "a chat with repeated sections",
        &frame,
        Conversation {
            chat: repeated,
            ..Conversation::default()
        },
    )?;

    // `chat_of` and the reading above agree on the first chat, so the generated comparison and this test hold a model to the same rule.
    let again: Vec<AgentChatSection> = crate::generate_conversation::SECTION_IDS
        .iter()
        .rev()
        .map(|id| section(*id, 1))
        .collect();
    if chat_of(&minga_wire::hand::gui_agent_chat::GuiAgentChat { sections: again }) != expected {
        return Err("chat_of disagrees with the sections read one by one".to_string());
    }
    Ok(())
}

/// A frame with an agent conversation command the macOS decoder refuses is rejected with `decode_failure`, however it ends, and changes nothing. The tool-call state byte and the approval-card status byte are never a reason: any value is held as sent.
pub fn refused_conversation_values_reject_the_frame<M: ConversationModel>() -> Result<(), String> {
    let mut script = Script::<M>::new("refused_conversation_values_reject_the_frame")?;
    let refused = FrameRejectionReason::DecodeFailure;

    // Unknown state and status bytes first: they must apply.
    let mut messages = Vec::new();
    for (index, state) in TOOL_STATES.iter().enumerate() {
        let MessageBody::ToolCall(mut call) = body(0x04, index as u64) else {
            return Err("body(0x04, _) is not a tool call".to_string());
        };
        call.header.state = *state;
        messages.push(TranscriptMessage {
            id: 100 + index as u32,
            body: MessageBody::ToolCall(call),
        });
    }
    for (index, status) in APPROVAL_STATUSES.iter().enumerate() {
        let mut card = approval_card(index as u64);
        card.status = *status;
        messages.push(TranscriptMessage {
            id: 200 + index as u32,
            body: MessageBody::ApprovalToolCall(card),
        });
    }
    // A plain body may have message id 0, and a retained-output offer may be all zero.
    messages.push(user(0, "id zero"));
    let MessageBody::ToolCallWithRetainedOutput { call, .. } = body(0x0B, 1) else {
        return Err("body(0x0B, _) is not a tool call with retained output".to_string());
    };
    messages.push(TranscriptMessage {
        id: 300,
        body: MessageBody::ToolCallWithRetainedOutput {
            retained_output_offer: [0u8; 16],
            call,
        },
    });
    let frame = script.keyframe(vec![
        transcript_command(full_replace(1, false, messages.clone())),
        chat_command(vec![visible_header(200)]),
    ]);
    let held = Conversation {
        chat: Chat {
            visible: true,
            status: 200,
            ..Chat::default()
        },
        transcript: seeded(1, false, messages.clone()),
        peek: None,
    };
    script.applies(
        "tool-call states and approval statuses the protocol does not define",
        &frame,
        held,
    )?;

    let kept = messages.len() as u32;
    for which in 0..REFUSED_MESSAGES {
        let bad = refused_message(900, which, which);
        let frame = script.delta(vec![
            theme(3),
            transcript_command(append(
                1,
                false,
                0,
                kept,
                vec![user(901, "fine"), bad.clone()],
            )),
        ]);
        script.rejects(
            &format!("an append with refused message kind {which}"),
            &frame,
            refused,
        )?;

        let frame = script.delta(vec![
            peek_command(Some("child-a")),
            peek_transcript_command(full_replace(1, false, vec![bad])),
        ]);
        script.rejects(
            &format!("a child full replace with refused message kind {which}"),
            &frame,
            refused,
        )?;
    }

    for which in 0..REFUSED_SECTIONS {
        let mut sections = vec![visible_header(1), section(0x02, 2)];
        sections.extend(refused_sections(which, which));
        let frame = script.delta(vec![
            transcript_command(append(1, false, 0, kept, vec![user(902, "fine")])),
            chat_command(sections.clone()),
        ]);
        script.rejects(
            &format!("a chat with refused sections kind {which}"),
            &frame,
            refused,
        )?;

        // The same sections in a chat that is not visible are refused all the same.
        sections.remove(0);
        let frame = script.delta(vec![chat_command(sections)]);
        script.rejects(
            &format!("a hidden chat with refused sections kind {which}"),
            &frame,
            refused,
        )?;
    }

    // A refused command decides the frame before its end and its numbers do, as a command that did not decode would.
    let bad = || vec![chat_command(refused_sections(0, 1))];
    let truncated = script
        .delta(bad())
        .with_end(crate::frame::FrameEnd::Truncated);
    script.rejects("a truncated frame with a refused chat", &truncated, refused)?;
    script.frame_seq += 1;
    let wrong_base = Frame::committed(1, script.frame_seq, script.committed_seq + 5, bad());
    script.rejects(
        "a delta on the wrong base with a refused chat",
        &wrong_base,
        refused,
    )?;

    // The generation check still comes first: an older generation is dropped with no status.
    script.frame_seq += 1;
    let newer = Frame::committed(2, script.frame_seq, 0, vec![theme(1)]);
    let expected = script.expected.clone();
    script.applies("a keyframe in generation 2", &newer, expected)?;
    script.frame_seq += 1;
    let older = Frame::committed(1, script.frame_seq, 0, [vec![theme(1)], bad()].concat());
    script.refuses(
        "a refused chat in a frame of an older generation",
        &older,
        None,
    )
}

/// One `gui_agent_chat` replaces sections `0x14` to `0x17` whole. Absent sections take their defaults, repeated sections take their last value, a nonzero `PaneLabel.focused` byte is focused, a hidden chat clears them, a frame with no `gui_agent_chat` keeps them across keyframes, and a rejected frame changes nothing.
pub fn chat_extensions_absent_and_repeated<M: ConversationProto109Model>() -> Result<(), String> {
    let mut script = Script::<M>::new("chat_extensions_absent_and_repeated")?;
    script.check_extensions("a new model", &ChatExtensions::default())?;

    let mut all: Vec<AgentChatSection> = crate::generate_conversation::SECTION_IDS
        .iter()
        .map(|id| section(*id, 1))
        .collect();
    all.reverse();
    let expected_chat = chat_of(&minga_wire::hand::gui_agent_chat::GuiAgentChat {
        sections: all.clone(),
    });
    let mut expected_ext = ChatExtensions::default();
    for part in &all {
        match part {
            AgentChatSection::PendingModelChange(change) => {
                expected_ext.pending_model_change = change.label.clone();
            }
            AgentChatSection::ThinkingOptions(options) => {
                expected_ext.thinking_options = options.options.clone();
            }
            AgentChatSection::PaneLabel(label) => {
                expected_ext.pane_label = Some(label.focused != 0);
            }
            AgentChatSection::ModelPill(pill) => {
                expected_ext.model_pill = pill.label.clone();
            }
            _ => {}
        }
    }
    if expected_ext.pending_model_change.is_empty()
        || expected_ext.thinking_options.is_empty()
        || expected_ext.pane_label.is_none()
        || expected_ext.model_pill.is_empty()
    {
        return Err("the test's own extension sections are not populated".to_string());
    }
    let frame = script.keyframe(vec![chat_command(all.clone())]);
    script.applies_with_extensions(
        "a chat with every section 0x01 to 0x17",
        &frame,
        Conversation {
            chat: expected_chat.clone(),
            ..Conversation::default()
        },
        &expected_ext,
    )?;
    if chat_extensions_of(&minga_wire::hand::gui_agent_chat::GuiAgentChat { sections: all })
        != expected_ext
    {
        return Err("chat_extensions_of disagrees with the sections read one by one".to_string());
    }

    // A keyframe with no gui_agent_chat keeps the chat extensions.
    let frame = script.keyframe(vec![theme(2)]);
    script.applies_with_extensions(
        "a keyframe without gui_agent_chat",
        &frame,
        Conversation {
            chat: expected_chat,
            ..Conversation::default()
        },
        &expected_ext,
    )?;

    // A chat with only a header resets 0x14 to 0x17 to their defaults.
    let frame = script.delta(vec![chat_command(vec![visible_header(5)])]);
    script.applies_with_extensions(
        "a chat with only a header",
        &frame,
        Conversation {
            chat: Chat {
                visible: true,
                status: 5,
                ..Chat::default()
            },
            ..Conversation::default()
        },
        &ChatExtensions::default(),
    )?;

    // Repeated 0x14 to 0x17: the last one wins, and PaneLabel focused == 0 becomes Some(false).
    let options_first = vec![ThinkingOption {
        level: b"low".to_vec(),
        label: b"Low".to_vec(),
    }];
    let options_last = vec![
        ThinkingOption {
            level: b"medium".to_vec(),
            label: b"Medium".to_vec(),
        },
        ThinkingOption {
            level: b"high".to_vec(),
            label: b"High".to_vec(),
        },
    ];
    let repeated_sections = vec![
        visible_header(1),
        AgentChatSection::PendingModelChange(GuiAgentChatPendingModelChange {
            label: b"Next: old".to_vec(),
        }),
        AgentChatSection::ThinkingOptions(GuiAgentChatThinkingOptions {
            options: options_first,
        }),
        AgentChatSection::PaneLabel(GuiAgentChatPaneLabel { focused: 1 }),
        AgentChatSection::ModelPill(GuiAgentChatModelPill {
            label: b"Old pill".to_vec(),
        }),
        AgentChatSection::PendingModelChange(GuiAgentChatPendingModelChange {
            label: b"Next: Sonnet".to_vec(),
        }),
        AgentChatSection::ThinkingOptions(GuiAgentChatThinkingOptions {
            options: options_last.clone(),
        }),
        AgentChatSection::PaneLabel(GuiAgentChatPaneLabel { focused: 0 }),
        AgentChatSection::ModelPill(GuiAgentChatModelPill {
            label: "Sonnet 5 · High".as_bytes().to_vec(),
        }),
    ];
    let repeated_ext = ChatExtensions {
        pending_model_change: b"Next: Sonnet".to_vec(),
        thinking_options: options_last,
        pane_label: Some(false),
        model_pill: "Sonnet 5 · High".as_bytes().to_vec(),
    };
    let frame = script.delta(vec![chat_command(repeated_sections)]);
    script.applies_with_extensions(
        "a chat with repeated 0x14 to 0x17",
        &frame,
        Conversation {
            chat: Chat {
                visible: true,
                status: 1,
                ..Chat::default()
            },
            ..Conversation::default()
        },
        &repeated_ext,
    )?;

    // A rejected frame carrying 0x14 to 0x17 leaves the held extensions untouched.
    let frame = script.delta(vec![
        chat_command(vec![
            visible_header(2),
            AgentChatSection::ModelPill(GuiAgentChatModelPill {
                label: b"Should not land".to_vec(),
            }),
        ]),
        transcript_command(append(99, false, 0, 0, Vec::new())),
    ]);
    script.rejects_keeping_extensions(
        "a desynced frame carrying a new model pill",
        &frame,
        FrameRejectionReason::TranscriptDesync,
        &repeated_ext,
    )?;

    // Any nonzero PaneLabel.focused byte means focused.
    let frame = script.delta(vec![chat_command(vec![
        visible_header(1),
        AgentChatSection::PaneLabel(GuiAgentChatPaneLabel { focused: 2 }),
    ])]);
    script.applies_with_extensions(
        "a pane label with focused byte 2",
        &frame,
        Conversation {
            chat: Chat {
                visible: true,
                status: 1,
                ..Chat::default()
            },
            ..Conversation::default()
        },
        &ChatExtensions {
            pane_label: Some(true),
            ..ChatExtensions::default()
        },
    )?;

    // A hidden chat clears 0x14 to 0x17 even when those sections are present.
    let frame = script.delta(vec![chat_command(vec![
        AgentChatSection::Header(GuiAgentChatHeader {
            visible: 0,
            status: 0,
        }),
        AgentChatSection::ModelPill(GuiAgentChatModelPill {
            label: b"Hidden pill".to_vec(),
        }),
        AgentChatSection::PaneLabel(GuiAgentChatPaneLabel { focused: 1 }),
    ])]);
    script.applies_with_extensions(
        "a hidden chat with 0x16 and 0x17",
        &frame,
        Conversation::default(),
        &ChatExtensions::default(),
    )
}

/// Protocol 108 `CompletionCandidate` `group` and `matches` and Protocol 109 `MessageBody::UserSentNow` (`0x10`) are preserved across full replaces, appends, and chat hides.
pub fn completion_candidate_group_and_matches_and_user_sent_now<M: ConversationProto109Model>()
-> Result<(), String> {
    let mut script = Script::<M>::new("completion_candidate_group_and_matches_and_user_sent_now")?;

    let completion = CompletionList {
        kind: CompletionTrigger::Slash,
        selected: 0,
        anchor_line: 1,
        anchor_col: 2,
        candidates: vec![
            CompletionCandidate {
                name: b"clear".to_vec(),
                detail: b"Clear conversation".to_vec(),
                id: b"/clear".to_vec(),
                tag: b"cmd".to_vec(),
                group: b"Conversation".to_vec(),
                matches: vec![0, 2, 4],
            },
            CompletionCandidate {
                name: b"help".to_vec(),
                detail: b"Show help".to_vec(),
                id: b"/help".to_vec(),
                tag: Vec::new(),
                group: Vec::new(),
                matches: Vec::new(),
            },
        ],
        note: b"+1 more".to_vec(),
    };
    let sent_zero = TranscriptMessage {
        id: 0,
        body: MessageBody::UserSentNow {
            text: b"steer id zero".to_vec(),
        },
    };
    let sent_two = TranscriptMessage {
        id: 2,
        body: MessageBody::UserSentNow {
            text: b"steer two".to_vec(),
        },
    };
    let initial = vec![user(1, "hello"), sent_zero.clone(), sent_two.clone()];
    let frame = script.keyframe(vec![
        chat_command(vec![
            visible_header(1),
            AgentChatSection::Completion(PromptCompletion::Visible(completion.clone())),
        ]),
        transcript_command(full_replace(7, false, initial)),
    ]);
    script.applies_with_extensions(
        "completion with group/matches and transcript with UserSentNow",
        &frame,
        Conversation {
            chat: Chat {
                visible: true,
                status: 1,
                completion: Some(completion.clone()),
                ..Chat::default()
            },
            transcript: seeded(
                7,
                false,
                vec![user(1, "hello"), sent_zero.clone(), sent_two],
            ),
            peek: None,
        },
        &ChatExtensions::default(),
    )?;

    // Append patches id 2 and adds id 3, both UserSentNow.
    let patched_two = TranscriptMessage {
        id: 2,
        body: MessageBody::UserSentNow {
            text: b"steer two edited".to_vec(),
        },
    };
    let added_three = TranscriptMessage {
        id: 3,
        body: MessageBody::UserSentNow {
            text: b"steer three".to_vec(),
        },
    };
    let frame = script.delta(vec![transcript_command(append(
        7,
        false,
        0,
        2,
        vec![patched_two.clone(), added_three.clone()],
    ))]);
    script.applies_with_extensions(
        "an append of UserSentNow messages",
        &frame,
        Conversation {
            chat: Chat {
                visible: true,
                status: 1,
                completion: Some(completion),
                ..Chat::default()
            },
            transcript: seeded(
                7,
                false,
                vec![user(1, "hello"), sent_zero, patched_two, added_three],
            ),
            peek: None,
        },
        &ChatExtensions::default(),
    )
}

/// Every rule test with its name, for a caller that wants to know which ones a model fails.
pub fn all<M: ConversationModel>() -> Vec<(&'static str, Result<(), String>)> {
    vec![
        (
            "full_replace_sets_the_transcript",
            full_replace_sets_the_transcript::<M>(),
        ),
        (
            "append_patches_trims_and_truncates",
            append_patches_trims_and_truncates::<M>(),
        ),
        (
            "desynced_append_rejects_the_frame",
            desynced_append_rejects_the_frame::<M>(),
        ),
        (
            "a_frame_that_fails_keeps_no_conversation_change",
            a_frame_that_fails_keeps_no_conversation_change::<M>(),
        ),
        (
            "a_hidden_chat_drops_the_transcript",
            a_hidden_chat_drops_the_transcript::<M>(),
        ),
        (
            "a_keyframe_keeps_the_transcript_and_drops_the_peek",
            a_keyframe_keeps_the_transcript_and_drops_the_peek::<M>(),
        ),
        (
            "the_peek_transcript_follows_its_pane",
            the_peek_transcript_follows_its_pane::<M>(),
        ),
        (
            "chat_sections_absent_and_repeated",
            chat_sections_absent_and_repeated::<M>(),
        ),
        (
            "refused_conversation_values_reject_the_frame",
            refused_conversation_values_reject_the_frame::<M>(),
        ),
    ]
}

/// Every Protocol 107 to 109 rule test with its name.
pub fn all_proto_109<M: ConversationProto109Model>() -> Vec<(&'static str, Result<(), String>)> {
    vec![
        (
            "chat_extensions_absent_and_repeated",
            chat_extensions_absent_and_repeated::<M>(),
        ),
        (
            "completion_candidate_group_and_matches_and_user_sent_now",
            completion_candidate_group_and_matches_and_user_sent_now::<M>(),
        ),
    ]
}

/// Expands to the Protocol 107 to 109 extension tests for a model that implements `ConversationProto109Model`.
///
/// Put this beside `conversation_model_tests!` once `minga-model` stores sections `0x14` to `0x17`, `CompletionCandidate.group`/`matches`, and `MessageBody::UserSentNow`.
///
/// ```ignore
/// minga_reference::conversation_109_model_tests!(minga_model::Model);
/// ```
#[macro_export]
macro_rules! conversation_109_model_tests {
    ($model:ty) => {
        mod agent_conversation_109 {
            #[allow(unused_imports)]
            use super::*;

            fn holds(result: ::std::result::Result<(), ::std::string::String>) {
                if let Err(problem) = result {
                    panic!("{problem}");
                }
            }

            #[test]
            fn chat_extensions_absent_and_repeated() {
                holds($crate::conversation_rules::chat_extensions_absent_and_repeated::<$model>());
            }

            #[test]
            fn completion_candidate_group_and_matches_and_user_sent_now() {
                holds($crate::conversation_rules::completion_candidate_group_and_matches_and_user_sent_now::<$model>());
            }

            #[test]
            fn matches_the_reference_on_generated_conversation_109_frames() {
                $crate::harness::assert_conversation_109_matches_reference::<$model>();
            }
        }
    };
}

/// Expands to the agent conversation's test suite for one model type: one `#[test]` per rule in this module, the generated comparison with the reference, and the corpus replay with the conversation compared.
///
/// The tests sit in a module of their own, `agent_conversation`, so the macro can be used beside `frame_model_tests!` in one file.
///
/// ```ignore
/// minga_reference::conversation_model_tests!(minga_model::Model);
/// ```
#[macro_export]
macro_rules! conversation_model_tests {
    ($model:ty) => {
        mod agent_conversation {
            #[allow(unused_imports)]
            use super::*;

            fn holds(result: ::std::result::Result<(), ::std::string::String>) {
                if let Err(problem) = result {
                    panic!("{problem}");
                }
            }

            #[test]
            fn full_replace_sets_the_transcript() {
                holds($crate::conversation_rules::full_replace_sets_the_transcript::<$model>());
            }

            #[test]
            fn append_patches_trims_and_truncates() {
                holds($crate::conversation_rules::append_patches_trims_and_truncates::<$model>());
            }

            #[test]
            fn desynced_append_rejects_the_frame() {
                holds($crate::conversation_rules::desynced_append_rejects_the_frame::<$model>());
            }

            #[test]
            fn a_frame_that_fails_keeps_no_conversation_change() {
                holds($crate::conversation_rules::a_frame_that_fails_keeps_no_conversation_change::<
                    $model,
                >());
            }

            #[test]
            fn a_hidden_chat_drops_the_transcript() {
                holds($crate::conversation_rules::a_hidden_chat_drops_the_transcript::<$model>());
            }

            #[test]
            fn a_keyframe_keeps_the_transcript_and_drops_the_peek() {
                holds($crate::conversation_rules::a_keyframe_keeps_the_transcript_and_drops_the_peek::<
                    $model,
                >());
            }

            #[test]
            fn the_peek_transcript_follows_its_pane() {
                holds($crate::conversation_rules::the_peek_transcript_follows_its_pane::<$model>());
            }

            #[test]
            fn chat_sections_absent_and_repeated() {
                holds($crate::conversation_rules::chat_sections_absent_and_repeated::<$model>());
            }

            #[test]
            fn refused_conversation_values_reject_the_frame() {
                holds($crate::conversation_rules::refused_conversation_values_reject_the_frame::<
                    $model,
                >());
            }

            #[test]
            fn matches_the_reference_on_generated_conversation_frames() {
                $crate::harness::assert_conversation_matches_reference::<$model>();
            }

            #[test]
            fn replays_the_conformance_corpus_with_the_conversation() {
                $crate::corpus::assert_replays_conversation::<$model>();
            }
        }
    };
}
