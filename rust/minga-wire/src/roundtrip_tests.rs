//! The Rust peer of scripts/protocol_roundtrip_fuzz.exs. Fixture JSON is test
//! metadata; both directions also exchange the actual packet4 streams.

use std::collections::BTreeSet;
use std::fs;
use std::path::Path;

use crate::generated::opcodes::{self, framing_of};
use crate::golden_tests::{NOT_DECODED_YET, NOT_ENCODED_YET, encode_outbound, hand_golden};
use crate::test_support::{Json, matches, opcode_of, parse_json, payload_of};
use crate::{
    Command, Cursor, EncodeErrorKind, ErrorKind, Framing, MAX_PACKET_BYTES, decode_command,
    encode_command, next_command, split_commands, split_packets,
};

#[test]
#[ignore = "run by the BEAM protocol round-trip driver"]
fn beam_roundtrip() {
    let dir = std::env::var_os("MINGA_WIRE_FUZZ_DIR").expect("run the BEAM driver");
    let dir = Path::new(&dir);
    let inbound = read_json(dir, "inbound.json");
    let plan = read_json(dir, "batches.json");
    let stream = fs::read(dir.join("to_rust.packet4")).unwrap();
    check_beam_stream(
        &stream,
        inbound.as_array().unwrap(),
        plan.as_array().unwrap(),
    );
    check_malformed_stream(&stream);

    let outbound = read_json(dir, "outbound.json");
    let mut stream = Vec::new();
    for case in outbound.as_array().unwrap() {
        let name = name(case);
        let payload = match encode_outbound(case) {
            Some(payload) => payload,
            None if NOT_ENCODED_YET.contains(&name) => {
                // Keep checking BEAM decoding while the approved wire format has no Rust encoder.
                println!("{name}: replaying golden bytes while the Rust encoder is pending");
                payload_of(case).unwrap_or_else(|error| panic!("{name}: {error}"))
            }
            None => panic!("{name}: no encoder"),
        };
        stream.extend_from_slice(&u32::try_from(payload.len()).unwrap().to_be_bytes());
        stream.extend_from_slice(&payload);
    }
    fs::write(dir.join("from_rust.packet4"), stream).unwrap();
}

fn read_json(dir: &Path, file: &str) -> Json {
    let text = fs::read_to_string(dir.join(file)).unwrap_or_else(|e| panic!("{file}: {e}"));
    parse_json(&text).unwrap_or_else(|e| panic!("{file}: {e}"))
}

fn name(case: &Json) -> &str {
    case.get("name").and_then(Json::as_str).unwrap()
}

fn check_beam_stream(stream: &[u8], cases: &[Json], plan: &[Json]) {
    check_beam_stream_with(stream, cases, plan, NOT_DECODED_YET);
}

