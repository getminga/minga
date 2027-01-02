//! Truncated, malformed and hand-built input for the agent conversation decoders. The golden fixtures check the values; these check that bad bytes become a `DecodeError` and never a panic.

use super::*;
use crate::codec::write_u32;
use crate::framing::split_commands;
use crate::generated::command::{Command, decode_command};
use crate::generated::opcodes::{
    GUI_AGENT_CHAT, GUI_AGENT_TRANSCRIPT, GUI_SUBAGENT_PEEK_TRANSCRIPT,
};
use crate::hand::gui_agent_chat::{self, AgentChatSection};
use crate::test_support::{Json, base64_decode, parse_json, repo_root};

const AGENT_OPCODES: [u8; 3] = [
    GUI_AGENT_CHAT,
    GUI_AGENT_TRANSCRIPT,
    GUI_SUBAGENT_PEEK_TRANSCRIPT,
];

/// Every `beam_to_frontend.json` fixture for the three agent conversation opcodes, as `(name, payload)`, except the ones listed as not decoded yet.
fn agent_fixtures() -> Vec<(String, Vec<u8>)> {
    let mut out = Vec::new();
    for fixture in crate::golden_tests::decoded_inbound_fixtures() {
        let opcode = fixture.get("opcode").and_then(Json::as_u64).unwrap() as u8;
        if AGENT_OPCODES.contains(&opcode) {
            let name = fixture.get("name").and_then(Json::as_str).unwrap();
            let payload = fixture.get("payload").and_then(Json::as_str).unwrap();
            out.push((name.to_string(), base64_decode(payload).unwrap()));
        }
    }
    // The 19 fixtures count the listed ones too, so listing a fixture does not change the total.
    let listed = crate::golden_tests::NOT_DECODED_YET
        .iter()
        .filter(|name| {
            name.split_once('.').is_some_and(|(message, _)| {
                [
                    "gui_agent_chat",
                    "gui_agent_transcript",
                    "gui_subagent_peek_transcript",
                ]
                .contains(&message)
            })
        })
        .count();
    assert!(
        out.len() + listed >= 19,
        "expected at least the 19 agent conversation fixtures, found {}",
        out.len() + listed
    );
    out
}

/// Decodes a command's body straight through its opcode's hand decoder, skipping the framing, so a cut body reaches the decoder.
fn decode_body(opcode: u8, body: &[u8]) -> Result<(), ErrorKind> {
    let mut cursor = Cursor::new(body);
    let result = match opcode {
        GUI_AGENT_CHAT => gui_agent_chat::decode(&mut cursor).map(|_| ()),
        _ => decode_transcript(&mut cursor).map(|_| ()),
    };
    match result {
        Ok(()) if opcode != GUI_AGENT_CHAT && !cursor.is_at_end() => Err(ErrorKind::TrailingBytes),
        other => other,
    }
}

/// Where a command's body starts: after the opcode, and after the u32 length for the len32 transcripts.
fn body_start(opcode: u8) -> usize {
    if opcode == GUI_AGENT_CHAT { 1 } else { 5 }
}

#[test]
fn every_cut_of_every_fixture_is_a_decode_error() {
    for (name, payload) in agent_fixtures() {
        let opcode = payload[0];
        // The whole command, cut through the framing.
        for cut in 0..payload.len() {
            match decode_command(&payload[..cut], 0) {
                Err(e) => assert_ne!(e.kind, ErrorKind::NotDecodedYet, "{name} cut at {cut}"),
                Ok(_) => panic!("{name} cut at {cut} decoded"),
            }
        }
        // The body alone, cut at every length, so the decoder itself meets the end of its input.
        let body = &payload[body_start(opcode)..];
        assert_eq!(decode_body(opcode, body), Ok(()), "{name} whole body");
        for cut in 0..body.len() {
            match decode_body(opcode, &body[..cut]) {
                Err(kind) => assert_ne!(kind, ErrorKind::NotDecodedYet, "{name} body cut at {cut}"),
                Ok(()) => panic!("{name} body cut at {cut} decoded"),
            }
        }
    }
}

/// Every message body, cut at every length, reaches the body decoder. A cut that ends a tool call right after its auto-approval byte is a valid body with no preview, which the protocol allows; every other cut is an error.
#[test]
fn every_cut_of_every_message_body_is_a_decode_error_or_a_body_without_its_optional_preview() {
    let mut bodies = 0;
    for (name, payload) in agent_fixtures() {
        if payload[0] == GUI_AGENT_CHAT {
            continue;
        }
        for (start, end) in message_bodies(&payload[5..]) {
            let body = &payload[5 + start..5 + end];
            bodies += 1;
            for cut in 0..body.len() {
                let mut cursor = Cursor::new(&body[..cut]);
                match read_body(&mut cursor) {
                    Err(kind) => assert_ne!(kind, ErrorKind::NotDecodedYet),
                    Ok(decoded) => assert!(
                        cursor.is_at_end() && preview_left_out(&decoded),
                        "{name}: a body cut at {cut} of {} decoded as {decoded:?}",
                        body.len()
                    ),
                }
            }
        }
    }
    let any_transcript_not_decoded = crate::golden_tests::NOT_DECODED_YET.iter().any(|name| {
        name.starts_with("gui_agent_transcript.")
            || name.starts_with("gui_subagent_peek_transcript.")
    });
    if any_transcript_not_decoded {
        assert!(
            bodies > 0,
            "at least one transcript fixture remains decoded"
        );
    } else {
        assert!(
            bodies >= 34,
            "expected at least 34 message bodies across transcript fixtures, got {bodies}"
        );
    }
}

