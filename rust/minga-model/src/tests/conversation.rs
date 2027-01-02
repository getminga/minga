//! The agent conversation as the committed model holds it: what the neutral comparison cannot see, which is whether a rejected frame leaves the very same transcript in place and whether a reader's older `Committed` keeps its own, and the UTF-8 rule the reference leaves undecided (`crate::pure::conversation_text`).

use std::sync::Arc;

use minga_reference::generate_conversation::{
    append, chat_command, full_replace, peek_command, peek_transcript_command, question, section,
    transcript_command, user, visible_header,
};
use minga_wire::Command;
use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::generated::messages::{
    AgentTranscriptEntryDetails, GuiAgentChatModelPill, GuiAgentChatPaneLabel,
    GuiAgentChatPendingModelChange, GuiAgentChatReplyChrome, GuiAgentChatStopKeyHint,
    GuiAgentChatThinkingOptions, GuiAgentChatTranscriptFocus, GuiAgentTranscriptDetails,
    ThinkingOption,
};
use minga_wire::hand::agent_conversation::{MessageBody, StyledLine, StyledRun, TranscriptMessage};
use minga_wire::hand::gui_agent_chat::{
    AgentChatSection, ChatPrompt, CompletionTrigger, PromptCompletion,
};

use super::{applied, apply, delta, keyframe, rejected};
use crate::model::Model;

const EPOCH: u32 = 3;

/// A model at frame 1 with a visible chat and a transcript of two messages.
fn model_with_transcript() -> Model {
    let mut model = Model::new();
    applied(apply(
        &mut model,
        &keyframe(
            1,
            vec![
                chat_command(vec![visible_header(1)]),
                transcript_command(full_replace(
                    EPOCH,
                    false,
                    vec![user(1, "hello"), user(2, "hi")],
                )),
            ],
        ),
    ));
    model
}

#[test]
fn a_desynced_append_leaves_the_conversation_and_the_recovery_keyframe_applies() {
    let mut model = model_with_transcript();
    let before = model.committed().clone();

    // The first update fits and the second does not, so the frame keeps neither.
    let reason = rejected(apply(
        &mut model,
        &delta(
            2,
            vec![
                transcript_command(append(EPOCH, false, 0, 1, vec![user(2, "hi there")])),
                transcript_command(append(EPOCH + 1, false, 0, 2, vec![user(3, "late")])),
            ],
        ),
    ));
    assert_eq!(reason, FrameRejectionReason::TranscriptDesync);
    assert_eq!(model.committed().conversation(), before.conversation());
    assert_eq!(model.committed().identity(), before.identity());
    let held = before.conversation().transcript().messages();
    let now = model.committed().conversation().transcript().messages();
    assert!(
        held.iter().zip(now.iter()).all(|(a, b)| Arc::ptr_eq(a, b)),
        "a rejected frame put new messages in place"
    );

    // The BEAM recovers with a keyframe whose full replace fits whatever is held.
    applied(apply(
        &mut model,
        &keyframe(
            3,
            vec![
                chat_command(vec![visible_header(1)]),
                transcript_command(full_replace(EPOCH + 1, true, vec![user(5, "again")])),
            ],
        ),
    ));
    let transcript = model.committed().conversation().transcript();
    assert!(transcript.seeded());
    assert_eq!(transcript.epoch(), EPOCH + 1);
    assert!(transcript.truncated());
    assert_eq!(transcript.messages().len(), 1);
    assert_eq!(*transcript.messages()[0], user(5, "again"));
}

#[test]
fn a_reader_keeps_the_transcript_it_holds() {
    let mut model = model_with_transcript();
    let reader = model.committed().clone();
    applied(apply(
        &mut model,
        &delta(
            2,
            vec![transcript_command(append(
                EPOCH,
                false,
                0,
                1,
                vec![user(2, "hi there")],
            ))],
        ),
    ));
    assert_eq!(
        *reader.conversation().transcript().messages()[1],
        user(2, "hi")
    );
    assert_eq!(
        *model.committed().conversation().transcript().messages()[1],
        user(2, "hi there")
    );
    assert!(Arc::ptr_eq(
        &reader.conversation().transcript().messages()[0],
        &model.committed().conversation().transcript().messages()[0],
    ));
}

