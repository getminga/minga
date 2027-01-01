//! The golden spec: how a fixture is read and what counts as a match. It changes with the fixtures and their generator, never in the same pull request as a decoder or encoder (`scripts/check_spec_code_paths.py`).
//!
//! The expected values follow one format, described in `test/support/protocol_golden/wire.ex`: records are objects keyed by the protocol's field names in Go PascalCase, every integer (enums and flag bytes included) is a JSON number, a float is a number with a fraction or exponent, a string is a JSON string or `{"base64": ...}` when its bytes are not UTF-8, a fixed byte array is `{"base64": ...}`, and a sectioned body is an object keyed by section name.

use super::{
    NOT_DECODED_YET, NOT_ENCODED_YET, NOT_VALUE_COMPARED_YET, encode_outbound, hand_golden,
};
use crate::codec::{EncodeErrorKind, ErrorKind};
use crate::framing::Framing;
use crate::generated::command::{Command, decode_command, encode_command};
use crate::generated::golden::{GoldenValue, golden_decode, golden_roundtrip};
use crate::generated::opcodes::{
    BEAM_TO_FRONTEND, HAND_WRITTEN, beam_to_frontend_name, framing_of,
};
use crate::outbound::{GuiAction, Outbound};
use crate::split_commands;
use crate::test_support::{
    Json, base64_decode, load_fixtures, matches, name_of, opcode_of, parse_json, payload_of,
};

/// Decodes one fixture and checks its values, that it consumed every byte, and that its decoded value survives an encode and a second decode.
fn check(fixture: &Json) -> Result<(), String> {
    let unit = fixture
        .get("decoder")
        .and_then(Json::as_str)
        .ok_or("fixture has no decoder")?;
    let payload = base64_decode(
        fixture
            .get("payload")
            .and_then(Json::as_str)
            .ok_or("fixture has no payload")?,
    )?;
    let expected = fixture
        .get("expected")
        .ok_or("fixture has no expected values")?;
    let (value, consumed) = match golden_decode(unit, &payload) {
        None => return Err(format!("no generated decoder named {unit}")),
        Some(Err(kind)) => return Err(format!("{unit} failed with {kind:?}")),
        Some(Ok(decoded)) => decoded,
    };
    if consumed != payload.len() {
        return Err(format!(
            "{unit} consumed {consumed} of {} bytes",
            payload.len()
        ));
    }
    if !matches(&value, expected) {
        return Err(format!("{unit} decoded {value:?}, expected {expected:?}"));
    }
    if golden_roundtrip(unit, &payload) != Some(true) {
        return Err(format!(
            "{unit} does not decode to the same value after encoding"
        ));
    }
    Ok(())
}

/// Turns each fixture's outcome into failures, given the names expected to fail and the name of the list that holds them.
fn failures(
    outcomes: &[(String, Result<(), String>)],
    expected_to_fail: &[&str],
    list: &str,
) -> Vec<String> {
    let mut failures = Vec::new();
    for (name, outcome) in outcomes {
        let listed = expected_to_fail.contains(&name.as_str());
        match (outcome, listed) {
            (Ok(()), true) => failures.push(format!("{name} now passes: remove it from {list}")),
            (Err(reason), false) => failures.push(format!("{name}: {reason}")),
            _ => {}
        }
    }
    for listed in expected_to_fail {
        if !outcomes.iter().any(|(name, _)| name == listed) {
            failures.push(format!("{listed} is in {list} but has no fixture"));
        }
    }
    failures
}

/// Loads every active inbound fixture, including the overlay oracle only after its opcode is registered.
pub(super) fn inbound_fixtures() -> Vec<Json> {
    const OVERLAY: &str = "gui_overlay_collection";
    const OPCODE: u8 = 0xC6;
    let mut fixtures = load_fixtures("beam_to_frontend.json");
    match beam_to_frontend_name(OPCODE) {
        Some(OVERLAY) => {
            assert_eq!(framing_of(OPCODE), Some(Framing::Len32));
            fixtures.extend(load_fixtures("overlay_collection_commands.json"));
        }
        None => assert!(
            !BEAM_TO_FRONTEND
                .iter()
                .any(|&opcode| beam_to_frontend_name(opcode) == Some(OVERLAY)),
            "{OVERLAY} must use its reserved opcode 0xC6"
        ),
        Some(name) => panic!("opcode 0xC6 is reserved for {OVERLAY}, not {name}"),
    }
    fixtures
}