fn preview_left_out(body: &MessageBody) -> bool {
    let footer = match body {
        MessageBody::ToolCall(call)
        | MessageBody::ToolCallWithRetainedOutput { call, .. }
        | MessageBody::ToolCallWithFolderRecovery { call, .. }
        | MessageBody::ToolCallWithSource { call, .. } => &call.footer,
        MessageBody::StyledToolCall(call)
        | MessageBody::StyledToolCallWithRetainedOutput { call, .. }
        | MessageBody::StyledToolCallWithSource { call, .. } => &call.footer,
        // A thought cut right after its text is the pre-113 body, which has no duration.
        MessageBody::Thinking { .. } => return true,
        _ => return false,
    };
    footer.preview_kind == PreviewKind::Args && footer.preview_lines.is_empty()
}

/// The byte ranges of each message body in a transcript payload, read by hand from the documented layout.
fn message_bodies(payload: &[u8]) -> Vec<(usize, usize)> {
    let u32_at = |at: usize| u32::from_be_bytes(payload[at..at + 4].try_into().unwrap()) as usize;
    let mut at = if payload[1] == 0 { 7 } else { 15 };
    let count = u32_at(at);
    at += 4;
    let mut out = Vec::new();
    for _ in 0..count {
        let len = u32_at(at + 4);
        out.push((at + 8, at + 8 + len));
        at += 8 + len;
    }
    assert_eq!(at, payload.len());
    out
}

/// Every byte of every fixture, overwritten, decodes to a value or an error without panicking. The 93 KB long-run fixture is skipped: its bytes past the first few hundred are run text.
#[test]
fn a_corrupted_byte_anywhere_never_panics() {
    for (name, payload) in agent_fixtures() {
        if payload.len() > 16 * 1024 {
            continue;
        }
        let mut bytes = payload.clone();
        for at in 0..payload.len() {
            for value in [0x00, 0x01, 0x02, 0x7F, 0xFF, payload[at] ^ 0x80] {
                bytes[at] = value;
                if let Err(e) = decode_command(&bytes, 0) {
                    assert_ne!(e.kind, ErrorKind::NotDecodedYet, "{name} byte {at}");
                }
            }
            bytes[at] = payload[at];
        }
    }
}

// ── Hand-built transcripts ──────────────────────────────────────────────────

/// A full-replace `gui_agent_transcript` command holding `bodies` as messages 1, 2, ...
fn transcript_command(bodies: &[&[u8]]) -> Vec<u8> {
    let mut payload = vec![TRANSCRIPT_VERSION, 0];
    write_u32(&mut payload, 7);
    payload.push(0);
    write_u32(&mut payload, bodies.len() as u32);
    for (index, body) in bodies.iter().enumerate() {
        write_u32(&mut payload, index as u32 + 1);
        write_u32(&mut payload, body.len() as u32);
        payload.extend_from_slice(body);
    }
    let mut command = vec![GUI_AGENT_TRANSCRIPT];
    write_u32(&mut command, payload.len() as u32);
    command.extend_from_slice(&payload);
    command
}

fn decode_error(command: &[u8]) -> (ErrorKind, usize) {
    match decode_command(command, 0) {
        Err(e) => (e.kind, e.offset),
        Ok((command, _)) => panic!("decoded {command:?}"),
    }
}

fn user_body(text: &[u8]) -> Vec<u8> {
    let mut body = vec![0x01];
    write_u32(&mut body, text.len() as u32);
    body.extend_from_slice(text);
    body
}

/// A plain tool call body (0x04) with `tail` after its result: the auto-approval byte and whatever preview follows.
fn tool_call_body(tail: &[u8]) -> Vec<u8> {
    let mut body = vec![0x04, 1, 0, 0];
    write_u32(&mut body, 5);
    body.extend_from_slice(&[0, 1, b'n', 0, 0, 6, 0, 0]);
    write_u32(&mut body, 0);
    body.extend_from_slice(tail);
    body
}

#[test]
fn a_hand_built_transcript_decodes() {
    let command = transcript_command(&[&user_body(b"hi")]);
    let (decoded, end) = decode_command(&command, 0).unwrap();
    assert_eq!(end, command.len());
    let expected = Transcript {
        epoch: 7,
        truncated: false,
        update: TranscriptUpdate::FullReplace,
        messages: vec![TranscriptMessage {
            id: 1,
            body: MessageBody::User {
                text: b"hi".to_vec(),
            },
        }],
    };
    assert_eq!(decoded, Command::GuiAgentTranscript(expected));
}

#[test]
fn an_unknown_version_mode_or_body_type_is_an_unknown_enum_value() {
    let good = transcript_command(&[&user_body(b"hi")]);
    let mut version = good.clone();
    version[5] = 2;
    assert_eq!(decode_error(&version).0, ErrorKind::UnknownEnumValue);
    let mut mode = good.clone();
    mode[6] = 2;
    assert_eq!(decode_error(&mode).0, ErrorKind::UnknownEnumValue);
    let mut truncated = good.clone();
    truncated[11] = 2;
    assert_eq!(decode_error(&truncated).0, ErrorKind::UnknownEnumValue);
    let command = transcript_command(&[&[0x11]]);
    // The type byte is the first byte of the first body: opcode, length, 11 header bytes, id and body length.
    assert_eq!(
        decode_error(&command),
        (ErrorKind::UnknownEnumValue, 1 + 4 + 11 + 8 + 1)
    );
}

