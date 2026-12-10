//! The outcome of #5418: a Rust program reads a real Minga session's frames and names every message in them.
//!
//! The packets come from `test/conformance/corpus`, which `mix conformance.gen` captures from the production GUI adapter encoders, and for its `recovery` family from a real editor driving `Renderer.Server` and a capturing frontend `Manager`. Steps of kind `framed` also record where each command ends, so the split is checked against the encoder's own boundaries.

use std::collections::BTreeSet;

use crate::framing::split_commands;
use crate::generated::command::{decode_command, encode_command};
use crate::generated::opcodes::HAND_WRITTEN;
use crate::test_support::{Json, base64_decode, parse_json, repo_root};
use crate::{CommandSpan, EncodeErrorKind, ErrorKind};

/// Step kinds whose payload is BEAM output. `question_action` steps carry frontend input and are left out.
const BEAM_STEP_KINDS: [&str; 3] = ["frame", "framed", "transcript_frame"];

pub(crate) struct Packet {
    pub(crate) label: String,
    pub(crate) bytes: Vec<u8>,
    command_sizes: Option<Vec<usize>>,
}

pub(crate) fn corpus_packets() -> Vec<Packet> {
    let root = repo_root().join("test/conformance/corpus");
    let mut files = Vec::new();
    for family in
        std::fs::read_dir(&root).unwrap_or_else(|e| panic!("read {}: {e}", root.display()))
    {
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
    files.sort();
    let mut packets = Vec::new();
    for file in files {
        let transcript = parse_json(&std::fs::read_to_string(&file).unwrap()).unwrap();
        let steps = transcript
            .get("steps")
            .and_then(Json::as_array)
            .unwrap_or(&[]);
        for (index, step) in steps.iter().enumerate() {
            let label = format!(
                "{} step {index}",
                file.strip_prefix(&root).unwrap().display()
            );
            let kind = step.get("kind").and_then(Json::as_str).unwrap_or("");
            if let Some(payload) = step.get("payload_base64").and_then(Json::as_str)
                && BEAM_STEP_KINDS.contains(&kind)
            {
                let command_sizes = step
                    .get("command_sizes")
                    .and_then(Json::as_array)
                    .map(|sizes| sizes.iter().map(|s| s.as_u64().unwrap() as usize).collect());
                packets.push(Packet {
                    label: label.clone(),
                    bytes: base64_decode(payload).unwrap(),
                    command_sizes,
                });
            }
            for (n, command) in step
                .get("after_commands_base64")
                .and_then(Json::as_array)
                .unwrap_or(&[])
                .iter()
                .enumerate()
            {
                let bytes = base64_decode(command.as_str().unwrap()).unwrap();
                let size = bytes.len();
                packets.push(Packet {
                    label: format!("{label} after-command {n}"),
                    bytes,
                    command_sizes: Some(vec![size]),
                });
            }
        }
    }
    packets
}

fn split(packet: &Packet) -> Vec<CommandSpan> {
    split_commands(&packet.bytes).unwrap_or_else(|e| panic!("{}: {e}", packet.label))
}

#[test]
fn every_command_in_a_real_session_is_named_where_the_encoder_ended_it() {
    let packets = corpus_packets();
    assert!(
        packets.len() > 100,
        "expected the conformance corpus, found {} packets",
        packets.len()
    );
    let mut names = BTreeSet::new();
    for packet in &packets {
        let spans = split(packet);
        for span in &spans {
            let name = span.name().unwrap_or_else(|| {
                panic!("{}: opcode 0x{:02X} has no name", packet.label, span.opcode)
            });
            names.insert(name);
        }
        // The encoder records its own chunks, and one chunk can hold more than one command (a hidden picker is `gui_picker` then `gui_picker_preview`), so every chunk boundary must also be a command boundary.
        if let Some(sizes) = &packet.command_sizes {
            let ends: BTreeSet<usize> = spans.iter().map(|s| s.end).collect();
            let mut chunk_end = 0;
            for size in sizes {
                chunk_end += size;
                assert!(
                    ends.contains(&chunk_end),
                    "{}: no command ends where the encoder ended a chunk, at byte {chunk_end}",
                    packet.label
                );
            }
            assert_eq!(
                chunk_end,
                packet.bytes.len(),
                "{}: the recorded sizes do not cover the packet",
                packet.label
            );
        }
    }
    // Custom-framed opcodes are sized by a decoder or a hand-written `size`; these appear in the corpus.
    for custom in [
        "gui_agent_chat",
        "gui_window_overlay_delta",
        "gui_completion",
        "gui_theme",
        "set_font",
    ] {
        assert!(names.contains(custom), "the corpus no longer has {custom}");
    }
}

#[test]
fn every_generated_command_in_a_real_session_decodes_whole_and_encodes_to_the_same_bytes() {
    let mut decoded = BTreeSet::new();
    for packet in corpus_packets() {
        for span in split(&packet) {
            let bytes = &packet.bytes[span.start..span.end];
            match decode_command(&packet.bytes, span.start) {
                Ok((command, end)) => {
                    assert_eq!(
                        end,
                        span.end,
                        "{}: {} decoded to the wrong end",
                        packet.label,
                        command.name()
                    );
                    // A hand-written decoder can land before its encoder; only an opcode with an encoder is held to its bytes.
                    let mut out = Vec::new();
                    match encode_command(&command, &mut out) {
                        Ok(()) => assert_eq!(
                            out,
                            bytes,
                            "{}: {} did not encode to the bytes it was decoded from",
                            packet.label,
                            command.name()
                        ),
                        Err(e) if e.kind == EncodeErrorKind::NotEncodedYet => {}
                        Err(e) => panic!("{}: {e}", packet.label),
                    }
                    decoded.insert(command.name());
                }
                Err(e)
                    if e.kind == ErrorKind::NotDecodedYet
                        && HAND_WRITTEN.contains(&span.opcode) => {}
                Err(e) => panic!("{}: {e}", packet.label),
            }
        }
    }
    // 23 of the 26 generated opcodes are in the corpus today, and none may drop out; the rest have golden fixtures or a fixed size the generator checks.
    assert!(
        decoded.len() >= 23,
        "only {} generated opcodes decoded from the corpus: {decoded:?}",
        decoded.len()
    );
}

/// The three row opcodes are the hot path; the corpus has to keep carrying them, and every one decodes whole.
#[test]
fn every_row_command_in_a_real_session_decodes_whole() {
    use crate::generated::opcodes::{
        GUI_WINDOW_CONTENT, GUI_WINDOW_ROWS_DELTA, GUI_WINDOW_VIEWPORT_DELTA,
    };
    let row_opcodes = [
        GUI_WINDOW_CONTENT,
        GUI_WINDOW_VIEWPORT_DELTA,
        GUI_WINDOW_ROWS_DELTA,
    ];
    let mut seen = BTreeSet::new();
    for packet in corpus_packets() {
        for span in split(&packet) {
            if row_opcodes.contains(&span.opcode) {
                match decode_command(&packet.bytes, span.start) {
                    Ok((_, end)) => assert_eq!(end, span.end, "{}", packet.label),
                    Err(e) => panic!("{}: {e}", packet.label),
                }
                seen.insert(span.opcode);
            }
        }
    }
    assert_eq!(
        seen.len(),
        row_opcodes.len(),
        "the corpus no longer has every row opcode: {seen:?}"
    );
}
