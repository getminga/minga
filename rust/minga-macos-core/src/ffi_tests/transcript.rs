//! The transcript and subagent peek accessors of the conversation and chrome snapshots, read after real frames.

use super::*;
use minga_wire::codec::{write_string8, write_string32, write_u24};
use minga_wire::generated::messages::{
    AgentTranscriptEntryDetails, GuiAgentTranscriptDetails, GuiSubagentPeek, Rect,
    SubagentPeekPane, SubagentPeekSibling, SubagentPeekStep,
};
use minga_wire::{Command, encode_command};

const MAIN: u8 = MINGA_TRANSCRIPT_MAIN;
const PEEK: u8 = MINGA_TRANSCRIPT_PEEK;

fn s16(out: &mut Vec<u8>, text: &[u8]) {
    write_string16(out, text).unwrap();
}

fn s32(out: &mut Vec<u8>, text: &[u8]) {
    write_string32(out, text).unwrap();
}

fn offer(seed: u8) -> [u8; 16] {
    let mut offer = [0u8; 16];
    offer[0] = seed;
    offer[15] = seed.wrapping_add(1);
    offer
}

/// One styled run as the BEAM writes it; `url` sets the link flag.
fn styled_run(out: &mut Vec<u8>, text: &[u8], fg: u32, bg: u32, flags: u8, url: Option<&[u8]>) {
    s16(out, text);
    write_u24(out, fg).unwrap();
    write_u24(out, bg).unwrap();
    out.push(if url.is_some() { flags | 0x08 } else { flags });
    if let Some(url) = url {
        s16(out, url);
    }
}

/// Two styled lines: a plain run and a link run, then one bold run.
fn styled_lines(out: &mut Vec<u8>) {
    write_u16(out, 2);
    write_u16(out, 2);
    styled_run(out, b"see ", 0x112233, 0x000000, 0x00, None);
    styled_run(
        out,
        b"docs",
        0x445566,
        0x010203,
        0x00,
        Some(b"https://example.com"),
    );
    write_u16(out, 1);
    styled_run(out, b"caf\xC3\xA9", 0xABCDEF, 0x000000, 0x11, None);
}

/// A tool call's header fields, after the body's type byte (and any offer prefix).
fn tool_header(out: &mut Vec<u8>, status: u8, name: &[u8]) {
    out.extend_from_slice(&[status, 0, 1]);
    write_u32(out, 1_500);
    s16(out, name);
    s16(out, b"lib/minga.ex");
    out.push(3);
    s16(out, b"Reading the file");
}

/// A tool call's footer: auto approval byte, preview kind and two preview lines.
fn tool_footer(out: &mut Vec<u8>) {
    out.extend_from_slice(&[2, 1]);
    write_u16(out, 2);
    s16(out, b"-old");
    s16(out, b"+new");
}

fn plain_tool(out: &mut Vec<u8>, name: &[u8]) {
    tool_header(out, 1, name);
    s32(out, b"done");
    tool_footer(out);
}

/// Every body type the transcript carries, keyed by message id.
fn every_body() -> Vec<(u32, Vec<u8>)> {
    let mut bodies = Vec::new();
    let mut user = vec![0x01];
    s32(&mut user, b"hello \xCE\xBB");
    bodies.push((1, user));
    let mut thinking = vec![0x03, 1];
    s32(&mut thinking, b"pondering");
    write_u32(&mut thinking, 4_200);
    bodies.push((2, thinking));
    let mut source = vec![0x0E];
    source.extend_from_slice(&offer(7));
    s16(&mut source, b"minga.ex");
    source.push(1);
    source.extend_from_slice(&offer(9));
    plain_tool(&mut source, b"read_file");
    bodies.push((3, source));
    let mut styled_tool = vec![0x0C];
    styled_tool.extend_from_slice(&offer(11));
    tool_header(&mut styled_tool, 0, b"run");
    styled_lines(&mut styled_tool);
    tool_footer(&mut styled_tool);
    bodies.push((4, styled_tool));
    let mut folder = vec![0x0D];
    folder.extend_from_slice(&offer(13));
    s16(&mut folder, b"Choose folder");
    s16(&mut folder, b"SPC f");
    plain_tool(&mut folder, b"write_file");
    bodies.push((5, folder));
    let mut approval = vec![0x09, 0];
    for field in [
        &b"shell"[..],
        b"rm -rf tmp",
        b"call-1",
        b"session-1",
        b"request-1",
    ] {
        s16(&mut approval, field);
    }
    approval.push(2);
    write_u16(&mut approval, 1);
    s16(&mut approval, b"$ rm -rf tmp");
    write_u16(&mut approval, 1);
    s16(&mut approval, b"Writes outside the project");
    s16(&mut approval, b"Allow rm in this project");
    approval.push(2);
    write_string8(&mut approval, b"y").unwrap();
    approval.push(1);
    s16(&mut approval, b"Approve");
    write_string8(&mut approval, b"n").unwrap();
    approval.push(4);
    s16(&mut approval, b"Reject");
    s16(&mut approval, b"esc esc");
    s16(&mut approval, b"answer with keys");
    bodies.push((6, approval));
    let mut markdown = vec![0x0A];
    write_u16(&mut markdown, 3);
    write_u32(&mut markdown, 100);
    markdown.extend_from_slice(&[0x02, 0x00, 2]);
    styled_lines(&mut markdown);
    write_u32(&mut markdown, 101);
    markdown.extend_from_slice(&[0x03, 0x00, 1, 1]);
    write_u32(&mut markdown, 3);
    write_u16(&mut markdown, 0);
    write_u32(&mut markdown, 102);
    markdown.extend_from_slice(&[0x07, 0x01]);
    s16(&mut markdown, b"elixir");
    s16(&mut markdown, b"minga.ex");
    s16(&mut markdown, b"lib/minga.ex");
    markdown.push(0x07);
    write_u16(&mut markdown, 1);
    write_u16(&mut markdown, 1);
    styled_run(&mut markdown, b"defmodule", 0x010101, 0, 0x10, None);
    bodies.push((7, markdown));
    let mut styled = vec![0x07];
    styled_lines(&mut styled);
    bodies.push((8, styled));
    let mut system = vec![0x05, 1];
    s32(&mut system, b"failed");
    bodies.push((9, system));
    let mut usage = vec![0x06];
    for value in [10, 20, 30, 40, 50] {
        write_u32(&mut usage, value);
    }
    bodies.push((10, usage));
    let mut sent_now = vec![0x10];
    s32(&mut sent_now, b"also this");
    bodies.push((11, sent_now));
    bodies
}

