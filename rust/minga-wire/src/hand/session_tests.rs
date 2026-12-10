//! Holds the session and setup decoders (#5458) to what the golden fixtures and the conformance corpus cannot show one fixture at a time: that no cut of a real command panics or decodes, that every one of them reads whole in a recorded session, and that bytes after a framed command are refused.

use crate::corpus_tests::corpus_packets;
use crate::framing::split_commands;
use crate::generated::command::decode_command;
use crate::generated::opcodes::HAND_WRITTEN;
use crate::test_support::{Json, base64_decode, parse_json, repo_root};
use crate::{ErrorKind, Framing};

/// The 26 opcodes of #5458, with how each frames its command.
const SESSION_OPCODES: [(u8, Framing); 26] = [
    (0x10, Framing::Fixed(13)),
    (0x11, Framing::Fixed(9)),
    (0x14, Framing::Fixed(1)),
    (0x18, Framing::Len16),
    (0x1A, Framing::Len16),
    (0x15, Framing::Fixed(2)),
    (0x16, Framing::Len16),
    (0x17, Framing::Fixed(4)),
    (0x19, Framing::Fixed(2)),
    (0xAD, Framing::Len16),
    (0x1B, Framing::Fixed(16)),
    (0x1C, Framing::Fixed(24)),
    (0xA8, Framing::Fixed(11)),
    (0x50, Framing::Custom),
    (0x51, Framing::Custom),
    (0x52, Framing::Custom),
    (0x74, Framing::Custom),
    (0x92, Framing::Len16),
    (0x95, Framing::Len16),
    (0x97, Framing::Len16),
    (0x87, Framing::Len16),
    (0x90, Framing::Len32),
    (0xB2, Framing::Len16),
    (0xB7, Framing::Len32),
    (0x61, Framing::Fixed(18)),
    (0xA3, Framing::Len32),
];

fn is_session_opcode(opcode: u8) -> bool {
    SESSION_OPCODES.iter().any(|(op, _)| *op == opcode)
}

/// Every `beam_to_frontend.json` fixture of a session opcode, as its name and bytes.
fn session_fixtures() -> Vec<(String, Vec<u8>)> {
    let path = repo_root().join("test/fixtures/protocol_golden/beam_to_frontend.json");
    let text = std::fs::read_to_string(&path).unwrap();
    let fixtures = parse_json(&text).unwrap();
    let mut out = Vec::new();
    for fixture in fixtures.as_array().unwrap() {
        let opcode = fixture.get("opcode").and_then(Json::as_u64).unwrap() as u8;
        if is_session_opcode(opcode) {
            let name = fixture.get("name").and_then(Json::as_str).unwrap();
            let payload = fixture.get("payload").and_then(Json::as_str).unwrap();
            out.push((name.to_string(), base64_decode(payload).unwrap()));
        }
    }
    out
}

#[test]
fn the_list_is_the_26_hand_written_opcodes_of_this_ticket() {
    for (opcode, _) in SESSION_OPCODES {
        assert!(HAND_WRITTEN.contains(&opcode), "0x{opcode:02X}");
    }
    assert_eq!(SESSION_OPCODES.len(), 26);
}

/// A decoder given any proper prefix of a command fails with a `DecodeError`; none panics, and none reports a decoder that is not written.
#[test]
fn a_command_cut_at_every_length_is_refused() {
    let fixtures = session_fixtures();
    assert!(fixtures.len() > 80, "found {} fixtures", fixtures.len());
    for (name, payload) in fixtures {
        assert!(
            decode_command(&payload, 0).is_ok(),
            "{name} does not decode"
        );
        let mut len = 0;
        while len < payload.len() {
            match decode_command(&payload[..len], 0) {
                Ok(_) => panic!("{name} cut to {len} of {} bytes decoded", payload.len()),
                Err(e) => assert_ne!(e.kind, ErrorKind::NotDecodedYet, "{name} at {len}"),
            }
            len += 1;
        }
    }
}