/// A message whose text is not UTF-8 refuses the update, wherever in the body the text sits, and the frame is `decode_failure` with nothing changed, as on macOS (`crate::pure::conversation_text`).
#[test]
fn a_transcript_string_that_is_not_utf8_refuses_the_frame() {
    let link = TranscriptMessage {
        id: 9,
        body: MessageBody::StyledAssistant {
            lines: vec![StyledLine {
                runs: vec![StyledRun {
                    text: b"docs".to_vec(),
                    fg: 0,
                    bg: 0,
                    flags: 0x08,
                    url: Some(b"https://example.com/".to_vec()),
                }],
            }],
        },
    };
    let mut bad_url = link.clone();
    if let MessageBody::StyledAssistant { lines } = &mut bad_url.body {
        lines[0].runs[0].url = Some(b"https://example.com/\xFF\xFE".to_vec());
    }
    let bad_text = TranscriptMessage {
        id: 3,
        body: MessageBody::User {
            text: b"caf\xE9".to_vec(),
        },
    };
    let bad_sent_now = TranscriptMessage {
        id: 4,
        body: MessageBody::UserSentNow {
            text: b"steer \xFF".to_vec(),
        },
    };
    for (what, message) in [
        ("user text", bad_text),
        ("user sent now text", bad_sent_now),
        ("a link url", bad_url),
    ] {
        let mut model = model_with_transcript();
        let before = model.committed().clone();
        let reason = rejected(apply(
            &mut model,
            &delta(
                2,
                vec![transcript_command(append(
                    EPOCH,
                    false,
                    0,
                    2,
                    vec![message],
                ))],
            ),
        ));
        assert_eq!(reason, FrameRejectionReason::DecodeFailure, "{what}");
        assert_eq!(
            model.committed().conversation(),
            before.conversation(),
            "{what}"
        );
        assert_eq!(model.committed().identity(), before.identity(), "{what}");
    }

    // Valid UTF-8 with a leading byte order mark is held exactly as sent.
    let mut model = model_with_transcript();
    let marked = TranscriptMessage {
        id: 3,
        body: MessageBody::User {
            text: b"\xEF\xBB\xBFhello".to_vec(),
        },
    };
    let sent_now = TranscriptMessage {
        id: 0,
        body: MessageBody::UserSentNow {
            text: b"\xEF\xBB\xBFsteer now".to_vec(),
        },
    };
    applied(apply(
        &mut model,
        &delta(
            2,
            vec![transcript_command(append(
                EPOCH,
                false,
                0,
                2,
                vec![marked.clone(), sent_now.clone()],
            ))],
        ),
    ));
    assert_eq!(
        *model.committed().conversation().transcript().messages()[2],
        marked
    );
    assert_eq!(
        *model.committed().conversation().transcript().messages()[3],
        sent_now
    );
}

/// A chat string macOS requires to be UTF-8 refuses the frame, visible chat or not (`crate::pure::conversation_text`).
#[test]
fn a_required_chat_string_that_is_not_utf8_refuses_the_frame() {
    let mut card = question(0);
    card.prompt = b"which one? \xC3".to_vec();
    for header in [
        visible_header(1),
        AgentChatSection::Header(Default::default()),
    ] {
        let mut model = model_with_transcript();
        let before = model.committed().clone();
        let reason = rejected(apply(
            &mut model,
            &delta(
                2,
                vec![chat_command(vec![
                    header,
                    AgentChatSection::PendingQuestion(card.clone()),
                ])],
            ),
        ));
        assert_eq!(reason, FrameRejectionReason::DecodeFailure);
        assert_eq!(model.committed().conversation(), before.conversation());
    }

    // The same card with valid text applies.
    let mut model = model_with_transcript();
    applied(apply(
        &mut model,
        &delta(
            2,
            vec![chat_command(vec![
                visible_header(1),
                AgentChatSection::PendingQuestion(question(0)),
            ])],
        ),
    ));
    assert_eq!(
        model.committed().conversation().chat().question,
        Some(question(0))
    );
}