#[test]
fn a_body_with_a_byte_left_over_is_trailing_bytes_at_that_byte() {
    let mut body = user_body(b"hi");
    body.push(0xAA);
    let command = transcript_command(&[&body]);
    let at = 1 + 4 + 11 + 8 + body.len() - 1;
    assert_eq!(decode_error(&command), (ErrorKind::TrailingBytes, at));
}

#[test]
fn a_count_larger_than_the_bytes_left_is_refused_before_decoding() {
    let mut command = transcript_command(&[]);
    // Claim a billion messages in a payload with no room for one.
    command[12..16].copy_from_slice(&1_000_000_000u32.to_be_bytes());
    assert_eq!(decode_error(&command).0, ErrorKind::CountExceedsWindow);
}

#[test]
fn a_thinking_body_decodes_with_or_without_its_trailing_duration() {
    let text = b"hmm";
    let mut old_body = vec![0x03, 0, 0, 0, 0, 3];
    old_body.extend_from_slice(text);
    let mut new_body = old_body.clone();
    new_body.extend_from_slice(&4200u32.to_be_bytes());
    for (body, duration_ms) in [(&old_body, 0), (&new_body, 4200)] {
        let command = transcript_command(&[body]);
        let (decoded, _) = decode_command(&command, 0).unwrap();
        let Command::GuiAgentTranscript(transcript) = decoded else {
            panic!("{decoded:?}")
        };
        assert_eq!(
            transcript.messages[0].body,
            MessageBody::Thinking {
                collapsed: false,
                text: text.to_vec(),
                duration_ms,
            }
        );
    }
    // A duration cut short is an error, not an older body.
    let mut cut = old_body.clone();
    cut.extend_from_slice(&[0, 0]);
    assert_eq!(
        decode_error(&transcript_command(&[&cut])).0,
        ErrorKind::UnexpectedEnd
    );
    // Bytes past the duration are still trailing.
    let mut extra = new_body.clone();
    extra.push(0);
    assert_eq!(
        decode_error(&transcript_command(&[&extra])).0,
        ErrorKind::TrailingBytes
    );
}

#[test]
fn a_tool_call_without_its_optional_preview_reads_an_empty_args_preview() {
    let command = transcript_command(&[&tool_call_body(&[2])]);
    let (decoded, _) = decode_command(&command, 0).unwrap();
    let Command::GuiAgentTranscript(transcript) = decoded else {
        panic!("{decoded:?}")
    };
    let MessageBody::ToolCall(call) = &transcript.messages[0].body else {
        panic!("{transcript:?}")
    };
    assert_eq!(call.header.status, ToolStatus::Complete);
    assert_eq!(call.header.state, 6);
    assert_eq!(
        call.footer,
        ToolCallFooter {
            auto_approved: AutoApproval::Turn,
            preview_kind: PreviewKind::Args,
            preview_lines: Vec::new(),
        }
    );
    // A preview kind with no line count after it is cut short, not optional.
    let command = transcript_command(&[&tool_call_body(&[2, 1])]);
    assert_eq!(decode_error(&command).0, ErrorKind::UnexpectedEnd);
}

#[test]
fn an_unknown_tool_status_preview_kind_or_markdown_kind_is_refused() {
    let mut status = tool_call_body(&[0]);
    status[1] = 6;
    assert_eq!(
        decode_error(&transcript_command(&[&status])).0,
        ErrorKind::UnknownEnumValue
    );
    let preview = tool_call_body(&[0, 4, 0, 0]);
    assert_eq!(
        decode_error(&transcript_command(&[&preview])).0,
        ErrorKind::UnknownEnumValue
    );
    let markdown = [0x0A, 0, 1, 0, 0, 0, 1, 0x09, 0];
    assert_eq!(
        decode_error(&transcript_command(&[&markdown])).0,
        ErrorKind::UnknownEnumValue
    );
}

fn push_styled_run(
    out: &mut Vec<u8>,
    text: &[u8],
    fg: u32,
    bg: u32,
    flags: u8,
    url: Option<&[u8]>,
) {
    out.extend_from_slice(&(text.len() as u16).to_be_bytes());
    out.extend_from_slice(text);
    out.extend_from_slice(&[(fg >> 16) as u8, (fg >> 8) as u8, fg as u8]);
    out.extend_from_slice(&[(bg >> 16) as u8, (bg >> 8) as u8, bg as u8]);
    out.push(flags);
    if let Some(url) = url {
        out.extend_from_slice(&(url.len() as u16).to_be_bytes());
        out.extend_from_slice(url);
    }
}

type TestRun<'a> = (&'a [u8], u32, u32, u8, Option<&'a [u8]>);