/// A transcript command (`opcode` 0x86 or 0xB0): a full replace when `append` is `None`, else an append with its `(trim_front, base_count)`.
fn transcript_cmd(
    opcode: u8,
    epoch: u32,
    append: Option<(u32, u32)>,
    messages: &[(u32, Vec<u8>)],
) -> Vec<u8> {
    let mut payload = vec![1, u8::from(append.is_some())];
    write_u32(&mut payload, epoch);
    payload.push(0);
    if let Some((trim_front, base_count)) = append {
        write_u32(&mut payload, trim_front);
        write_u32(&mut payload, base_count);
    }
    write_u32(&mut payload, messages.len() as u32);
    for (id, body) in messages {
        write_u32(&mut payload, *id);
        write_u32(&mut payload, body.len() as u32);
        payload.extend_from_slice(body);
    }
    let mut out = vec![opcode];
    write_u32(&mut out, payload.len() as u32);
    out.extend(payload);
    out
}

fn user(id: u32, text: &[u8]) -> (u32, Vec<u8>) {
    let mut body = vec![0x01];
    s32(&mut body, text);
    (id, body)
}

fn assistant(id: u32, text: &[u8]) -> (u32, Vec<u8>) {
    let mut body = vec![0x02];
    s32(&mut body, text);
    (id, body)
}

fn peek_cmd(token: &[u8]) -> Vec<u8> {
    let peek = GuiSubagentPeek {
        parent_window_id: 2,
        steps: vec![SubagentPeekStep {
            entry_id: 3,
            token: token.to_vec(),
            label: b"Explore".to_vec(),
            report: b"Found it".to_vec(),
        }],
        panes: vec![SubagentPeekPane {
            window_id: 9,
            parent_rect: Rect {
                row: 1,
                col: 2,
                width: 30,
                height: 10,
            },
            peek_rect: Rect {
                row: 3,
                col: 4,
                width: 20,
                height: 6,
            },
            token: token.to_vec(),
            parent: b"Main".to_vec(),
            title: b"Explore the parser".to_vec(),
            state: 2,
            elapsed: b"12s".to_vec(),
            index: 1,
            siblings: vec![SubagentPeekSibling {
                token: token.to_vec(),
                title: b"Explore".to_vec(),
                state: 2,
            }],
            brief: b"Look around".to_vec(),
            result: b"Nothing yet".to_vec(),
            prompt: b"go on".to_vec(),
            cursor_row: 0,
            cursor_column: 5,
            flags: 3,
            notice: b"".to_vec(),
        }],
    };
    let mut out = Vec::new();
    encode_command(&Command::GuiSubagentPeek(peek), &mut out).unwrap();
    out
}

/// A run's text, colours, flags and link.
type Run = (Vec<u8>, u32, u32, u8, Option<Vec<u8>>);

unsafe fn text(b: MingaBytes) -> Vec<u8> {
    if b.len == 0 {
        Vec::new()
    } else {
        // SAFETY: the caller reads a borrow of a live snapshot.
        unsafe { slice::from_raw_parts(b.ptr, b.len).to_vec() }
    }
}

unsafe fn runs_of(message: *const MingaTranscriptMessage, line: usize) -> Vec<Run> {
    let mut count = 0;
    // SAFETY: forwarded from the caller.
    unsafe {
        assert!(minga_transcript_message_styled_line(
            message, line, &mut count
        ));
        (0..count)
            .map(|index| {
                let mut run = MingaTranscriptRun::default();
                assert!(minga_transcript_message_styled_run(
                    message, line, index, &mut run
                ));
                (
                    text(run.text),
                    run.fg,
                    run.bg,
                    run.flags,
                    run.has_url.then(|| text(run.url)),
                )
            })
            .collect()
    }
}

struct Session {
    handle: *mut MingaCoreHandle,
}

impl Session {
    fn feed(&self, bytes: &[u8]) -> (u32, u32) {
        let mut status = MingaFeedStatus::default();
        let packet = packet4(bytes);
        // SAFETY: the handle is live for the session's lifetime.
        unsafe {
            assert!(minga_core_feed_bytes(
                self.handle,
                packet.as_ptr(),
                packet.len(),
                &mut status
            ));
            let mut out = MingaByteBuffer::default();
            while minga_core_take_outbound(self.handle, &mut out) {
                minga_core_free_bytes(out);
            }
        }
        (status.frames_committed, status.frames_rejected)
    }

    fn conversation(&self) -> *mut MingaConversationSnapshot {
        // SAFETY: the handle is live.
        unsafe { minga_core_conversation_snapshot(self.handle) }
    }

