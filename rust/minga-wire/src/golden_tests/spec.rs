//! The golden spec: how a fixture is read and what counts as a match. It changes with the fixtures and their generator, never in the same pull request as a decoder or encoder (`scripts/check_spec_code_paths.py`).
//!
//! The expected values follow one format, described in `test/support/protocol_golden/wire.ex`: records are objects keyed by the protocol's field names in Go PascalCase, every integer (enums and flag bytes included) is a JSON number, a float is a number with a fraction or exponent, a string is a JSON string or `{"base64": ...}` when its bytes are not UTF-8, a fixed byte array is `{"base64": ...}`, and a sectioned body is an object keyed by section name.

use super::{
    NOT_DECODED_YET, NOT_ENCODED_YET, NOT_VALUE_COMPARED_YET, encode_outbound, hand_golden,
};
use crate::framing::Framing;
use crate::generated::command::decode_command;
use crate::generated::golden::{GoldenValue, golden_decode, golden_roundtrip};
use crate::generated::opcodes::{HAND_WRITTEN, framing_of};
use crate::split_commands;
use crate::test_support::{Json, base64_decode, parse_json, repo_root};

/// Compares a decoded value with the manifest's expected JSON. A JSON null and an empty list are the same, as in the Go test: an absent counted array is written either way. A negative number matches a signed field converted with `i64::from(v) as u64`, a number with a fraction or exponent matches a float field held as its IEEE 754 bits (`f64::to_bits`, or `f32::to_bits` widened), and `{"base64": ...}` holds bytes that are not UTF-8 text.
fn matches(got: &GoldenValue, want: &Json) -> bool {
    match (got, want) {
        (GoldenValue::Int(n), Json::Number(text)) => match want.as_u64() {
            Some(expected) => expected == *n,
            None if text.contains(['.', 'e', 'E']) => text
                .parse::<f64>()
                .is_ok_and(|v| v.to_bits() == *n || u64::from((v as f32).to_bits()) == *n),
            None => text.parse::<i64>().is_ok_and(|v| v as u64 == *n),
        },
        (GoldenValue::Bytes(bytes), Json::String(text)) => bytes.as_slice() == text.as_bytes(),
        (GoldenValue::Bytes(bytes), Json::Object(_)) => want
            .get("base64")
            .and_then(Json::as_str)
            .is_some_and(|encoded| base64_decode(encoded).as_deref() == Ok(bytes.as_slice())),
        (GoldenValue::List(items), Json::Null) => items.is_empty(),
        (GoldenValue::List(items), Json::Array(wants)) => {
            items.len() == wants.len() && items.iter().zip(wants).all(|(g, w)| matches(g, w))
        }
        (GoldenValue::Map(fields), Json::Object(wants)) => {
            fields.len() == wants.len()
                && fields
                    .iter()
                    .all(|(key, value)| want.get(key).is_some_and(|w| matches(value, w)))
        }
        _ => false,
    }
}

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

/// The fixtures in one file under `test/fixtures/protocol_golden/`.
fn load_fixtures(file: &str) -> Vec<Json> {
    let path = repo_root().join("test/fixtures/protocol_golden").join(file);
    let text =
        std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("read {}: {e}", path.display()));
    let fixtures = parse_json(&text)
        .unwrap_or_else(|e| panic!("parse {}: {e}", path.display()))
        .as_array()
        .unwrap_or_else(|| panic!("{} is not a list of fixtures", path.display()))
        .to_vec();
    assert!(!fixtures.is_empty(), "{} is empty", path.display());
    fixtures
}

fn name_of(fixture: &Json) -> String {
    fixture
        .get("name")
        .and_then(Json::as_str)
        .unwrap_or("?")
        .to_string()
}

fn payload_of(fixture: &Json) -> Result<Vec<u8>, String> {
    base64_decode(
        fixture
            .get("payload")
            .and_then(Json::as_str)
            .ok_or("fixture has no payload")?,
    )
}

fn opcode_of(fixture: &Json) -> Result<u8, String> {
    fixture
        .get("opcode")
        .and_then(Json::as_u64)
        .and_then(|op| u8::try_from(op).ok())
        .ok_or_else(|| "fixture has no opcode".to_string())
}

/// Decodes one `beam_to_frontend.json` fixture as a whole command and checks its values.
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
        load_fixtures("beam_to_frontend.json")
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

/// Each inbound fixture is one whole command of its opcode, which the crate already splits, so a fixture that the framing misreads fails now rather than in a decoder's ticket. A custom-framed fixture in `NOT_DECODED_YET` may still split wrongly: its end is found by its decoder, so the crate cannot split it until that decoder reads the whole command. Every other listed fixture has framing the crate reads without decoding, so it must split.
#[test]
fn every_inbound_fixture_is_one_command_of_its_opcode() {
    let mut problems = Vec::new();
    for fixture in load_fixtures("beam_to_frontend.json") {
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
    let fixtures = load_fixtures("beam_to_frontend.json");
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