/// The same cut as above, but with the length prefix rewritten to match, so the framing accepts the cut body and the decoder itself meets every truncation. A body that ends in a string or byte run that runs to the command's end may validly decode shorter; every other cut must fail.
#[test]
fn a_body_cut_at_every_length_reaches_the_decoder_and_is_refused() {
    let mut reached = 0;
    for (name, payload) in session_fixtures() {
        let width = match SESSION_OPCODES.iter().find(|(op, _)| *op == payload[0]) {
            Some((_, Framing::Len16)) => 2,
            Some((_, Framing::Len32)) => 4,
            _ => continue,
        };
        let body = &payload[1 + width..];
        let mut k = 0;
        while k < body.len() {
            let mut cut = vec![payload[0]];
            let mut index = 0;
            while index < width {
                cut.push((k >> (8 * (width - 1 - index))) as u8);
                index += 1;
            }
            cut.extend_from_slice(&body[..k]);
            match decode_command(&cut, 0) {
                Ok(_) if is_rest_string(payload[0]) => {}
                Ok(_) => panic!("{name} with its body cut to {k} of {} decoded", body.len()),
                Err(e) => assert_ne!(e.kind, ErrorKind::NotDecodedYet, "{name} at {k}"),
            }
            reached += 1;
            k += 1;
        }
    }
    assert!(reached > 1000, "only {reached} cuts reached a decoder");
}

/// A length-prefixed command whose prefix covers one byte more than its fields is refused.
#[test]
fn a_framed_command_with_a_byte_after_its_fields_is_refused() {
    let mut checked = 0;
    for (name, payload) in session_fixtures() {
        let width = match SESSION_OPCODES.iter().find(|(op, _)| *op == payload[0]) {
            Some((_, Framing::Len16)) => 2,
            Some((_, Framing::Len32)) => 4,
            _ => continue,
        };
        let mut longer = payload.clone();
        longer.push(0);
        let mut len = 0;
        let mut index = 0;
        while index < width {
            len = (len << 8) | u32::from(longer[1 + index]);
            index += 1;
        }
        len += 1;
        let mut index = 0;
        while index < width {
            longer[1 + index] = (len >> (8 * (width - 1 - index))) as u8;
            index += 1;
        }
        match decode_command(&longer, 0) {
            Err(e) if e.kind == ErrorKind::TrailingBytes => {}
            // A string that runs to the end of the command takes the extra byte as its own.
            Ok((_, end)) if end == longer.len() && is_rest_string(payload[0]) => {}
            other => panic!("{name} with a byte after its fields gave {other:?}"),
        }
        checked += 1;
    }
    assert!(checked >= 40, "only {checked} fixtures checked");
}

/// Opcodes whose body is a string or byte run that ends where the command does.
fn is_rest_string(opcode: u8) -> bool {
    matches!(opcode, 0x16 | 0x18 | 0xA3)
}

/// Every session command the conformance corpus holds decodes whole, and cut short it fails. The recorded sessions hold a spread of them; this fails if they stop holding any.
#[test]
fn the_session_commands_in_the_corpus_decode_whole() {
    let mut seen: Vec<u8> = Vec::new();
    for packet in corpus_packets() {
        for span in split_commands(&packet.bytes).unwrap() {
            if !is_session_opcode(span.opcode) {
                continue;
            }
            let command = &packet.bytes[span.start..span.end];
            match decode_command(&packet.bytes, span.start) {
                Ok((_, end)) => assert_eq!(end, span.end, "{}", packet.label),
                Err(e) => panic!("{}: opcode 0x{:02X}: {e}", packet.label, span.opcode),
            }
            let mut len = 0;
            while len < command.len() {
                assert!(
                    decode_command(&command[..len], 0).is_err(),
                    "{}: opcode 0x{:02X} cut to {len}",
                    packet.label,
                    span.opcode
                );
                len += 1;
            }
            if !seen.contains(&span.opcode) {
                seen.push(span.opcode);
            }
        }
    }
    for opcode in [0x10, 0x11, 0x74, 0x50] {
        assert!(seen.contains(&opcode), "the corpus has no 0x{opcode:02X}");
    }
}