/// The model, prompt, thinking level and completion fields are held as sent when they are not UTF-8, and the frame applies: a refused frame would be answered with a keyframe carrying the same bytes.
#[test]
fn a_chat_string_that_is_not_utf8_is_held_as_sent() {
    let mut model = model_with_transcript();
    let AgentChatSection::Completion(PromptCompletion::Visible(mut completion)) = section(0x07, 1)
    else {
        panic!("section(0x07, 1) is not a visible completion");
    };
    completion.kind = CompletionTrigger::Slash;
    completion.selected = 0;
    completion.anchor_line = 0;
    completion.anchor_col = 0;
    completion.candidates[0].name = b"/hel\xFFp".to_vec();
    completion.candidates[0].detail = b"show help".to_vec();
    completion.candidates[0].id = b"help".to_vec();
    completion.candidates[0].tag = Vec::new();
    completion.candidates[0].group = b"Commands \xFF".to_vec();
    completion.candidates[0].matches = vec![0, 2, 3];
    completion.note = b"\xFE".to_vec();
    applied(apply(
        &mut model,
        &delta(
            2,
            vec![chat_command(vec![
                visible_header(1),
                AgentChatSection::Model {
                    model: b"claude \xFF".to_vec(),
                },
                AgentChatSection::Thinking {
                    level: b"\xEF\xBB\xBFhigh".to_vec(),
                },
                AgentChatSection::Prompt(ChatPrompt {
                    prompt: b"\x80draft".to_vec(),
                    line_count: 2,
                    cursor_line: 1,
                    cursor_col: 3,
                    vim_mode: 1,
                    visible_rows: 2,
                }),
                AgentChatSection::Completion(PromptCompletion::Visible(completion)),
            ])],
        ),
    ));
    let chat = model.committed().conversation().chat();
    assert!(chat.visible);
    assert_eq!(chat.model, b"claude \xFF".to_vec());
    assert_eq!(
        chat.thinking_level,
        b"\xEF\xBB\xBFhigh".to_vec(),
        "valid text is kept as sent"
    );
    assert_eq!(chat.prompt.prompt, b"\x80draft".to_vec());
    assert_eq!(
        (
            chat.prompt.line_count,
            chat.prompt.cursor_line,
            chat.prompt.cursor_col
        ),
        (2, 1, 3),
        "the prompt's other fields are kept"
    );
    let completion = chat.completion.as_ref().expect("a visible completion");
    assert_eq!(completion.candidates[0].name, b"/hel\xFFp".to_vec());
    assert_eq!(completion.candidates[0].detail, b"show help".to_vec());
    assert_eq!(completion.candidates[0].group, b"Commands \xFF".to_vec());
    assert_eq!(completion.candidates[0].matches, vec![0, 2, 3]);
    assert_eq!(completion.note, b"\xFE".to_vec());
    // The transcript is untouched: a visible chat keeps it.
    assert_eq!(
        model
            .committed()
            .conversation()
            .transcript()
            .messages()
            .len(),
        2
    );
}