fn check_beam_stream_with(stream: &[u8], cases: &[Json], plan: &[Json], not_decoded_yet: &[&str]) {
    let packets = split_packets(stream).expect("BEAM packet4 stream must split");
    assert_eq!(packets.len(), plan.len());
    let payloads: Vec<_> = cases.iter().map(|case| payload_of(case).unwrap()).collect();
    let mut seen = BTreeSet::new();
    let mut reencoded = BTreeSet::new();
    let mut reencoded_cases = 0;
    let mut identical = 0;
    let mut section_variants = 0;
    for (packet_index, (span, batch)) in packets.iter().zip(plan).enumerate() {
        let packet = &stream[span.start..span.end];
        let batch = batch.as_array().unwrap();
        let case_index = |index: &Json| usize::try_from(index.as_u64().unwrap()).unwrap();
        let commands = split_commands(packet).unwrap_or_else(|e| {
            let names: Vec<_> = batch.iter().map(|i| name(&cases[case_index(i)])).collect();
            panic!("packet {packet_index} ({names:?}): {e}");
        });
        assert_eq!(commands.len(), batch.len(), "packet {packet_index}");
        for (span, index) in commands.iter().zip(batch) {
            let index = case_index(index);
            let case = &cases[index];
            let name = name(case);
            let opcode = opcode_of(case).unwrap();
            let payload = &payloads[index];
            assert_eq!(span.opcode, opcode, "{name}");
            assert_eq!(
                &packet[span.start..span.end],
                payload,
                "{name}: command boundary"
            );
            if not_decoded_yet.contains(&name) {
                // Keep checking framing while the approved wire format has no Rust decoder.
                assert!(
                    decode_command(packet, span.start).is_err(),
                    "{name} now decodes: remove it from NOT_DECODED_YET"
                );
                if seen.insert(index) {
                    println!("{name}: skipping decode checks while the Rust decoder is pending");
                }
                continue;
            }
            let (command, end) = decode_command(packet, span.start)
                .unwrap_or_else(|e| panic!("{name} at {}: {e}", span.start));
            assert_eq!(end, span.end, "{name}: decode boundary");
            assert_value(case, &command);

            if seen.insert(index) {
                if let Some(same_bytes) = check_reencode(case, &command, payload) {
                    reencoded.insert(opcode);
                    reencoded_cases += 1;
                    identical += usize::from(same_bytes);
                }
                check_truncated_command(name, payload, opcode);
                if opcode == opcodes::CLIPBOARD_WRITE {
                    check_clipboard_lengths(name, payload);
                }
                section_variants += usize::from(check_unknown_section(case, payload, opcode));
            }
        }
    }
    assert_eq!(
        seen.len(),
        cases.len(),
        "inbound cases omitted from batch plan"
    );
    println!(
        "{} packets, {section_variants} unknown-section variants; {reencoded_cases} cases re-encoded across {} opcodes ({identical} byte-identical)",
        packets.len(),
        reencoded.len()
    );
}

fn assert_value(case: &Json, command: &Command) {
    let name = name(case);
    assert_eq!(
        Some(command.name()),
        case.get("message").and_then(Json::as_str),
        "{name}"
    );
    let expected = case.get("expected").unwrap();
    let value = hand_golden(command).expect("decoded command must have a value projection");
    assert!(
        matches(&value, expected),
        "{name}: Rust read {value:?}, expected {expected:?}"
    );
}

fn check_reencode(case: &Json, command: &Command, original: &[u8]) -> Option<bool> {
    let mut encoded = Vec::new();
    match encode_command(command, &mut encoded) {
        Ok(()) => {}
        Err(e) if e.kind == EncodeErrorKind::NotEncodedYet => return None,
        Err(e) => panic!("{}: cannot re-encode: {e}", name(case)),
    }
    let (again, end) =
        decode_command(&encoded, 0).unwrap_or_else(|e| panic!("{}: {e}", name(case)));
    assert_eq!(
        end,
        encoded.len(),
        "{}: encoded command boundary",
        name(case)
    );
    assert_value(case, &again);
    let mut canonical = Vec::new();
    encode_command(&again, &mut canonical).unwrap();
    assert_eq!(
        encoded,
        canonical,
        "{}: canonical bytes changed",
        name(case)
    );
    if encoded == original {
        return Some(true);
    }
    // Section IDs choose the field; changing their order is harmless, but
    // repeated sections of the same ID still have to preserve chunk order.
    let wide = match framing_of(original[0]) {
        Some(Framing::Sectioned) => false,
        Some(Framing::Sectioned32) => true,
        _ => panic!("{}: re-encoded bytes differ from the BEAM", name(case)),
    };
    assert_eq!(
        sections(&encoded, wide),
        sections(original, wide),
        "{}",
        name(case)
    );
    println!(
        "{}: Rust reordered sections without changing their bytes",
        name(case)
    );
    Some(false)
}

fn sections(command: &[u8], wide: bool) -> Vec<&[u8]> {
    let mut cursor = Cursor::new(command);
    cursor.read_u8().unwrap(); // opcode
    let count = cursor.read_u8().unwrap();
    let mut sections = Vec::with_capacity(usize::from(count));
    for _ in 0..count {
        let start = cursor.pos;
        cursor.read_u8().unwrap(); // section ID
        let len = if wide {
            cursor.read_u32().unwrap() as usize
        } else {
            usize::from(cursor.read_u16().unwrap())
        };
        cursor.skip(len).unwrap();
        sections.push(&command[start..cursor.pos]);
    }
    assert!(cursor.is_at_end());
    sections.sort_by_key(|section| section[0]);
    sections
}