    fn chrome(&self) -> *mut MingaChromeSnapshot {
        // SAFETY: the handle is live.
        unsafe { minga_core_chrome_snapshot(self.handle) }
    }
}

fn identities(snapshot: *const MingaConversationSnapshot, which: u8) -> Vec<usize> {
    let mut info = MingaTranscript::default();
    // SAFETY: the snapshot is live.
    unsafe {
        if !minga_conversation_snapshot_transcript(snapshot, which, &mut info) {
            return Vec::new();
        }
        let mut out = vec![ptr::null(); info.message_count];
        let written =
            minga_conversation_snapshot_messages(snapshot, which, 0, out.as_mut_ptr(), out.len());
        assert_eq!(written, info.message_count);
        for (index, pointer) in out.iter().enumerate() {
            assert_eq!(
                *pointer,
                minga_conversation_snapshot_message(snapshot, which, index)
            );
        }
        out.into_iter().map(|p| p as usize).collect()
    }
}

fn overlap(
    snapshot: *const MingaConversationSnapshot,
    previous: *const MingaConversationSnapshot,
    which: u8,
) -> (usize, usize) {
    let (mut trim, mut kept) = (usize::MAX, usize::MAX);
    // SAFETY: both are live or NULL.
    assert!(unsafe {
        minga_conversation_snapshot_transcript_overlap(
            snapshot, previous, which, &mut trim, &mut kept,
        )
    });
    (trim, kept)
}