/// Decodes one inbound fixture as a whole command and checks its values.
fn check_message(fixture: &Json) -> Result<(), String> {
    let payload = payload_of(fixture)?;
    let expected = fixture
        .get("expected")
        .ok_or("fixture has no expected values")?;
    let (command, end) = match decode_command(&payload, 0) {
        Ok(decoded) => decoded,
        Err(e) => return Err(format!("decode failed with {e:?}")),
    };
    if end != payload.len() {
        return Err(format!("decoded {end} of {} bytes", payload.len()));
    }
    let value = hand_golden(&command)
        .ok_or_else(|| format!("no golden value for {} yet", command.name()))?;
    if !matches(&value, expected) {
        return Err(format!("decoded {value:?}, expected {expected:?}"));
    }
    Ok(())
}

/// Encodes one `frontend_to_beam.json` fixture and checks the bytes against the ones the BEAM decodes.
fn check_outbound(fixture: &Json) -> Result<(), String> {
    let payload = payload_of(fixture)?;
    let encoded = encode_outbound(fixture).ok_or("no encoder yet")?;
    if encoded != payload {
        return Err(format!("encoded {encoded:?}, expected {payload:?}"));
    }
    Ok(())
}

#[test]
fn every_golden_fixture_decodes_to_its_expected_values() {
    let mut outcomes: Vec<(String, Result<(), String>)> = load_fixtures("manifest.json")
        .iter()
        .map(|fixture| (name_of(fixture), check(fixture)))
        .collect();
    outcomes.extend(
        inbound_fixtures()
            .iter()
            .map(|fixture| (name_of(fixture), check_message(fixture))),
    );
    let skipped: Vec<&str> = NOT_DECODED_YET
        .iter()
        .chain(NOT_VALUE_COMPARED_YET.iter())
        .copied()
        .collect();
    let failures = failures(
        &outcomes,
        &skipped,
        "NOT_DECODED_YET / NOT_VALUE_COMPARED_YET",
    );
    assert!(
        failures.is_empty(),
        "golden fixtures failed:\n{}",
        failures.join("\n")
    );
}

#[test]
fn every_outbound_fixture_encodes_to_the_bytes_the_beam_reads() {
    let outcomes: Vec<(String, Result<(), String>)> = load_fixtures("frontend_to_beam.json")
        .iter()
        .map(|fixture| (name_of(fixture), check_outbound(fixture)))
        .collect();
    let failures = failures(&outcomes, NOT_ENCODED_YET, "NOT_ENCODED_YET");
    assert!(
        failures.is_empty(),
        "outbound golden fixtures failed:\n{}",
        failures.join("\n")
    );
}

fn declared_popover_bytes() -> Vec<u8> {
    let fixtures = load_fixtures("beam_to_frontend.json");
    let fixture = fixtures
        .iter()
        .find(|fixture| name_of(fixture) == "gui_popover_card.extension_panel_payload_actions")
        .expect("declared PopoverCard fixture");
    payload_of(fixture).expect("declared PopoverCard fixture bytes")
}

fn resize_popover_envelope(bytes: &mut [u8]) {
    let body_len = u32::try_from(bytes.len() - 5).unwrap();
    bytes[1..5].copy_from_slice(&body_len.to_be_bytes());
}

#[test]
fn popover_payload_tail_uses_declared_field_widths() {
    let bytes = declared_popover_bytes();
    // The flags byte follows the focus byte in the base PopoverCard header.
    assert_eq!(bytes[32], 0x81);
    let mut tail = vec![2, 1]; // Two declarations, starting with footer index 1.
    tail.extend_from_slice(&42_u64.to_be_bytes());
    tail.extend_from_slice(&0x1_0000_0007_u64.to_be_bytes());
    tail.extend_from_slice(b"\0\x09cafe\xCC\x81 \xCE\xBB");
    tail.push(2); // Footer index 2 with zero row, aux, and payload length.
    tail.extend_from_slice(&[0; 18]);
    assert!(bytes.ends_with(&tail));
}