/// Protocol 107 to 109 chat sections (`0x14` to `0x17`) hold text that is not UTF-8 as sent, distinguish absent/unfocused/focused pane labels, and reset on hidden or omitted chat commands.
#[test]
fn proto_107_to_109_chat_sections_hold_text_as_sent_and_pane_label() {
    let mut model = model_with_transcript();
    assert_eq!(model.committed().conversation().chat().pane_label, None);
    assert!(
        model
            .committed()
            .conversation()
            .chat()
            .pending_model_change
            .is_empty()
    );
    assert!(
        model
            .committed()
            .conversation()
            .chat()
            .thinking_options
            .is_empty()
    );
    assert!(
        model
            .committed()
            .conversation()
            .chat()
            .model_pill
            .is_empty()
    );

    applied(apply(
        &mut model,
        &delta(
            2,
            vec![chat_command(vec![
                visible_header(1),
                AgentChatSection::PendingModelChange(GuiAgentChatPendingModelChange {
                    label: b"Next: \xFFSonnet".to_vec(),
                }),
                AgentChatSection::ThinkingOptions(GuiAgentChatThinkingOptions {
                    options: vec![
                        ThinkingOption {
                            level: b"low\xFF".to_vec(),
                            label: b"Low".to_vec(),
                        },
                        ThinkingOption {
                            level: b"\xEF\xBB\xBFhigh".to_vec(),
                            label: b"High \xC3".to_vec(),
                        },
                    ],
                }),
                AgentChatSection::PaneLabel(GuiAgentChatPaneLabel { focused: 0 }),
                AgentChatSection::ModelPill(GuiAgentChatModelPill {
                    label: b"\xEF\xBB\xBFSonnet 5".to_vec(),
                }),
            ])],
        ),
    ));

    let chat = model.committed().conversation().chat();
    assert_eq!(chat.pending_model_change, b"Next: \xFFSonnet".to_vec());
    assert_eq!(
        chat.thinking_options,
        vec![
            ThinkingOption {
                level: b"low\xFF".to_vec(),
                label: b"Low".to_vec(),
            },
            ThinkingOption {
                level: b"\xEF\xBB\xBFhigh".to_vec(),
                label: b"High \xC3".to_vec(),
            },
        ]
    );
    assert_eq!(chat.pane_label, Some(false));
    assert_eq!(chat.model_pill, b"\xEF\xBB\xBFSonnet 5".to_vec());

    // A keyframe without gui_agent_chat preserves them.
    applied(apply(&mut model, &keyframe(3, Vec::new())));
    let chat = model.committed().conversation().chat();
    assert_eq!(chat.pane_label, Some(false));
    assert_eq!(chat.model_pill, b"\xEF\xBB\xBFSonnet 5".to_vec());

    // A valid pending_model_change and a model_pill that is not UTF-8 are both held as sent, and nonzero focused is Some(true).
    applied(apply(
        &mut model,
        &delta(
            4,
            vec![chat_command(vec![
                visible_header(1),
                AgentChatSection::PendingModelChange(GuiAgentChatPendingModelChange {
                    label: b"Next: Opus".to_vec(),
                }),
                AgentChatSection::PaneLabel(GuiAgentChatPaneLabel { focused: 2 }),
                AgentChatSection::ModelPill(GuiAgentChatModelPill {
                    label: b"bad \xFE".to_vec(),
                }),
            ])],
        ),
    ));
    let chat = model.committed().conversation().chat();
    assert_eq!(chat.pending_model_change, b"Next: Opus".to_vec());
    assert!(chat.thinking_options.is_empty());
    assert_eq!(chat.pane_label, Some(true));
    assert_eq!(chat.model_pill, b"bad \xFE".to_vec());
}

/// The reply chrome (0x19) is held as sent: the clock anchor and the Review shortcut of the last section in a chat, a shortcut that is not UTF-8 never refuses the frame, and a chat without the section holds neither, so omitting it clears both (`docs/GUI_PROTOCOL.md` section 0x19).
#[test]
fn the_reply_chrome_is_held_as_sent_and_a_chat_without_it_clears_it() {
    let mut model = model_with_transcript();
    let reply = |started: u64, key: &[u8]| {
        AgentChatSection::ReplyChrome(GuiAgentChatReplyChrome {
            session_started_at_unix_ms: started,
            review_key: key.to_vec(),
        })
    };
    let held = |model: &Model| {
        let chat = model.committed().conversation().chat();
        (
            chat.session_started_at_unix_ms,
            chat.reply_review_key.clone(),
        )
    };
    assert_eq!(held(&model), (0, Vec::new()));

    applied(apply(
        &mut model,
        &delta(
            2,
            vec![chat_command(vec![
                visible_header(1),
                reply(1, b"SPC a r"),
                reply(1_800_000_000_000, b"SPC c r"),
            ])],
        ),
    ));
    assert_eq!(held(&model), (1_800_000_000_000, b"SPC c r".to_vec()));

    applied(apply(
        &mut model,
        &delta(
            3,
            vec![chat_command(vec![visible_header(1), reply(0, b"SPC \xFF")])],
        ),
    ));
    assert_eq!(held(&model), (0, b"SPC \xFF".to_vec()));

    applied(apply(
        &mut model,
        &delta(4, vec![chat_command(vec![visible_header(1)])]),
    ));
    assert_eq!(held(&model), (0, Vec::new()));
}