#[test]
fn ffi_transcript_reads_every_body_the_committed_transcript_holds() {
    // SAFETY: every pointer is valid for this test, and borrows are read before their snapshot is freed.
    unsafe {
        let session = Session {
            handle: minga_core_new(),
        };
        let fresh = session.conversation();
        let mut info = MingaTranscript::default();
        assert!(minga_conversation_snapshot_transcript(
            fresh, MAIN, &mut info
        ));
        assert!(!info.seeded && info.message_count == 0);
        assert!(!minga_conversation_snapshot_transcript(
            fresh, PEEK, &mut info
        ));
        assert!(minga_conversation_snapshot_same_transcript(
            fresh,
            ptr::null(),
            MAIN
        ));
        assert!(minga_conversation_snapshot_same_transcript(
            fresh,
            ptr::null(),
            PEEK
        ));
        assert!(!minga_conversation_snapshot_transcript(fresh, 7, &mut info));
        assert!(minga_conversation_snapshot_message(fresh, MAIN, 0).is_null());

        let bodies = every_body();
        let opcode = opcodes::GUI_AGENT_TRANSCRIPT;
        assert_eq!(
            session.feed(&keyframe_with(1, &transcript_cmd(opcode, 5, None, &bodies))),
            (1, 0)
        );
        let first = session.conversation();
        assert!(minga_conversation_snapshot_transcript(
            first, MAIN, &mut info
        ));
        assert_eq!(
            (info.seeded, info.epoch, info.truncated, info.message_count),
            (true, 5, false, 11)
        );
        assert!(!minga_conversation_snapshot_same_transcript(
            first, fresh, MAIN
        ));
        let message = |index: usize| minga_conversation_snapshot_message(first, MAIN, index);
        let mut header = MingaTranscriptMessageHeader::default();
        let kinds: Vec<(u32, u8)> = (0..11)
            .map(|index| {
                assert!(minga_transcript_message_header(message(index), &mut header));
                (header.id, header.kind)
            })
            .collect();
        assert_eq!(
            kinds,
            vec![
                (1, 0x01),
                (2, 0x03),
                (3, 0x0E),
                (4, 0x0C),
                (5, 0x0D),
                (6, 0x09),
                (7, 0x0A),
                (8, 0x07),
                (9, 0x05),
                (10, 0x06),
                (11, 0x10)
            ]
        );

        // Text bodies, with thinking's fold and duration and a system message's level.
        let mut body = MingaTranscriptText::default();
        assert!(minga_transcript_message_text(message(0), &mut body));
        assert_eq!(text(body.text), b"hello \xCE\xBB".to_vec());
        assert!(minga_transcript_message_text(message(1), &mut body));
        assert_eq!(
            (text(body.text), body.collapsed, body.duration_ms),
            (b"pondering".to_vec(), true, 4_200)
        );
        assert!(minga_transcript_message_text(message(8), &mut body));
        assert_eq!(
            (text(body.text), body.system_level),
            (b"failed".to_vec(), 1)
        );
        assert!(minga_transcript_message_text(message(10), &mut body));
        assert_eq!(text(body.text), b"also this".to_vec());
        assert!(!minga_transcript_message_text(message(2), &mut body));
        let mut usage = MingaTranscriptUsage::default();
        assert!(minga_transcript_message_usage(message(9), &mut usage));
        assert_eq!(
            (
                usage.input,
                usage.output,
                usage.cache_read,
                usage.cache_write,
                usage.cost_micros
            ),
            (10, 20, 30, 40, 50)
        );
        assert!(!minga_transcript_message_usage(message(0), &mut usage));

        // A plain tool call with a source link that carries retained output.
        let mut call = MingaTranscriptToolCall::default();
        assert!(minga_transcript_message_tool_call(message(2), &mut call));
        assert!(!call.styled);
        assert_eq!(
            (
                call.status,
                call.error,
                call.collapsed,
                call.duration_ms,
                call.state,
                call.auto_approved,
                call.preview_kind,
                call.preview_line_count
            ),
            (1, false, true, 1_500, 3, 2, 1, 2)
        );
        assert_eq!(
            [
                text(call.name),
                text(call.summary),
                text(call.step),
                text(call.result),
                text(call.source_label)
            ],
            [
                b"read_file".to_vec(),
                b"lib/minga.ex".to_vec(),
                b"Reading the file".to_vec(),
                b"done".to_vec(),
                b"minga.ex".to_vec()
            ]
        );
        assert!(call.has_source && call.has_retained_output && !call.has_folder_recovery);
        assert_eq!(
            (call.source_offer.bytes, call.retained_output_offer.bytes),
            (offer(7), offer(9))
        );
        let mut line = MingaBytes::default();
        assert!(minga_transcript_message_preview_line(
            message(2),
            1,
            &mut line
        ));
        assert_eq!(text(line), b"+new".to_vec());
        assert!(!minga_transcript_message_preview_line(
            message(2),
            2,
            &mut line
        ));

        // A styled tool call with retained output, its result lines styled.
        assert!(minga_transcript_message_tool_call(message(3), &mut call));
        assert!(call.styled && call.has_retained_output && !call.has_source);
        assert_eq!(
            (
                call.status,
                call.result_line_count,
                call.result.len,
                call.retained_output_offer.bytes
            ),
            (0, 2, 0, offer(11))
        );
        assert_eq!(
            runs_of(message(3), 0),
            vec![
                (b"see ".to_vec(), 0x112233, 0, 0, None),
                (
                    b"docs".to_vec(),
                    0x445566,
                    0x010203,
                    0x08,
                    Some(b"https://example.com".to_vec())
                ),
            ]
        );
        assert_eq!(
            runs_of(message(3), 1),
            vec![(b"caf\xC3\xA9".to_vec(), 0xABCDEF, 0, 0x11, None)]
        );
        let mut count = 0;
        assert!(!minga_transcript_message_styled_line(
            message(3),
            2,
            &mut count
        ));

        // A tool call stopped without a working folder.
        assert!(minga_transcript_message_tool_call(message(4), &mut call));
        assert!(call.has_folder_recovery && !call.has_retained_output && !call.has_source);
        assert_eq!(
            (
                call.folder_recovery_offer.bytes,
                text(call.folder_recovery_label),
                text(call.folder_recovery_key_hint)
            ),
            (offer(13), b"Choose folder".to_vec(), b"SPC f".to_vec())
        );

        // An approval card with its access lines, actions and key hint.
        let mut card = MingaTranscriptApproval::default();
        assert!(minga_transcript_message_approval(message(5), &mut card));
        assert_eq!(
            [
                text(card.name),
                text(card.summary),
                text(card.tool_call_id),
                text(card.session_id),
                text(card.request_id),
                text(card.rule_text),
                text(card.key_hint_keys),
                text(card.key_hint_action)
            ],
            [
                b"shell".to_vec(),
                b"rm -rf tmp".to_vec(),
                b"call-1".to_vec(),
                b"session-1".to_vec(),
                b"request-1".to_vec(),
                b"Allow rm in this project".to_vec(),
                b"esc esc".to_vec(),
                b"answer with keys".to_vec()
            ]
        );
        assert_eq!(
            (
                card.preview_kind,
                card.preview_line_count,
                card.access_line_count,
                card.action_count
            ),
            (2, 1, 1, 2)
        );
        assert!(minga_transcript_message_preview_line(
            message(5),
            0,
            &mut line
        ));
        assert_eq!(text(line), b"$ rm -rf tmp".to_vec());
        assert!(minga_transcript_message_approval_access_line(
            message(5),
            0,
            &mut line
        ));
        assert_eq!(text(line), b"Writes outside the project".to_vec());
        let mut action = MingaTranscriptApprovalAction::default();
        assert!(minga_transcript_message_approval_action(
            message(5),
            1,
            &mut action
        ));
        assert_eq!(
            (text(action.key), action.decision, text(action.label)),
            (b"n".to_vec(), 4, b"Reject".to_vec())
        );
        assert!(!minga_transcript_message_approval_action(
            message(5),
            2,
            &mut action
        ));
        assert!(!minga_transcript_message_approval(message(2), &mut card));

        // Markdown blocks: a heading, a list item with no lines and a complete code block.
        assert!(minga_transcript_message_header(message(6), &mut header));
        assert_eq!(header.block_count, 3);
        let mut block = MingaTranscriptMarkdownBlock::default();
        assert!(minga_transcript_message_markdown_block(
            message(6),
            0,
            &mut block
        ));
        assert_eq!(
            (block.block_id, block.kind, block.level, block.line_count),
            (100, 0x02, 2, 2)
        );
        let mut run = MingaTranscriptRun::default();
        assert!(minga_transcript_message_markdown_line(
            message(6),
            0,
            0,
            &mut count
        ));
        assert_eq!(count, 2);
        assert!(minga_transcript_message_markdown_run(
            message(6),
            0,
            0,
            1,
            &mut run
        ));
        assert_eq!(
            (text(run.text), run.has_url, text(run.url)),
            (b"docs".to_vec(), true, b"https://example.com".to_vec())
        );
        assert!(minga_transcript_message_markdown_block(
            message(6),
            1,
            &mut block
        ));
        assert_eq!(
            (
                block.kind,
                block.indent,
                block.ordered,
                block.ordinal,
                block.line_count
            ),
            (0x03, 1, true, 3, 0)
        );
        assert!(minga_transcript_message_markdown_block(
            message(6),
            2,
            &mut block
        ));
        assert_eq!(
            (
                block.kind,
                block.flags,
                block.capability_flags,
                text(block.language),
                text(block.label),
                text(block.target_path)
            ),
            (
                0x07,
                1,
                0x07,
                b"elixir".to_vec(),
                b"minga.ex".to_vec(),
                b"lib/minga.ex".to_vec()
            )
        );
        assert!(minga_transcript_message_markdown_run(
            message(6),
            2,
            0,
            0,
            &mut run
        ));
        assert_eq!((text(run.text), run.flags), (b"defmodule".to_vec(), 0x10));
        assert!(!minga_transcript_message_markdown_block(
            message(6),
            3,
            &mut block
        ));

        // A styled assistant's lines.
        assert!(minga_transcript_message_header(message(7), &mut header));
        assert_eq!(header.line_count, 2);
        assert_eq!(
            runs_of(message(7), 1),
            vec![(b"caf\xC3\xA9".to_vec(), 0xABCDEF, 0, 0x11, None)]
        );

        // NULL guards.
        assert!(!minga_transcript_message_header(ptr::null(), &mut header));
        assert!(!minga_transcript_message_header(
            message(0),
            ptr::null_mut()
        ));
        assert_eq!(
            minga_conversation_snapshot_messages(first, MAIN, 11, [ptr::null(); 1].as_mut_ptr(), 1),
            0
        );

        // Snapshots outlive the session and keep their messages.
        minga_core_free(session.handle);
        assert!(minga_transcript_message_text(message(1), &mut body));
        assert_eq!(body.duration_ms, 4_200);
        minga_conversation_snapshot_free(fresh);
        minga_conversation_snapshot_free(first);
    }
}