fn push_cell(out: &mut Vec<u8>, runs: &[TestRun<'_>]) {
    out.extend_from_slice(&(runs.len() as u16).to_be_bytes());
    for &(text, fg, bg, flags, url) in runs {
        push_styled_run(out, text, fg, bg, flags, url);
    }
}

#[test]
fn markdown_table_decodes_alignments_inline_runs_and_header_only_tables() {
    let mut body = vec![0x0A, 0, 1, 0, 0, 0, 42, 0x08, 0];
    body.push(3); // column_count
    body.extend_from_slice(&[1, 2, 3]); // left, center, right
    push_cell(&mut body, &[(b"Col A", 0, 0, 0x01, None)]);
    push_cell(&mut body, &[(b"Col B", 0, 0, 0x01, None)]);
    push_cell(&mut body, &[(b"Col C", 0, 0, 0x01, None)]);
    body.extend_from_slice(&0u16.to_be_bytes()); // header-only

    let (decoded, _) = decode_command(&transcript_command(&[&body]), 0).unwrap();
    let Command::GuiAgentTranscript(transcript) = decoded else {
        panic!("{decoded:?}")
    };
    let MessageBody::AssistantMarkdown { blocks } = &transcript.messages[0].body else {
        panic!("{transcript:?}")
    };
    assert_eq!(blocks.len(), 1);
    assert_eq!(blocks[0].block_id, 42);
    assert_eq!(
        blocks[0].content,
        MarkdownContent::Table {
            alignments: vec![
                TableAlignment::Left,
                TableAlignment::Center,
                TableAlignment::Right
            ],
            header: vec![
                StyledLine {
                    runs: vec![StyledRun {
                        text: b"Col A".to_vec(),
                        fg: 0,
                        bg: 0,
                        flags: 0x01,
                        url: None,
                    }]
                },
                StyledLine {
                    runs: vec![StyledRun {
                        text: b"Col B".to_vec(),
                        fg: 0,
                        bg: 0,
                        flags: 0x01,
                        url: None,
                    }]
                },
                StyledLine {
                    runs: vec![StyledRun {
                        text: b"Col C".to_vec(),
                        fg: 0,
                        bg: 0,
                        flags: 0x01,
                        url: None,
                    }]
                },
            ],
            rows: Vec::new(),
        }
    );

    // Add 1 body row containing bold, italic, code, and link runs.
    let mut with_rows = body.clone();
    let row_count_at = with_rows.len() - 2;
    with_rows[row_count_at..].copy_from_slice(&1u16.to_be_bytes());
    push_cell(&mut with_rows, &[(b"bold", 0, 0, 0x01, None)]);
    push_cell(
        &mut with_rows,
        &[
            (b"code", 0x98BE65, 0, 0x10, None),
            (b" it", 0, 0, 0x02, None),
        ],
    );
    push_cell(
        &mut with_rows,
        &[(
            b"docs",
            0x61AFEF,
            0,
            0x04 | 0x08,
            Some(b"https://example.com"),
        )],
    );
    let (decoded, _) = decode_command(&transcript_command(&[&with_rows]), 0).unwrap();
    let Command::GuiAgentTranscript(transcript) = decoded else {
        panic!("{decoded:?}")
    };
    let MessageBody::AssistantMarkdown { blocks } = &transcript.messages[0].body else {
        panic!("{transcript:?}")
    };
    let MarkdownContent::Table { rows, .. } = &blocks[0].content else {
        panic!("{blocks:?}")
    };
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].len(), 3);
    assert_eq!(
        rows[0][2].runs[0].url.as_deref(),
        Some(b"https://example.com".as_slice())
    );

    // Every cut of the encoded table fails cleanly.
    for cut in 0..with_rows.len() {
        assert!(
            decode_error(&transcript_command(&[&with_rows[..cut]])).0 != ErrorKind::NotDecodedYet
        );
    }
    // Trailing byte fails.
    let mut trailing = with_rows.clone();
    trailing.push(0xFF);
    assert_eq!(
        decode_error(&transcript_command(&[&trailing])).0,
        ErrorKind::TrailingBytes
    );
}

#[test]
fn markdown_table_rejects_invalid_column_counts_and_alignments() {
    let zero_cols = [0x0A, 0, 1, 0, 0, 0, 1, 0x08, 0, 0];
    assert_eq!(
        decode_error(&transcript_command(&[&zero_cols])).0,
        ErrorKind::UnknownEnumValue
    );

    let too_many_cols = [0x0A, 0, 1, 0, 0, 0, 1, 0x08, 0, 65];
    assert_eq!(
        decode_error(&transcript_command(&[&too_many_cols])).0,
        ErrorKind::UnknownEnumValue
    );

    let bad_alignment = [0x0A, 0, 1, 0, 0, 0, 1, 0x08, 0, 1, 4, 0, 0, 0, 0];
    assert_eq!(
        decode_error(&transcript_command(&[&bad_alignment])).0,
        ErrorKind::UnknownEnumValue
    );

    // 4 columns * (1 header + 256 body rows) = 1028 cells > MAX_TABLE_CELLS (1024).
    let mut too_many_cells = vec![0x0A, 0, 1, 0, 0, 0, 1, 0x08, 0, 4, 0, 0, 0, 0];
    for _ in 0..4 {
        too_many_cells.extend_from_slice(&0u16.to_be_bytes());
    }
    too_many_cells.extend_from_slice(&256u16.to_be_bytes());
    assert_eq!(
        decode_error(&transcript_command(&[&too_many_cells])).0,
        ErrorKind::CountExceedsWindow
    );
}

// ── Hand-built chats ────────────────────────────────────────────────────────

fn chat_command(sections: &[(u8, &[u8])]) -> Vec<u8> {
    let mut command = vec![GUI_AGENT_CHAT, sections.len() as u8];
    for (id, body) in sections {
        command.push(*id);
        command.extend_from_slice(&(body.len() as u16).to_be_bytes());
        command.extend_from_slice(body);
    }
    command
}

fn chat_sections(command: &[u8]) -> Vec<AgentChatSection> {
    match decode_command(command, 0) {
        Ok((Command::GuiAgentChat(chat), end)) => {
            assert_eq!(end, command.len());
            chat.sections
        }
        other => panic!("{other:?}"),
    }
}