/// The stop key hint (0x1A) is held as sent, the last one in a chat wins, an empty one advertises none, and a hint that is not UTF-8 never refuses the frame. A chat without the section, or a hidden chat, holds none.
#[test]
fn the_stop_key_hint_is_held_as_sent_and_the_last_one_wins() {
    let mut model = model_with_transcript();
    assert!(
        model
            .committed()
            .conversation()
            .chat()
            .stop_key_hint
            .is_empty()
    );
    let hint =
        |key: &[u8]| AgentChatSection::StopKeyHint(GuiAgentChatStopKeyHint { key: key.to_vec() });

    applied(apply(
        &mut model,
        &delta(
            2,
            vec![chat_command(vec![
                visible_header(1),
                section(0x0C, 1),
                hint(b"Esc"),
                hint("\u{2318}.".as_bytes()),
            ])],
        ),
    ));
    let chat = model.committed().conversation().chat();
    assert!(chat.stop_target.is_some());
    assert_eq!(chat.stop_key_hint, "\u{2318}.".as_bytes().to_vec());

    applied(apply(
        &mut model,
        &delta(
            3,
            vec![chat_command(vec![visible_header(1), hint(b"\xFF.")])],
        ),
    ));
    assert_eq!(
        model.committed().conversation().chat().stop_key_hint,
        b"\xFF.".to_vec()
    );

    applied(apply(
        &mut model,
        &delta(
            4,
            vec![chat_command(vec![
                visible_header(1),
                hint(b"Esc"),
                hint(b""),
            ])],
        ),
    ));
    assert!(
        model
            .committed()
            .conversation()
            .chat()
            .stop_key_hint
            .is_empty()
    );

    applied(apply(
        &mut model,
        &delta(5, vec![chat_command(vec![visible_header(1), hint(b"Esc")])]),
    ));
    applied(apply(
        &mut model,
        &delta(6, vec![chat_command(vec![visible_header(1)])]),
    ));
    assert!(
        model
            .committed()
            .conversation()
            .chat()
            .stop_key_hint
            .is_empty()
    );
}

/// Section 0x1B (transcript_focus) decodes focused_block_index as two's-complement i32 (0xFFFFFFFF -> -1), decodes scroll_cmd/scroll_gen, defaults to (0, -1, 0, 0, 0, 0) when omitted, and clears when a subsequent chat omits 0x1B.
#[test]
fn transcript_focus_defaults_decodes_signed_block_index_and_clears_when_omitted() {
    let mut model = model_with_transcript();
    let held = |m: &Model| {
        let chat = m.committed().conversation().chat();
        (
            chat.focused_entry_id,
            chat.focused_block_index,
            chat.rail_toggle_entry_id,
            chat.rail_toggle_gen,
            chat.scroll_cmd,
            chat.scroll_gen,
        )
    };
    assert_eq!(held(&model), (0, -1, 0, 0, 0, 0));

    // Whole entry or activity rail: wire 0xFFFFFFFF -> -1.
    applied(apply(
        &mut model,
        &delta(
            2,
            vec![chat_command(vec![
                visible_header(1),
                AgentChatSection::TranscriptFocus(GuiAgentChatTranscriptFocus {
                    focused_entry_id: 12,
                    focused_block_index: u32::MAX,
                    rail_toggle_entry_id: 0,
                    rail_toggle_gen: 0,
                    scroll_cmd: 0,
                    scroll_gen: 0,
                }),
            ])],
        ),
    ));
    assert_eq!(held(&model), (12, -1, 0, 0, 0, 0));

    // Code block index >= 0 plus rail toggle signal and scroll command.
    applied(apply(
        &mut model,
        &delta(
            3,
            vec![chat_command(vec![
                visible_header(1),
                AgentChatSection::TranscriptFocus(GuiAgentChatTranscriptFocus {
                    focused_entry_id: 42,
                    focused_block_index: 2,
                    rail_toggle_entry_id: 17,
                    rail_toggle_gen: 3,
                    scroll_cmd: 1,
                    scroll_gen: 5,
                }),
            ])],
        ),
    ));
    assert_eq!(held(&model), (42, 2, 17, 3, 1, 5));

    // Subsequent chat omitting 0x1B clears all six fields to defaults.
    applied(apply(
        &mut model,
        &delta(4, vec![chat_command(vec![visible_header(1)])]),
    ));
    assert_eq!(held(&model), (0, -1, 0, 0, 0, 0));
}