#[test]
fn ffi_transcript_identity_says_which_messages_a_frame_kept() {
    // SAFETY: every pointer is valid for this test, and borrows are read before their snapshot is freed.
    unsafe {
        let session = Session {
            handle: minga_core_new(),
        };
        let opcode = opcodes::GUI_AGENT_TRANSCRIPT;
        let history: Vec<_> = (1..=4)
            .map(|id| assistant(id, format!("reply {id}").as_bytes()))
            .collect();
        assert_eq!(
            session.feed(&keyframe_with(
                1,
                &transcript_cmd(opcode, 1, None, &history)
            )),
            (1, 0)
        );
        let seeded = session.conversation();
        let seeded_ids = identities(seeded, MAIN);
        assert_eq!(overlap(seeded, ptr::null(), MAIN), (0, 0));

        // A frame with no transcript command holds the very transcript.
        assert_eq!(session.feed(&delta_with(2, 1, &[])), (1, 0));
        let quiet = session.conversation();
        assert!(minga_conversation_snapshot_same_transcript(
            quiet, seeded, MAIN
        ));
        assert_eq!(overlap(quiet, seeded, MAIN), (0, 4));

        // Streaming the last message again keeps the three before it and makes it a new one.
        let stream = transcript_cmd(
            opcode,
            1,
            Some((0, 3)),
            &[assistant(4, b"reply 4 and more")],
        );
        assert_eq!(session.feed(&delta_with(3, 2, &stream)), (1, 0));
        let streamed = session.conversation();
        let streamed_ids = identities(streamed, MAIN);
        assert!(!minga_conversation_snapshot_same_transcript(
            streamed, quiet, MAIN
        ));
        assert_eq!(overlap(streamed, quiet, MAIN), (0, 3));
        assert_eq!(streamed_ids[..3], seeded_ids[..3]);
        assert_ne!(streamed_ids[3], seeded_ids[3]);

        // Trimming the front and appending keeps the run that is left.
        let trimmed = transcript_cmd(opcode, 1, Some((1, 3)), &[assistant(5, b"reply 5")]);
        assert_eq!(session.feed(&delta_with(4, 3, &trimmed)), (1, 0));
        let after_trim = session.conversation();
        assert_eq!(overlap(after_trim, streamed, MAIN), (1, 3));
        assert_eq!(identities(after_trim, MAIN)[..3], streamed_ids[1..]);

        // A rejected append changes nothing.
        let desynced = transcript_cmd(opcode, 1, Some((0, 99)), &[assistant(6, b"lost")]);
        assert_eq!(session.feed(&delta_with(5, 4, &desynced)), (0, 1));
        let after_rejection = session.conversation();
        assert!(minga_conversation_snapshot_same_transcript(
            after_rejection,
            after_trim,
            MAIN
        ));

        // A full replace shares nothing, even with the same ids.
        let replaced = transcript_cmd(opcode, 2, None, &history);
        assert_eq!(session.feed(&delta_with(6, 4, &replaced)), (1, 0));
        let fresh_epoch = session.conversation();
        assert_eq!(overlap(fresh_epoch, after_trim, MAIN), (0, 0));
        let mut info = MingaTranscript::default();
        assert!(minga_conversation_snapshot_transcript(
            fresh_epoch,
            MAIN,
            &mut info
        ));
        assert_eq!((info.epoch, info.message_count), (2, 4));

        for snapshot in [
            seeded,
            quiet,
            streamed,
            after_trim,
            after_rejection,
            fresh_epoch,
        ] {
            minga_conversation_snapshot_free(snapshot);
        }
        minga_core_free(session.handle);
    }
}