#[test]
fn chat_sections_keep_wire_order_repeats_and_skip_unknown_ids() {
    let stop = [0, 1, b's', 0, 1, b'r'];
    let command = chat_command(&[
        (0x09, &[1]),
        (0x42, &[9, 9, 9]),
        (0x0C, &stop),
        (0x0C, &stop),
    ]);
    let sections = chat_sections(&command);
    let ids: Vec<u8> = sections.iter().map(AgentChatSection::id).collect();
    assert_eq!(ids, vec![0x09, 0x0C, 0x0C]);
    assert_eq!(sections[0], AgentChatSection::InputFocused(true));
    assert!(chat_sections(&chat_command(&[])).is_empty());
}

#[test]
fn a_chat_section_with_a_byte_left_over_or_a_bad_flag_is_refused() {
    let command = chat_command(&[(0x09, &[1, 0])]);
    assert_eq!(decode_error(&command), (ErrorKind::TrailingBytes, 6));
    let command = chat_command(&[(0x09, &[2])]);
    assert_eq!(decode_error(&command).0, ErrorKind::UnknownEnumValue);
    // A generated section decoder does not check its end itself; the chat decoder does.
    let command = chat_command(&[(0x01, &[1, 0, 0])]);
    assert_eq!(decode_error(&command).0, ErrorKind::TrailingBytes);
    let command = chat_command(&[(0x07, &[1, 2, 0, 0, 0, 0, 0, 0, 0, 0])]);
    assert_eq!(decode_error(&command).0, ErrorKind::UnknownEnumValue);
}

#[test]
fn an_unknown_lifecycle_kind_or_remedy_is_refused_at_its_byte() {
    // kind, reason "ab", remedy, then four empty string16s.
    let lifecycle =
        |kind: u8, remedy: u8| vec![kind, 0, 2, b'a', b'b', remedy, 0, 0, 0, 0, 0, 0, 0, 0];
    let good = chat_sections(&chat_command(&[(0x0F, &lifecycle(2, 2))]));
    let AgentChatSection::Lifecycle(decoded) = &good[0] else {
        panic!("{good:?}")
    };
    assert_eq!(decoded.kind, gui_agent_chat::LifecycleKind::Failed);
    assert_eq!(
        decoded.remedy,
        gui_agent_chat::LifecycleRemedy::SetUpProvider
    );
    // The section body starts at byte 5: opcode, count, id and a u16 length.
    let remote = chat_sections(&chat_command(&[(0x0F, &lifecycle(4, 0))]));
    let AgentChatSection::Lifecycle(saved) = &remote[0] else {
        panic!("{remote:?}")
    };
    assert_eq!(saved.kind, gui_agent_chat::LifecycleKind::Disconnected);
    assert_eq!(saved.remedy, gui_agent_chat::LifecycleRemedy::None);
    for kind in [0, 5, 0xFF] {
        let command = chat_command(&[(0x0F, &lifecycle(kind, 0))]);
        assert_eq!(decode_error(&command), (ErrorKind::UnknownEnumValue, 5));
    }
    for remedy in [3, 0xFF] {
        let command = chat_command(&[(0x0F, &lifecycle(1, remedy))]);
        assert_eq!(decode_error(&command), (ErrorKind::UnknownEnumValue, 10));
    }
}

#[test]
fn a_chat_after_another_command_in_the_packet_decodes_where_it_starts() {
    let mut packet = transcript_command(&[]);
    let start = packet.len();
    packet.extend_from_slice(&chat_command(&[(0x09, &[0])]));
    let (decoded, end) = decode_command(&packet, start).unwrap();
    assert_eq!(end, packet.len());
    let Command::GuiAgentChat(chat) = decoded else {
        panic!("{decoded:?}")
    };
    assert_eq!(chat.sections, vec![AgentChatSection::InputFocused(false)]);
}