#[test]
fn working_folder_stores_section_0x1c_and_clears_when_omitted() {
    use minga_wire::generated::enums::{AgentRemoteConnectionStatus, AgentWorkingFolderKind};
    use minga_wire::generated::messages::GuiAgentChatWorkingFolder;

    let mut model = model_with_transcript();
    assert_eq!(model.committed().conversation().chat().working_folder, None);

    let scratch = GuiAgentChatWorkingFolder {
        kind: AgentWorkingFolderKind::Scratch,
        label: b"Scratch".to_vec(),
        path: b"/tmp/scratch/s1".to_vec(),
        detail: b"Isolated scratch folder.".to_vec(),
        can_move: 1,
        remote_host: Vec::new(),
        remote_status: AgentRemoteConnectionStatus::Local,
    };
    applied(apply(
        &mut model,
        &delta(
            2,
            vec![chat_command(vec![
                visible_header(1),
                AgentChatSection::WorkingFolder(scratch.clone()),
            ])],
        ),
    ));
    assert_eq!(
        model.committed().conversation().chat().working_folder,
        Some(scratch)
    );

    applied(apply(
        &mut model,
        &delta(3, vec![chat_command(vec![visible_header(1)])]),
    ));
    assert_eq!(model.committed().conversation().chat().working_folder, None);
}

#[test]
fn send_error_recovery_stores_section_0x1d_and_clears_when_omitted() {
    use minga_wire::generated::enums::AgentSendErrorRecoveryKind;
    use minga_wire::generated::messages::GuiAgentChatSendErrorRecovery;

    let mut model = model_with_transcript();
    assert_eq!(
        model.committed().conversation().chat().send_error_recovery,
        None
    );

    let recovery = GuiAgentChatSendErrorRecovery {
        message_id: 5,
        offer: 99,
        kind: AgentSendErrorRecoveryKind::Retry,
        action_label: b"Retry".to_vec(),
        pending: 0,
    };
    applied(apply(
        &mut model,
        &delta(
            2,
            vec![chat_command(vec![
                visible_header(1),
                AgentChatSection::SendErrorRecovery(recovery.clone()),
            ])],
        ),
    ));
    assert_eq!(
        model.committed().conversation().chat().send_error_recovery,
        Some(recovery)
    );

    applied(apply(
        &mut model,
        &delta(3, vec![chat_command(vec![visible_header(1)])]),
    ));
    assert_eq!(
        model.committed().conversation().chat().send_error_recovery,
        None
    );
}

#[test]
fn send_error_recovery_rejects_invalid_utf8_action_label() {
    use minga_wire::generated::enums::AgentSendErrorRecoveryKind;
    use minga_wire::generated::messages::GuiAgentChatSendErrorRecovery;

    let mut model = model_with_transcript();
    let before = model.committed().clone();
    let invalid = GuiAgentChatSendErrorRecovery {
        message_id: 5,
        offer: 99,
        kind: AgentSendErrorRecoveryKind::Retry,
        action_label: vec![0xFF, 0xFE],
        pending: 0,
    };

    let reason = rejected(apply(
        &mut model,
        &delta(
            2,
            vec![chat_command(vec![
                visible_header(1),
                AgentChatSection::SendErrorRecovery(invalid),
            ])],
        ),
    ));
    assert_eq!(reason, FrameRejectionReason::DecodeFailure);
    assert_eq!(model.committed().conversation(), before.conversation());
}

fn detail(id: u32, filename: &[u8], stop_key: &[u8]) -> AgentTranscriptEntryDetails {
    AgentTranscriptEntryDetails {
        id,
        has_diff: 1,
        lines_added: 3,
        lines_removed: 0,
        edit_filename: filename.to_vec(),
        started_at_unix_ms: 1_700_000_000_000,
        stop_key: stop_key.to_vec(),
        ..AgentTranscriptEntryDetails::default()
    }
}

fn details_command(epoch: u32, entries: Vec<AgentTranscriptEntryDetails>) -> Command {
    Command::GuiAgentTranscriptDetails(GuiAgentTranscriptDetails { epoch, entries })
}

fn held_details(model: &Model) -> Vec<Option<AgentTranscriptEntryDetails>> {
    model
        .committed()
        .conversation()
        .transcript()
        .details()
        .iter()
        .map(|detail| detail.as_deref().cloned())
        .collect()
}