#[test]
fn popover_payload_preserves_invalid_bytes_for_staging_to_reject() {
    let mut bytes = declared_popover_bytes();
    assert_eq!(bytes.split_off(bytes.len() - 2), [0, 0]);
    bytes.extend_from_slice(&[0, 1, 0xFF]);
    resize_popover_envelope(&mut bytes);

    let (Command::GuiPopoverCard(card), end) = decode_command(&bytes, 0).unwrap() else {
        panic!("expected a PopoverCard");
    };
    assert_eq!(end, bytes.len());
    assert_eq!(card.payload_actions[1].payload, [0xFF]);
    assert!(std::str::from_utf8(&card.payload_actions[1].payload).is_err());
}

#[test]
fn popover_payload_tail_stays_inside_its_envelope() {
    let mut bytes = declared_popover_bytes();
    bytes.pop(); // Truncate the last declaration's string16 length, inside a complete envelope.
    resize_popover_envelope(&mut bytes);
    let boundary = bytes.len();
    bytes.extend_from_slice(&declared_popover_bytes());
    assert_eq!(
        decode_command(&bytes, 0).unwrap_err().kind,
        ErrorKind::UnexpectedEnd
    );
    assert!(decode_command(&bytes, boundary).is_ok());

    let mut bytes = declared_popover_bytes();
    bytes.push(0);
    resize_popover_envelope(&mut bytes);
    assert_eq!(
        decode_command(&bytes, 0).unwrap_err().kind,
        ErrorKind::TrailingBytes
    );
}

#[test]
fn popover_payload_roundtrips_at_the_string16_limit() {
    let mut bytes = declared_popover_bytes();
    let payload = format!("{}!", "λ".repeat(32_767)).into_bytes();
    assert_eq!(payload.len(), usize::from(u16::MAX));

    // Replace the second declaration's final empty string from the positive fixture.
    assert_eq!(bytes.split_off(bytes.len() - 2), [0, 0]);
    bytes.extend_from_slice(&u16::MAX.to_be_bytes());
    bytes.extend_from_slice(&payload);
    resize_popover_envelope(&mut bytes);

    let (command, end) = decode_command(&bytes, 0).expect("maximum PopoverCard payload decodes");
    assert_eq!(end, bytes.len());
    let mut encoded = Vec::new();
    encode_command(&command, &mut encoded).expect("maximum PopoverCard payload encodes");
    assert_eq!(encoded, bytes);

    let Command::GuiPopoverCard(mut card) = command else {
        panic!("expected a PopoverCard");
    };
    assert_eq!(card.payload_actions[1].payload, payload);

    let fixtures = load_fixtures("frontend_to_beam.json");
    let empty = fixtures
        .iter()
        .find(|fixture| {
            name_of(fixture) == "gui_action.surface_action_payload.extension_panel_declared_empty"
        })
        .expect("empty payload action fixture");
    let mut expected = payload_of(empty).unwrap();
    assert_eq!(expected.split_off(expected.len() - 2), [0, 0]);
    expected.extend_from_slice(&u16::MAX.to_be_bytes());
    expected.extend_from_slice(&payload);

    let payload_click = |payload| {
        Outbound::GuiAction(GuiAction::SurfaceActionPayload {
            surface_id: 131,
            offer: card.offer,
            action_id: card.actions[2].action_id.clone(),
            row_id: card.payload_actions[1].row_id,
            aux_id: card.payload_actions[1].aux_id,
            payload,
        })
    };
    encoded.clear();
    crate::outbound::encode_outbound(&payload_click(payload.clone()), &mut encoded).unwrap();
    assert_eq!(encoded, expected);

    let mut overflow = payload;
    overflow.push(b'!');
    encoded.clear();
    assert_eq!(
        crate::outbound::encode_outbound(&payload_click(overflow.clone()), &mut encoded)
            .unwrap_err()
            .kind,
        EncodeErrorKind::TooLarge
    );
    card.payload_actions[1].payload = overflow;
    encoded.clear();
    assert_eq!(
        encode_command(&Command::GuiPopoverCard(card), &mut encoded)
            .unwrap_err()
            .kind,
        EncodeErrorKind::TooLarge
    );
}