#[test]
fn proto_107_to_109_sections_completion_matches_and_user_sent_now_decode() {
    use crate::generated::messages::{
        GuiAgentChatModelPill, GuiAgentChatPaneLabel, GuiAgentChatPendingModelChange,
        GuiAgentChatThinkingOptions, ThinkingOption,
    };

    // 0x10 user_sent_now in gui_agent_transcript.
    let mut sent_now = vec![0x10];
    write_u32(&mut sent_now, 5);
    sent_now.extend_from_slice(b"steer");
    let command = transcript_command(&[&sent_now]);
    let (decoded, end) = decode_command(&command, 0).unwrap();
    assert_eq!(end, command.len());
    let Command::GuiAgentTranscript(transcript) = decoded else {
        panic!("{decoded:?}")
    };
    assert_eq!(
        transcript.messages[0].body,
        MessageBody::UserSentNow {
            text: b"steer".to_vec(),
        }
    );

    // 0x14 to 0x17 and 0x07 group + matches in gui_agent_chat.
    let completion_body = [
        1, // visible
        1, // slash
        0, // selected
        0, 1, // anchor_line
        0, 2, // anchor_col
        1, // candidate count
        0, 4, b'h', b'e', b'l', b'p', // name
        0, 2, b'd', b'o', // detail
        0, 5, b'/', b'h', b'e', b'l', b'p', // id
        0, 0, // tag
        0, 3, b'N', b'a', b'v', // group
        2, 0, 0, 0, 3, // matches: [0, 3]
        0, 0, // note
    ];
    let pending_body = [0, 4, b'n', b'e', b'x', b't'];
    let thinking_body = [1, 0, 3, b'l', b'o', b'w', 0, 3, b'L', b'o', b'w'];
    let pane_body = [1];
    let pill_body = [0, 6, b'S', b'o', b'n', b'n', b'e', b't'];
    let sections = chat_sections(&chat_command(&[
        (0x07, &completion_body),
        (0x14, &pending_body),
        (0x15, &thinking_body),
        (0x16, &pane_body),
        (0x17, &pill_body),
    ]));
    assert_eq!(
        sections,
        vec![
            AgentChatSection::Completion(gui_agent_chat::PromptCompletion::Visible(
                gui_agent_chat::CompletionList {
                    kind: gui_agent_chat::CompletionTrigger::Slash,
                    selected: 0,
                    anchor_line: 1,
                    anchor_col: 2,
                    candidates: vec![gui_agent_chat::CompletionCandidate {
                        name: b"help".to_vec(),
                        detail: b"do".to_vec(),
                        id: b"/help".to_vec(),
                        tag: Vec::new(),
                        group: b"Nav".to_vec(),
                        matches: vec![0, 3],
                    }],
                    note: Vec::new(),
                }
            )),
            AgentChatSection::PendingModelChange(GuiAgentChatPendingModelChange {
                label: b"next".to_vec(),
            }),
            AgentChatSection::ThinkingOptions(GuiAgentChatThinkingOptions {
                options: vec![ThinkingOption {
                    level: b"low".to_vec(),
                    label: b"Low".to_vec(),
                }],
            }),
            AgentChatSection::PaneLabel(GuiAgentChatPaneLabel { focused: 1 }),
            AgentChatSection::ModelPill(GuiAgentChatModelPill {
                label: b"Sonnet".to_vec(),
            }),
        ]
    );

    // Match count larger than the remaining bytes is refused before reading matches.
    let bad_matches = [
        1, 1, 0, 0, 0, 0, 0, 1, // header, 1 candidate
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // five empty string16 fields
        10, 0, 0, // claims 10 u16 matches with only 2 bytes left
    ];
    assert_eq!(
        decode_error(&chat_command(&[(0x07, &bad_matches)])).0,
        ErrorKind::CountExceedsWindow
    );

    // Trailing byte on 0x16 is refused.
    assert_eq!(
        decode_error(&chat_command(&[(0x16, &[1, 0])])).0,
        ErrorKind::TrailingBytes
    );
}

// ── The conformance corpus ──────────────────────────────────────────────────

/// Every agent conversation command in the corpus decodes whole. The corpus has `gui_agent_chat` and `gui_agent_transcript` but no `gui_subagent_peek_transcript` today; that opcode runs the same transcript decoder, and its golden fixtures cover it.
#[test]
fn every_agent_conversation_command_in_the_corpus_decodes_whole() {
    let root = repo_root().join("test/conformance/corpus");
    let mut seen = [0usize; 3];
    let mut files = Vec::new();
    for family in std::fs::read_dir(&root).unwrap() {
        let family = family.unwrap().path();
        if family.is_dir() {
            for file in std::fs::read_dir(&family).unwrap() {
                let file = file.unwrap().path();
                if file.extension().is_some_and(|ext| ext == "json") {
                    files.push(file);
                }
            }
        }
    }
    for file in files {
        let transcript = parse_json(&std::fs::read_to_string(&file).unwrap()).unwrap();
        for step in transcript
            .get("steps")
            .and_then(Json::as_array)
            .unwrap_or(&[])
        {
            let kind = step.get("kind").and_then(Json::as_str).unwrap_or("");
            let Some(payload) = step.get("payload_base64").and_then(Json::as_str) else {
                continue;
            };
            if !["frame", "framed", "transcript_frame"].contains(&kind) {
                continue;
            }
            let packet = base64_decode(payload).unwrap();
            for span in split_commands(&packet).unwrap() {
                let Some(slot) = AGENT_OPCODES.iter().position(|op| *op == span.opcode) else {
                    continue;
                };
                match decode_command(&packet, span.start) {
                    Ok((_, end)) => assert_eq!(end, span.end, "{}", file.display()),
                    Err(e) => panic!("{}: {e}", file.display()),
                }
                seen[slot] += 1;
            }
        }
    }
    assert!(
        seen[0] > 0 && seen[1] > 0,
        "gui_agent_chat and gui_agent_transcript left the corpus: {seen:?}"
    );
}

#[test]
fn working_folder_section_decodes_and_rejects_invalid_can_move() {
    use crate::generated::encode::encode_gui_agent_chat_working_folder;
    use crate::generated::enums::{AgentRemoteConnectionStatus, AgentWorkingFolderKind};
    use crate::generated::messages::GuiAgentChatWorkingFolder;

    let encode_cmd = |wf: &GuiAgentChatWorkingFolder| -> Vec<u8> {
        let mut body = Vec::new();
        encode_gui_agent_chat_working_folder(wf, &mut body).unwrap();
        let mut packet = vec![GUI_AGENT_CHAT, 2, 0x01, 0, 2, 1, 0, 0x1C];
        packet.extend_from_slice(&(body.len() as u16).to_be_bytes());
        packet.extend_from_slice(&body);
        packet
    };

    let valid = GuiAgentChatWorkingFolder {
        kind: AgentWorkingFolderKind::Project,
        label: b"Project \xc2\xb7 minga".to_vec(),
        path: b"/Users/me/code/minga".to_vec(),
        detail: Vec::new(),
        can_move: 1,
        remote_host: b"devbox".to_vec(),
        remote_status: AgentRemoteConnectionStatus::Reconnecting,
    };
    let bytes = encode_cmd(&valid);
    let (cmd, end) = decode_command(&bytes, 0).expect("valid working_folder section decodes");
    assert_eq!(end, bytes.len());
    match cmd {
        Command::GuiAgentChat(chat) => assert_eq!(
            chat.sections.last(),
            Some(&AgentChatSection::WorkingFolder(valid.clone()))
        ),
        other => panic!("expected GuiAgentChat, got {other:?}"),
    }

    let mut bad = valid;
    bad.can_move = 2;
    let bad_bytes = encode_cmd(&bad);
    let err = decode_command(&bad_bytes, 0).expect_err("can_move=2 must be rejected");
    assert_eq!(err.kind, ErrorKind::UnknownEnumValue);
}