/// A details companion (0xB9) attaches each detail to the message of its id that the next transcript update emits, in order. An append keeps the details of the messages it keeps; a message it sends again has only what its own companion gives it. The filename and Stop key are held as sent, even when they are not UTF-8, and no detail value refuses the frame.
#[test]
fn transcript_details_attach_to_the_messages_their_update_emits() {
    let mut model = model_with_transcript();
    assert_eq!(held_details(&model), vec![None, None]);

    let odd = AgentTranscriptEntryDetails {
        has_diff: 2,
        ..detail(4, b"lib/caf\xC3.ex", b"\xFF.")
    };
    applied(apply(
        &mut model,
        &delta(
            2,
            vec![
                details_command(EPOCH, vec![detail(2, b"", b""), odd.clone()]),
                transcript_command(append(
                    EPOCH,
                    false,
                    0,
                    1,
                    vec![user(2, "hi"), user(3, "plain"), user(4, "edit")],
                )),
            ],
        ),
    ));
    assert_eq!(
        held_details(&model),
        vec![None, Some(detail(2, b"", b"")), None, Some(odd.clone())]
    );

    // A streaming patch keeps the first three messages and their details, and sends message 4 again with none.
    applied(apply(
        &mut model,
        &delta(
            3,
            vec![transcript_command(append(
                EPOCH,
                false,
                0,
                3,
                vec![user(4, "edit, again")],
            ))],
        ),
    ));
    assert_eq!(
        held_details(&model),
        vec![None, Some(detail(2, b"", b"")), None, None]
    );

    // A trimmed append keeps the details of what it keeps, and a full replace keeps none it did not send.
    applied(apply(
        &mut model,
        &delta(
            4,
            vec![transcript_command(append(EPOCH, false, 1, 3, vec![]))],
        ),
    ));
    assert_eq!(
        held_details(&model),
        vec![Some(detail(2, b"", b"")), None, None]
    );
    applied(apply(
        &mut model,
        &delta(
            5,
            vec![transcript_command(full_replace(
                EPOCH + 1,
                false,
                vec![user(2, "hi")],
            ))],
        ),
    ));
    assert_eq!(held_details(&model), vec![None]);
}

/// A companion of another epoch, or one naming a message its update does not emit (or emits out of order), does not describe that update, so the frame is `decode_failure` and nothing changes. A companion no update follows annotates nothing and the frame applies; a later companion replaces one still waiting.
#[test]
fn transcript_details_that_do_not_describe_their_update_refuse_the_frame() {
    let mut model = model_with_transcript();
    let before = model.committed().clone();
    let update = || {
        transcript_command(append(
            EPOCH,
            false,
            0,
            2,
            vec![user(3, "three"), user(4, "four")],
        ))
    };
    for companion in [
        details_command(EPOCH + 1, vec![detail(3, b"", b"")]),
        details_command(EPOCH, vec![detail(5, b"", b"")]),
        details_command(EPOCH, vec![detail(4, b"", b""), detail(3, b"", b"")]),
        details_command(EPOCH, vec![detail(1, b"", b"")]),
    ] {
        let reason = rejected(apply(&mut model, &delta(2, vec![companion, update()])));
        assert_eq!(reason, FrameRejectionReason::DecodeFailure);
        assert_eq!(model.committed().conversation(), before.conversation());
    }

    // An append that does not fit is transcript_desync whatever its companion says.
    let reason = rejected(apply(
        &mut model,
        &delta(
            2,
            vec![
                details_command(EPOCH, vec![detail(9, b"", b"")]),
                transcript_command(append(EPOCH, false, 0, 9, vec![])),
            ],
        ),
    ));
    assert_eq!(reason, FrameRejectionReason::TranscriptDesync);

    // A dangling companion annotates nothing.
    applied(apply(
        &mut model,
        &delta(
            2,
            vec![update(), details_command(EPOCH, vec![detail(3, b"", b"")])],
        ),
    ));
    assert_eq!(held_details(&model), vec![None, None, None, None]);

    // The later of two waiting companions annotates the update.
    applied(apply(
        &mut model,
        &delta(
            3,
            vec![
                details_command(EPOCH, vec![detail(9, b"", b"")]),
                details_command(EPOCH, vec![detail(4, b"x", b"")]),
                transcript_command(append(EPOCH, false, 0, 3, vec![user(4, "four")])),
            ],
        ),
    ));
    assert_eq!(
        held_details(&model),
        vec![None, None, None, Some(detail(4, b"x", b""))]
    );
}