/// Each inbound fixture is one whole command of its opcode, which the crate already splits, so a fixture that the framing misreads fails now rather than in a decoder's ticket. A custom-framed fixture in `NOT_DECODED_YET` may still split wrongly: its end is found by its decoder, so the crate cannot split it until that decoder reads the whole command. Every other listed fixture has framing the crate reads without decoding, so it must split.
#[test]
fn every_inbound_fixture_is_one_command_of_its_opcode() {
    let mut problems = Vec::new();
    for fixture in inbound_fixtures() {
        let name = name_of(&fixture);
        let (payload, opcode) = match (payload_of(&fixture), opcode_of(&fixture)) {
            (Ok(payload), Ok(opcode)) => (payload, opcode),
            (Err(e), _) | (_, Err(e)) => {
                problems.push(format!("{name}: {e}"));
                continue;
            }
        };
        match split_commands(&payload) {
            Ok(spans)
                if spans.len() == 1
                    && spans[0].opcode == opcode
                    && spans[0].end == payload.len() => {}
            _ if NOT_DECODED_YET.contains(&name.as_str())
                && framing_of(opcode) == Some(Framing::Custom) => {}
            other => problems.push(format!("{name}: split as {other:?}")),
        }
    }
    assert!(problems.is_empty(), "{}", problems.join("\n"));
}

/// Every hand-written opcode has at least one fixture, so no decoder lands without a check written before it.
#[test]
fn every_hand_written_opcode_has_a_fixture() {
    let fixtures = inbound_fixtures();
    let covered: Vec<u8> = fixtures
        .iter()
        .filter_map(|fixture| opcode_of(fixture).ok())
        .collect();
    let missing: Vec<u8> = HAND_WRITTEN
        .iter()
        .copied()
        .filter(|op| !covered.contains(op))
        .collect();
    assert!(
        missing.is_empty(),
        "hand-written opcodes without a fixture: {missing:#04x?}"
    );
}

#[test]
fn a_listed_fixture_that_starts_passing_fails_the_test() {
    let outcomes = vec![
        ("now_works".to_string(), Ok(())),
        (
            "still_stubbed".to_string(),
            Err("NotDecodedYet".to_string()),
        ),
        ("broken".to_string(), Err("mismatch".to_string())),
    ];
    let failures = failures(
        &outcomes,
        &["now_works", "still_stubbed", "gone"],
        "NOT_DECODED_YET",
    );
    assert_eq!(
        failures,
        vec![
            "now_works now passes: remove it from NOT_DECODED_YET".to_string(),
            "broken: mismatch".to_string(),
            "gone is in NOT_DECODED_YET but has no fixture".to_string(),
        ]
    );
}

#[test]
fn matches_reads_signed_float_and_byte_values() {
    let json = |text: &str| parse_json(text).expect("valid JSON");
    assert!(matches(&GoldenValue::Int((-2_i64) as u64), &json("-2")));
    assert!(matches(
        &GoldenValue::Int(13.5_f64.to_bits()),
        &json("13.5")
    ));
    assert!(matches(
        &GoldenValue::Int(u64::from(0.25_f32.to_bits())),
        &json("0.25")
    ));
    assert!(!matches(&GoldenValue::Int(13), &json("13.5")));
    assert!(matches(
        &GoldenValue::Bytes(vec![0xFF, 0x00]),
        &json(r#"{"base64":"/wA="}"#)
    ));
    assert!(matches(
        &GoldenValue::Bytes("λ".as_bytes().to_vec()),
        &json(r#""λ""#)
    ));
}