#[test]
fn send_error_recovery_section_decodes_and_enforces_v157_invariants() {
    use crate::generated::encode::encode_gui_agent_chat_send_error_recovery;
    use crate::generated::enums::AgentSendErrorRecoveryKind;
    use crate::generated::messages::GuiAgentChatSendErrorRecovery;

    let encode_cmd = |r: &GuiAgentChatSendErrorRecovery| -> Vec<u8> {
        let mut body = Vec::new();
        encode_gui_agent_chat_send_error_recovery(r, &mut body).unwrap();
        let mut packet = vec![GUI_AGENT_CHAT, 2, 0x01, 0, 2, 1, 0, 0x1D];
        packet.extend_from_slice(&(body.len() as u16).to_be_bytes());
        packet.extend_from_slice(&body);
        packet
    };

    let valid = GuiAgentChatSendErrorRecovery {
        message_id: 7,
        offer: 42,
        kind: AgentSendErrorRecoveryKind::Retry,
        action_label: b"Retry".to_vec(),
        pending: 0,
    };
    let bytes = encode_cmd(&valid);
    let (cmd, end) = decode_command(&bytes, 0).expect("valid send_error_recovery decodes");
    assert_eq!(end, bytes.len());
    match cmd {
        Command::GuiAgentChat(chat) => assert_eq!(
            chat.sections.last(),
            Some(&AgentChatSection::SendErrorRecovery(valid.clone()))
        ),
        other => panic!("expected GuiAgentChat, got {other:?}"),
    }

    let pending = GuiAgentChatSendErrorRecovery {
        pending: 1,
        action_label: "Retrying\u{2026}".as_bytes().to_vec(),
        ..valid.clone()
    };
    let pending_bytes = encode_cmd(&pending);
    assert!(decode_command(&pending_bytes, 0).is_ok());

    for (label, bad) in [
        (
            "message_id=0",
            GuiAgentChatSendErrorRecovery {
                message_id: 0,
                ..valid.clone()
            },
        ),
        (
            "offer=0",
            GuiAgentChatSendErrorRecovery {
                offer: 0,
                ..valid.clone()
            },
        ),
        (
            "kind=None",
            GuiAgentChatSendErrorRecovery {
                kind: AgentSendErrorRecoveryKind::None,
                ..valid.clone()
            },
        ),
        (
            "empty label",
            GuiAgentChatSendErrorRecovery {
                action_label: Vec::new(),
                ..valid.clone()
            },
        ),
        (
            "pending=2",
            GuiAgentChatSendErrorRecovery {
                pending: 2,
                ..valid.clone()
            },
        ),
    ] {
        let bad_bytes = encode_cmd(&bad);
        let err = decode_command(&bad_bytes, 0).expect_err(&format!("{label} must be rejected"));
        assert_eq!(err.kind, ErrorKind::UnknownEnumValue, "{label}");
    }

    // UTF-8 validation lives in minga-model (`pure::conversation_text`) so minga-wire stays Aeneas-clean without `core::str::from_utf8`.
    let non_utf8 = GuiAgentChatSendErrorRecovery {
        action_label: vec![0xFF, 0xFE],
        ..valid
    };
    let non_utf8_bytes = encode_cmd(&non_utf8);
    assert!(decode_command(&non_utf8_bytes, 0).is_ok());
}

#[test]
fn stopping_section_decodes_and_rejects_invalid_pending() {
    use crate::generated::encode::encode_gui_agent_chat_stopping;
    use crate::generated::messages::GuiAgentChatStopping;

    let encode_cmd = |s: &GuiAgentChatStopping| -> Vec<u8> {
        let mut body = Vec::new();
        encode_gui_agent_chat_stopping(s, &mut body).unwrap();
        let mut packet = vec![GUI_AGENT_CHAT, 2, 0x01, 0, 2, 1, 0, 0x1E];
        packet.extend_from_slice(&(body.len() as u16).to_be_bytes());
        packet.extend_from_slice(&body);
        packet
    };

    for pending in [0u8, 1u8] {
        let msg = GuiAgentChatStopping { pending };
        let bytes = encode_cmd(&msg);
        let (cmd, end) = decode_command(&bytes, 0).expect("valid stopping decodes");
        assert_eq!(end, bytes.len());
        match cmd {
            Command::GuiAgentChat(chat) => {
                assert_eq!(chat.sections.last(), Some(&AgentChatSection::Stopping(msg)));
            }
            other => panic!("expected GuiAgentChat, got {other:?}"),
        }
    }

    let bad_bytes = encode_cmd(&GuiAgentChatStopping { pending: 2 });
    let err = decode_command(&bad_bytes, 0).expect_err("pending=2 must be rejected");
    assert_eq!(err.kind, ErrorKind::UnknownEnumValue);
}