#[test]
fn ffi_subagent_peek_metadata_and_child_transcript_move_together() {
    // SAFETY: every pointer is valid for this test, and borrows are read before their snapshot is freed.
    unsafe {
        let session = Session {
            handle: minga_core_new(),
        };
        assert_eq!(session.feed(&keyframe_with(1, &[])), (1, 0));
        let closed = session.chrome();
        let mut peek = MingaSubagentPeek::default();
        assert!(!minga_chrome_snapshot_subagent_peek(closed, &mut peek));
        assert!(minga_chrome_snapshot_same_subagent_peek(
            closed,
            ptr::null()
        ));

        // The pane opens and its child's transcript arrives in the same frame.
        let child = opcodes::GUI_SUBAGENT_PEEK_TRANSCRIPT;
        let mut commands = peek_cmd(b"child-1");
        commands.extend(transcript_cmd(
            child,
            3,
            None,
            &[assistant(1, b"child reply")],
        ));
        assert_eq!(session.feed(&delta_with(2, 1, &commands)), (1, 0));
        let chrome = session.chrome();
        let conversation = session.conversation();
        assert!(minga_chrome_snapshot_subagent_peek(chrome, &mut peek));
        assert_eq!(
            (peek.parent_window_id, peek.step_count, peek.has_pane),
            (2, 1, true)
        );
        assert!(!minga_chrome_snapshot_same_subagent_peek(chrome, closed));
        let mut step = MingaSubagentPeekStep::default();
        assert!(minga_chrome_snapshot_subagent_peek_step(
            chrome, 0, &mut step
        ));
        assert_eq!(
            (
                step.entry_id,
                text(step.token),
                text(step.label),
                text(step.report)
            ),
            (
                3,
                b"child-1".to_vec(),
                b"Explore".to_vec(),
                b"Found it".to_vec()
            )
        );
        let mut pane = MingaSubagentPeekPane::default();
        assert!(minga_chrome_snapshot_subagent_peek_pane(chrome, &mut pane));
        assert_eq!(
            (
                pane.window_id,
                pane.peek_rect.row,
                pane.peek_rect.width,
                pane.state,
                pane.index,
                pane.sibling_count,
                pane.cursor_column,
                pane.flags
            ),
            (9, 3, 20, 2, 1, 1, 5, 3)
        );
        assert_eq!(
            [
                text(pane.token),
                text(pane.parent),
                text(pane.title),
                text(pane.elapsed),
                text(pane.brief),
                text(pane.result),
                text(pane.prompt)
            ],
            [
                b"child-1".to_vec(),
                b"Main".to_vec(),
                b"Explore the parser".to_vec(),
                b"12s".to_vec(),
                b"Look around".to_vec(),
                b"Nothing yet".to_vec(),
                b"go on".to_vec()
            ]
        );
        let mut sibling = MingaSubagentPeekSibling::default();
        assert!(minga_chrome_snapshot_subagent_peek_sibling(
            chrome,
            0,
            &mut sibling
        ));
        assert_eq!(
            (text(sibling.title), sibling.state),
            (b"Explore".to_vec(), 2)
        );
        assert!(!minga_chrome_snapshot_subagent_peek_sibling(
            chrome,
            1,
            &mut sibling
        ));
        let mut token = MingaBytes::default();
        assert!(minga_conversation_snapshot_peek_token(
            conversation,
            &mut token
        ));
        assert_eq!(text(token), b"child-1".to_vec());
        let mut info = MingaTranscript::default();
        assert!(minga_conversation_snapshot_transcript(
            conversation,
            PEEK,
            &mut info
        ));
        assert_eq!((info.seeded, info.epoch, info.message_count), (true, 3, 1));
        let child_ids = identities(conversation, PEEK);

        // The same child keeps its transcript when the pane is sent again; another child starts unseeded.
        assert_eq!(
            session.feed(&delta_with(3, 2, &peek_cmd(b"child-1"))),
            (1, 0)
        );
        let resent = session.conversation();
        let resent_chrome = session.chrome();
        assert!(!minga_chrome_snapshot_same_subagent_peek(
            resent_chrome,
            chrome
        ));
        assert!(minga_conversation_snapshot_same_transcript(
            resent,
            conversation,
            PEEK
        ));
        assert_eq!(identities(resent, PEEK), child_ids);
        assert_eq!(
            session.feed(&delta_with(4, 3, &peek_cmd(b"child-2"))),
            (1, 0)
        );
        let other = session.conversation();
        assert!(minga_conversation_snapshot_transcript(
            other, PEEK, &mut info
        ));
        assert!(!info.seeded && info.message_count == 0);
        assert_eq!(overlap(other, resent, PEEK), (0, 0));

        // A keyframe closes the peek: no metadata and no child transcript.
        assert_eq!(session.feed(&keyframe_with(5, &[])), (1, 0));
        let after_keyframe = session.conversation();
        let after_keyframe_chrome = session.chrome();
        assert!(!minga_conversation_snapshot_transcript(
            after_keyframe,
            PEEK,
            &mut info
        ));
        assert!(!minga_conversation_snapshot_peek_token(
            after_keyframe,
            &mut token
        ));
        assert!(!minga_chrome_snapshot_subagent_peek(
            after_keyframe_chrome,
            &mut peek
        ));
        assert!(minga_conversation_snapshot_same_transcript(
            after_keyframe,
            ptr::null(),
            PEEK
        ));
        assert!(!minga_conversation_snapshot_same_transcript(
            after_keyframe,
            other,
            PEEK
        ));

        for snapshot in [conversation, resent, other, after_keyframe] {
            minga_conversation_snapshot_free(snapshot);
        }
        for snapshot in [closed, chrome, resent_chrome, after_keyframe_chrome] {
            minga_chrome_snapshot_free(snapshot);
        }
        minga_core_free(session.handle);
    }
}

/// One details record: `(id, has_diff, filename, started_at, stop_key, (timestamp, footer_kind, footer_label, footer_duration, occurred_at_unix_ms))`.
type DetailsRecord<'a> = (u32, u8, &'a [u8], u64, &'a [u8], Presentation<'a>);