/// The peek's child transcript takes a companion the same way as the main transcript.
#[test]
fn a_peek_transcript_takes_its_details_companion() {
    let mut model = model_with_transcript();
    applied(apply(
        &mut model,
        &delta(
            2,
            vec![
                peek_command(Some("child")),
                details_command(7, vec![detail(8, b"a.ex", b"")]),
                peek_transcript_command(full_replace(7, false, vec![user(8, "child")])),
            ],
        ),
    ));
    let peek = model
        .committed()
        .conversation()
        .peek()
        .expect("an open peek");
    let held: Vec<_> = peek
        .transcript()
        .details()
        .iter()
        .map(|detail| detail.as_deref().cloned())
        .collect();
    assert_eq!(held, vec![Some(detail(8, b"a.ex", b""))]);
    assert_eq!(held_details(&model), vec![None, None]);
}

#[test]
fn stopping_stores_section_0x1e_and_clears_when_omitted() {
    use minga_wire::generated::messages::GuiAgentChatStopping;

    let mut model = model_with_transcript();
    assert!(!model.committed().conversation().chat().stopping);

    applied(apply(
        &mut model,
        &delta(
            2,
            vec![chat_command(vec![
                visible_header(1),
                AgentChatSection::Stopping(GuiAgentChatStopping { pending: 1 }),
            ])],
        ),
    ));
    assert!(model.committed().conversation().chat().stopping);

    applied(apply(
        &mut model,
        &delta(3, vec![chat_command(vec![visible_header(1)])]),
    ));
    assert!(!model.committed().conversation().chat().stopping);
}

#[test]
fn draft_attachment_items_store_section_0x20_and_clear_when_omitted() {
    use minga_wire::generated::enums::DraftAttachmentKind;
    use minga_wire::generated::messages::{DraftAttachmentItem, GuiAgentChatDraftAttachmentItems};

    let mut model = model_with_transcript();
    assert!(
        model
            .committed()
            .conversation()
            .chat()
            .draft_attachment_items
            .is_empty()
    );

    let items = vec![DraftAttachmentItem {
        row_id: 1,
        kind: DraftAttachmentKind::File,
        label: b"notes.txt".to_vec(),
        byte_size: 42,
    }];
    applied(apply(
        &mut model,
        &delta(
            2,
            vec![chat_command(vec![
                visible_header(1),
                AgentChatSection::DraftAttachmentItems(GuiAgentChatDraftAttachmentItems {
                    items: items.clone(),
                }),
            ])],
        ),
    ));
    assert_eq!(
        model
            .committed()
            .conversation()
            .chat()
            .draft_attachment_items,
        items
    );

    applied(apply(
        &mut model,
        &delta(3, vec![chat_command(vec![visible_header(1)])]),
    ));
    assert!(
        model
            .committed()
            .conversation()
            .chat()
            .draft_attachment_items
            .is_empty()
    );
}

#[test]
fn model_routing_stores_section_0x1f_and_clears_when_omitted() {
    use minga_wire::generated::messages::GuiAgentChatModelRouting;

    let mut model = model_with_transcript();
    assert_eq!(model.committed().conversation().chat().model_routing, None);

    let routing = GuiAgentChatModelRouting {
        route_label: b"Anthropic Direct".to_vec(),
        credential_profile: b"API key".to_vec(),
        capabilities_label: b"Tools, vision".to_vec(),
        context_pressure_percent: 82,
        context_pressure_high: 1,
        session_details_hint: b"SPC m u".to_vec(),
    };
    applied(apply(
        &mut model,
        &delta(
            2,
            vec![chat_command(vec![
                visible_header(1),
                AgentChatSection::ModelRouting(routing.clone()),
            ])],
        ),
    ));
    assert_eq!(
        model.committed().conversation().chat().model_routing,
        Some(routing)
    );

    let unknown = GuiAgentChatModelRouting {
        route_label: b"OpenRouter".to_vec(),
        credential_profile: b"OAuth".to_vec(),
        capabilities_label: b"Tools".to_vec(),
        context_pressure_percent: 255,
        context_pressure_high: 0,
        session_details_hint: b"/usage".to_vec(),
    };
    applied(apply(
        &mut model,
        &delta(
            3,
            vec![chat_command(vec![
                visible_header(1),
                AgentChatSection::ModelRouting(unknown.clone()),
            ])],
        ),
    ));
    assert_eq!(
        model.committed().conversation().chat().model_routing,
        Some(unknown)
    );

    applied(apply(
        &mut model,
        &delta(4, vec![chat_command(vec![visible_header(1)])]),
    ));
    assert_eq!(model.committed().conversation().chat().model_routing, None);
}