#[test]
<<<<<<< HEAD
fn draft_attachment_items_section_decodes_and_rejects_invalid_kind() {
    use crate::generated::encode::encode_gui_agent_chat_draft_attachment_items;
    use crate::generated::enums::DraftAttachmentKind;
    use crate::generated::messages::{DraftAttachmentItem, GuiAgentChatDraftAttachmentItems};
    use crate::hand::gui_request::{RequestType, decode as decode_gui_request};

    let items = GuiAgentChatDraftAttachmentItems {
        items: vec![
            DraftAttachmentItem {
                row_id: 1,
                kind: DraftAttachmentKind::File,
                label: b"notes.txt".to_vec(),
                byte_size: 42,
            },
            DraftAttachmentItem {
                row_id: 2,
                kind: DraftAttachmentKind::Selection,
                label: b"lib/app.ex:1-8".to_vec(),
                byte_size: 120,
            },
        ],
    };
    let mut body = Vec::new();
    encode_gui_agent_chat_draft_attachment_items(&items, &mut body).unwrap();
    let mut packet = vec![GUI_AGENT_CHAT, 2, 0x01, 0, 2, 1, 0, 0x20];
    packet.extend_from_slice(&(body.len() as u16).to_be_bytes());
    packet.extend_from_slice(&body);

    let (cmd, end) = decode_command(&packet, 0).expect("valid 0x20 decodes");
    assert_eq!(end, packet.len());
    match cmd {
        Command::GuiAgentChat(chat) => {
            assert_eq!(
                chat.sections.last(),
                Some(&AgentChatSection::DraftAttachmentItems(items))
            );
        }
        other => panic!("expected GuiAgentChat, got {other:?}"),
    }

    // Invalid kind byte (4) is rejected.
    let mut bad_body = vec![1u8];
    bad_body.extend_from_slice(&1u64.to_be_bytes());
    bad_body.push(4u8);
    bad_body.extend_from_slice(&5u16.to_be_bytes());
    bad_body.extend_from_slice(b"a.txt");
    bad_body.extend_from_slice(&5u32.to_be_bytes());
    let mut bad_packet = vec![GUI_AGENT_CHAT, 2, 0x01, 0, 2, 1, 0, 0x20];
    bad_packet.extend_from_slice(&(bad_body.len() as u16).to_be_bytes());
    bad_packet.extend_from_slice(&bad_body);
    let err = decode_command(&bad_packet, 0).expect_err("invalid kind must fail");
    assert_eq!(err.kind, ErrorKind::UnknownEnumValue);

    // gui_request attach_files (2) decodes cleanly.
    let mut req_body = Vec::new();
    req_body.extend_from_slice(&7u32.to_be_bytes());
    req_body.push(2u8);
    req_body.extend_from_slice(&4u16.to_be_bytes());
    req_body.extend_from_slice(b"/tmp");
    let req =
        decode_gui_request(&mut Cursor::new(&req_body)).expect("attach_files gui_request decodes");
    assert_eq!(req.request_id, 7);
    assert_eq!(req.request_type, RequestType::AttachFiles);
    assert_eq!(req.suggested_path, b"/tmp");
}

#[test]
fn model_routing_section_decodes_and_enforces_pressure_bounds() {
    use crate::generated::encode::encode_gui_agent_chat_model_routing;
    use crate::generated::messages::GuiAgentChatModelRouting;

    let encode_cmd = |r: &GuiAgentChatModelRouting| -> Vec<u8> {
        let mut body = Vec::new();
        encode_gui_agent_chat_model_routing(r, &mut body).unwrap();
        let mut packet = vec![GUI_AGENT_CHAT, 2, 0x01, 0, 2, 1, 0, 0x1F];
        packet.extend_from_slice(&(body.len() as u16).to_be_bytes());
        packet.extend_from_slice(&body);
        packet
    };

    let valid = GuiAgentChatModelRouting {
        route_label: b"Anthropic Direct (Messages API)".to_vec(),
        credential_profile: b"API key".to_vec(),
        capabilities_label: b"Tools, vision".to_vec(),
        context_pressure_percent: 82,
        context_pressure_high: 1,
        session_details_hint: b"SPC m u".to_vec(),
    };
    let bytes = encode_cmd(&valid);
    let (cmd, end) = decode_command(&bytes, 0).expect("valid model_routing decodes");
    assert_eq!(end, bytes.len());
    match cmd {
        Command::GuiAgentChat(chat) => assert_eq!(
            chat.sections.last(),
            Some(&AgentChatSection::ModelRouting(valid.clone()))
        ),
        other => panic!("expected GuiAgentChat, got {other:?}"),
    }

    let unknown_window = GuiAgentChatModelRouting {
        context_pressure_percent: 255,
        context_pressure_high: 0,
        ..valid.clone()
    };
    let unknown_bytes = encode_cmd(&unknown_window);
    assert!(decode_command(&unknown_bytes, 0).is_ok());

    for (label, bad) in [
        (
            "context_pressure_percent=101",
            GuiAgentChatModelRouting {
                context_pressure_percent: 101,
                ..valid.clone()
            },
        ),
        (
            "context_pressure_percent=254",
            GuiAgentChatModelRouting {
                context_pressure_percent: 254,
                ..valid.clone()
            },
        ),
        (
            "context_pressure_high=2",
            GuiAgentChatModelRouting {
                context_pressure_high: 2,
                ..valid.clone()
            },
        ),
    ] {
        let bad_bytes = encode_cmd(&bad);
        let err = decode_command(&bad_bytes, 0).expect_err(&format!("{label} must be rejected"));
        assert_eq!(err.kind, ErrorKind::UnknownEnumValue, "{label}");
    }
}