fn check_truncated_command(name: &str, payload: &[u8], opcode: u8) {
    // A custom command may have a shorter legal form. For explicitly framed
    // commands, keeping the original header and removing a byte cannot fit.
    let framing = framing_of(opcode).unwrap();
    if payload.len() > 1 && framing != Framing::Custom {
        let cut = &payload[..payload.len() - 1];
        assert_eq!(
            next_command(cut, 0).unwrap_err().kind,
            ErrorKind::UnexpectedEnd,
            "{name}"
        );
    }
}

fn check_unknown_section(case: &Json, payload: &[u8], opcode: u8) -> bool {
    let length: &[u8] = match framing_of(opcode) {
        Some(Framing::Sectioned) => &[0, 2],
        Some(Framing::Sectioned32) => &[0, 0, 0, 2],
        _ => return false,
    };
    let mut packet = payload.to_vec();
    packet[1] = packet[1].checked_add(1).expect("room for a section");
    packet.push(0xFF); // not assigned to a section in either vocabulary
    packet.extend_from_slice(length);
    packet.extend_from_slice(&[0x90, 0]);
    let (command, end) = decode_command(&packet, 0)
        .unwrap_or_else(|e| panic!("{} with unknown section: {e}", name(case)));
    assert_eq!(
        end,
        packet.len(),
        "{}: unknown section boundary",
        name(case)
    );
    assert_value(case, &command);
    assert_eq!(
        next_command(&packet[..end - 1], 0).unwrap_err().kind,
        ErrorKind::UnexpectedEnd
    );
    true
}

fn check_clipboard_lengths(name: &str, payload: &[u8]) {
    // The command envelope still fits. Its text length must be confined
    // to that window; a short length leaves trailing bytes in the window.
    let text_len = u32::try_from(payload.len() - 10).unwrap();
    let mut clipboard = payload.to_vec();
    clipboard.push(opcodes::RENDERER_SHUTDOWN);
    let following = next_command(&clipboard, 0).unwrap().end;
    assert_eq!(following, payload.len(), "{name}");
    assert_eq!(
        next_command(&clipboard, following).unwrap().name(),
        Some("renderer_shutdown")
    );
    clipboard[6..10].copy_from_slice(&(text_len + 1).to_be_bytes());
    assert_eq!(
        decode_command(&clipboard, 0).unwrap_err().kind,
        ErrorKind::UnexpectedEnd,
        "{name}"
    );
    if text_len > 0 {
        clipboard[6..10].copy_from_slice(&(text_len - 1).to_be_bytes());
        assert_eq!(
            decode_command(&clipboard, 0).unwrap_err().kind,
            ErrorKind::TrailingBytes,
            "{name}"
        );
    }
}

fn check_malformed_stream(stream: &[u8]) {
    for cut in [1, 2, 3, stream.len() - 1] {
        assert_eq!(
            split_packets(&stream[..cut]).unwrap_err().kind,
            ErrorKind::UnexpectedEnd
        );
    }
    let over_limit = u32::try_from(MAX_PACKET_BYTES + 1).unwrap().to_be_bytes();
    assert_eq!(
        split_packets(&over_limit).unwrap_err().kind,
        ErrorKind::PacketTooLarge
    );

    // Retired low opcodes stop the batch; the high retired values can only
    // be skipped when carried in the documented u16 unknown-opcode envelope.
    for opcode in [0x12, 0x13, 0x75, 0x85] {
        let packet = [opcode, 0, 0, opcodes::RENDERER_SHUTDOWN];
        assert_eq!(
            split_commands(&packet).unwrap_err().kind,
            ErrorKind::UnknownOpcode
        );
    }
    for opcode in [0x9A, 0x9B, 0x9F, 0xB3, 0xB5, 0xBA] {
        let packet = [opcode, 0, 2, 0xFE, 0xFF, opcodes::RENDERER_SHUTDOWN];
        assert_eq!(
            decode_command(&packet, 0).unwrap_err().kind,
            ErrorKind::UnknownOpcode
        );
        let commands = split_commands(&packet).unwrap();
        assert_eq!(commands.len(), 2);
        assert_eq!(commands[0].name(), None);
        assert_eq!(commands[1].start, commands[0].end);
        assert_eq!(commands[1].name(), Some("renderer_shutdown"));
        assert_eq!(
            split_commands(&packet[..4]).unwrap_err().kind,
            ErrorKind::UnexpectedEnd
        );
    }
    let launchpad_v1 = [opcodes::GUI_EMPTY_STATE, 0, 1, 1];
    assert_eq!(
        decode_command(&launchpad_v1, 0).unwrap_err().kind,
        ErrorKind::UnknownEnumValue
    );
}