/// A record's local time, reply footer, and wall-clock timestamp: `(timestamp, footer_kind, footer_label, footer_duration, occurred_at_unix_ms)`.
type Presentation<'a> = (&'a [u8], u8, &'a [u8], &'a [u8], u64);

const NO_PRESENTATION: Presentation<'static> = (b"", 0, b"", b"", 0);

/// A `gui_agent_transcript_details` (0xB9) of `epoch` with one record per entry.
fn details_cmd(epoch: u32, entries: &[DetailsRecord<'_>]) -> Vec<u8> {
    let entries = entries
        .iter()
        .map(
            |(
                id,
                has_diff,
                filename,
                started_at,
                stop_key,
                (timestamp, footer_kind, label, duration, occurred_at_unix_ms),
            )| {
                // Keep the struct update so future additive 0xB9 schema PRs compile without touching this test under spec-code-separation.
                #[allow(clippy::needless_update)]
                AgentTranscriptEntryDetails {
                    id: *id,
                    has_diff: *has_diff,
                    lines_added: 5,
                    lines_removed: 2,
                    edit_filename: filename.to_vec(),
                    started_at_unix_ms: *started_at,
                    stop_key: stop_key.to_vec(),
                    timestamp: timestamp.to_vec(),
                    footer_kind: *footer_kind,
                    footer_label: label.to_vec(),
                    footer_duration: duration.to_vec(),
                    occurred_at_unix_ms: *occurred_at_unix_ms,
                    ..AgentTranscriptEntryDetails::default()
                }
            },
        )
        .collect();
    let cmd = Command::GuiAgentTranscriptDetails(GuiAgentTranscriptDetails { epoch, entries });
    let mut out = Vec::new();
    encode_command(&cmd, &mut out).unwrap();
    out
}

#[test]
fn ffi_transcript_details_read_beside_the_messages_they_annotate() {
    // SAFETY: every pointer is valid for this test, and borrows are read before their snapshot is freed.
    unsafe {
        let session = Session {
            handle: minga_core_new(),
        };
        let opcode = opcodes::GUI_AGENT_TRANSCRIPT;
        let read = |snapshot: *const MingaConversationSnapshot, which: u8, index: usize| {
            let mut out = MingaTranscriptDetails::default();
            minga_conversation_snapshot_message_details(snapshot, which, index, &mut out).then(
                || {
                    (
                        out.has_diff,
                        out.lines_added,
                        out.lines_removed,
                        text(out.edit_filename),
                        out.started_at_unix_ms,
                        text(out.stop_key),
                        (
                            text(out.timestamp),
                            out.footer_kind,
                            text(out.footer_label),
                            text(out.footer_duration),
                            out.occurred_at_unix_ms,
                        ),
                    )
                },
            )
        };
        let companion = details_cmd(
            4,
            &[
                (
                    2,
                    1,
                    b"lib/caf\xC3.ex",
                    0,
                    b"",
                    (b"8:55 PM", 1, b"Waiting for you", b"", 1_800_000_000_000),
                ),
                (
                    3,
                    2,
                    b"",
                    1_800_000_000_000,
                    b"\xE2\x8C\x98\xFF",
                    (
                        b"8:5\xFF PM",
                        9,
                        b"\xFF changed",
                        b"12 s",
                        1_800_000_060_000,
                    ),
                ),
            ],
        );
        let messages = [
            assistant(1, b"one"),
            assistant(2, b"two"),
            assistant(3, b"three"),
        ];
        let frame = [companion, transcript_cmd(opcode, 4, None, &messages)].concat();
        assert_eq!(session.feed(&keyframe_with(1, &frame)), (1, 0));
        let snapshot = session.conversation();
        assert_eq!(read(snapshot, MAIN, 0), None);
        assert_eq!(
            read(snapshot, MAIN, 1),
            Some((
                true,
                5,
                2,
                b"lib/caf\xC3.ex".to_vec(),
                0,
                Vec::new(),
                (
                    b"8:55 PM".to_vec(),
                    1,
                    b"Waiting for you".to_vec(),
                    Vec::new(),
                    1_800_000_000_000
                )
            ))
        );
        assert_eq!(
            read(snapshot, MAIN, 2),
            Some((
                false,
                5,
                2,
                Vec::new(),
                1_800_000_000_000,
                b"\xE2\x8C\x98\xFF".to_vec(),
                // A timestamp that is not UTF-8 and a footer kind the protocol does not name are held as sent: the shell decides what they show.
                (
                    b"8:5\xFF PM".to_vec(),
                    9,
                    b"\xFF changed".to_vec(),
                    b"12 s".to_vec(),
                    1_800_000_060_000
                )
            ))
        );
        assert_eq!(read(snapshot, MAIN, 3), None);
        assert_eq!(read(snapshot, PEEK, 0), None);
        assert!(!minga_conversation_snapshot_message_details(
            snapshot,
            MAIN,
            1,
            ptr::null_mut()
        ));
        assert!(!minga_conversation_snapshot_message_details(
            ptr::null(),
            MAIN,
            1,
            &mut MingaTranscriptDetails::default()
        ));
        minga_conversation_snapshot_free(snapshot);

        // A companion naming a message the update does not emit refuses the frame, which changes nothing.
        let unmatched = [
            details_cmd(4, &[(9, 1, b"", 0, b"", NO_PRESENTATION)]),
            transcript_cmd(opcode, 4, Some((0, 3)), &[assistant(4, b"four")]),
        ]
        .concat();
        assert_eq!(session.feed(&delta_with(2, 1, &unmatched)), (0, 1));
        let snapshot = session.conversation();
        assert!(read(snapshot, MAIN, 1).is_some());
        assert_eq!(read(snapshot, MAIN, 3), None);
        minga_conversation_snapshot_free(snapshot);
        minga_core_free(session.handle);
    }
}

#[test]
fn markdown_table_block_reads_alignments_header_and_body_cells() {
    let mut body = vec![0x0A, 0, 1];
    write_u32(&mut body, 42);
    body.extend_from_slice(&[0x08, 0, 2, 1, 3]); // 2 cols: left, right
    // Header cells
    write_u16(&mut body, 1);
    styled_run(&mut body, b"Situation", 0, 0, 0x01, None);
    write_u16(&mut body, 1);
    styled_run(&mut body, b"Action", 0, 0, 0x01, None);
    // 1 body row
    write_u16(&mut body, 1);
    write_u16(&mut body, 1);
    styled_run(&mut body, b"Local", 0, 0, 0, None);
    write_u16(&mut body, 2);
    styled_run(&mut body, b"mix test", 0x98BE65, 0, 0x10, None);
    styled_run(
        &mut body,
        b"docs",
        0x61AFEF,
        0,
        0x0C,
        Some(b"https://example.com"),
    );

    let frame = keyframe_with(
        1,
        &transcript_cmd(opcodes::GUI_AGENT_TRANSCRIPT, 1, None, &[(5, body)]),
    );

    unsafe {
        let session = Session {
            handle: minga_core_new(),
        };
        assert_eq!(session.feed(&frame), (1, 0));
        let snapshot = session.conversation();
        let msg = minga_conversation_snapshot_message(snapshot, MAIN, 0);
        assert!(!msg.is_null());

        let mut block = MingaTranscriptMarkdownBlock::default();
        assert!(minga_transcript_message_markdown_block(msg, 0, &mut block));
        assert_eq!(block.block_id, 42);
        assert_eq!(block.kind, 0x08);
        assert_eq!(block.table_column_count, 2);
        assert_eq!(block.table_row_count, 1);

        let mut align = 0u8;
        assert!(minga_transcript_message_markdown_table_alignment(
            msg, 0, 0, &mut align
        ));
        assert_eq!(align, 1);
        assert!(minga_transcript_message_markdown_table_alignment(
            msg, 0, 1, &mut align
        ));
        assert_eq!(align, 3);
        assert!(!minga_transcript_message_markdown_table_alignment(
            msg, 0, 2, &mut align
        ));

        let mut count = 0usize;
        assert!(minga_transcript_message_markdown_table_cell(
            msg, 0, true, 0, 0, &mut count
        ));
        assert_eq!(count, 1);
        assert!(!minga_transcript_message_markdown_table_cell(
            msg, 0, true, 1, 0, &mut count
        ));
        assert!(minga_transcript_message_markdown_table_cell(
            msg, 0, false, 0, 1, &mut count
        ));
        assert_eq!(count, 2);
        assert!(!minga_transcript_message_markdown_table_cell(
            msg, 0, false, 1, 0, &mut count
        ));

        let mut out_run = MingaTranscriptRun::default();
        assert!(minga_transcript_message_markdown_table_cell_run(
            msg,
            0,
            true,
            0,
            0,
            0,
            &mut out_run
        ));
        assert_eq!(text(out_run.text), b"Situation".to_vec());
        assert!(minga_transcript_message_markdown_table_cell_run(
            msg,
            0,
            false,
            0,
            1,
            1,
            &mut out_run
        ));
        assert_eq!(text(out_run.text), b"docs".to_vec());
        assert!(out_run.has_url);
        assert_eq!(text(out_run.url), b"https://example.com".to_vec());

        minga_conversation_snapshot_free(snapshot);
        minga_core_free(session.handle);
    }
}

#[test]
fn ffi_transcript_details_expose_turn_number() {
    // SAFETY: every pointer is valid for this test, and reads finish before the snapshot is freed.
    unsafe {
        let session = Session {
            handle: minga_core_new(),
        };
        let opcode = opcodes::GUI_AGENT_TRANSCRIPT;
        let entries = vec![
            AgentTranscriptEntryDetails {
                id: 1,
                turn_number: 1,
                ..AgentTranscriptEntryDetails::default()
            },
            AgentTranscriptEntryDetails {
                id: 2,
                turn_number: 0,
                ..AgentTranscriptEntryDetails::default()
            },
            AgentTranscriptEntryDetails {
                id: 3,
                turn_number: 2,
                ..AgentTranscriptEntryDetails::default()
            },
        ];
        let mut companion = Vec::new();
        encode_command(
            &Command::GuiAgentTranscriptDetails(GuiAgentTranscriptDetails { epoch: 5, entries }),
            &mut companion,
        )
        .unwrap();
        let messages = [
            user(1, b"first"),
            assistant(2, b"reply"),
            user(3, b"second"),
        ];
        let frame = [companion, transcript_cmd(opcode, 5, None, &messages)].concat();
        assert_eq!(session.feed(&keyframe_with(1, &frame)), (1, 0));
        let snapshot = session.conversation();
        let mut out = MingaTranscriptDetails::default();
        assert!(minga_conversation_snapshot_message_details(
            snapshot, MAIN, 0, &mut out
        ));
        assert_eq!(out.turn_number, 1);
        assert!(minga_conversation_snapshot_message_details(
            snapshot, MAIN, 1, &mut out
        ));
        assert_eq!(out.turn_number, 0);
        assert!(minga_conversation_snapshot_message_details(
            snapshot, MAIN, 2, &mut out
        ));
        assert_eq!(out.turn_number, 2);
        minga_conversation_snapshot_free(snapshot);
        minga_core_free(session.handle);
    }
}