fn packet4(payload: &[u8]) -> Vec<u8> {
    let mut stream = Vec::with_capacity(4 + payload.len());
    stream.extend_from_slice(&u32::try_from(payload.len()).unwrap().to_be_bytes());
    stream.extend_from_slice(payload);
    stream
}

fn encode_base64(bytes: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let b0 = u32::from(chunk[0]);
        let b1 = u32::from(chunk.get(1).copied().unwrap_or(0));
        let b2 = u32::from(chunk.get(2).copied().unwrap_or(0));
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((n >> 18) & 0x3F) as usize] as char);
        out.push(TABLE[((n >> 12) & 0x3F) as usize] as char);
        out.push(if chunk.len() > 1 {
            TABLE[((n >> 6) & 0x3F) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TABLE[(n & 0x3F) as usize] as char
        } else {
            '='
        });
    }
    out
}

fn fixture(name: &str, opcode: u8, payload: &[u8]) -> Json {
    Json::Object(vec![
        ("name".into(), Json::String(name.into())),
        ("opcode".into(), Json::Number(opcode.to_string())),
        ("payload".into(), Json::String(encode_base64(payload))),
    ])
}

#[test]
fn check_beam_stream_honors_not_decoded_yet() {
    let plan = parse_json("[[0]]").unwrap();
    let plan = plan.as_array().unwrap();

    // A pending fixture that fails decoding is accepted once its boundary matches.
    let pending_payload = [opcodes::GUI_EMPTY_STATE, 0, 1, 1];
    let pending_case = fixture(
        "gui_empty_state.pending",
        opcodes::GUI_EMPTY_STATE,
        &pending_payload,
    );
    let pending_stream = packet4(&pending_payload);
    check_beam_stream_with(
        &pending_stream,
        &[pending_case],
        plan,
        &["gui_empty_state.pending"],
    );

    // The boundary assertion still runs for pending fixtures.
    let wrong_payload_case = fixture(
        "gui_empty_state.pending",
        opcodes::GUI_EMPTY_STATE,
        &[opcodes::GUI_EMPTY_STATE, 0, 1, 2],
    );
    let boundary_err = std::panic::catch_unwind(|| {
        check_beam_stream_with(
            &pending_stream,
            &[wrong_payload_case],
            plan,
            &["gui_empty_state.pending"],
        );
    })
    .expect_err("mismatched pending boundary must panic");
    let boundary_msg = boundary_err
        .downcast_ref::<String>()
        .map(String::as_str)
        .or_else(|| boundary_err.downcast_ref::<&str>().copied())
        .unwrap_or_default();
    assert!(
        boundary_msg.contains("command boundary"),
        "unexpected panic: {boundary_msg}"
    );

    // A fixture that already decodes must be removed from NOT_DECODED_YET.
    let decoding_payload = [opcodes::RENDERER_SHUTDOWN];
    let decoding_case = fixture(
        "renderer_shutdown.stale",
        opcodes::RENDERER_SHUTDOWN,
        &decoding_payload,
    );
    let decoding_stream = packet4(&decoding_payload);
    let stale_err = std::panic::catch_unwind(|| {
        check_beam_stream_with(
            &decoding_stream,
            &[decoding_case],
            plan,
            &["renderer_shutdown.stale"],
        );
    })
    .expect_err("stale NOT_DECODED_YET entry must panic");
    let stale_msg = stale_err
        .downcast_ref::<String>()
        .map(String::as_str)
        .or_else(|| stale_err.downcast_ref::<&str>().copied())
        .unwrap_or_default();
    assert!(
        stale_msg.contains("remove it from NOT_DECODED_YET"),
        "unexpected panic: {stale_msg}"
    );
}
