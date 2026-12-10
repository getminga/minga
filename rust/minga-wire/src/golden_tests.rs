//! Runs every cross-language golden fixture (`test/fixtures/protocol_golden/manifest.json`, written by `MIX_ENV=test mix protocol.golden` from the production Elixir encoders) through the generated decoders, as the Go test does.

use crate::generated::golden::{GoldenValue, golden_decode, golden_roundtrip};
use crate::test_support::{Json, base64_decode, parse_json, repo_root};

/// Fixtures whose decoder is not written yet, by fixture name. They must fail; the test fails when one starts passing, so the ticket that lands a decoder removes its fixtures from this list. Every fixture in the manifest today is a schema-generated unit, so the list is empty.
const NOT_DECODED_YET: &[&str] = &[];

/// Compares a decoded value with the manifest's expected JSON. A JSON null and an empty list are the same, as in the Go test: an absent counted array is written either way.
fn matches(got: &GoldenValue, want: &Json) -> bool {
    match (got, want) {
        (GoldenValue::Int(n), Json::Number(_)) => want.as_u64() == Some(*n),
        (GoldenValue::Bytes(bytes), Json::String(text)) => bytes.as_slice() == text.as_bytes(),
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

/// Turns each fixture's outcome into failures, given the names expected to fail.
fn failures(outcomes: &[(String, Result<(), String>)], not_decoded_yet: &[&str]) -> Vec<String> {
    let mut failures = Vec::new();
    for (name, outcome) in outcomes {
        let listed = not_decoded_yet.contains(&name.as_str());
        match (outcome, listed) {
            (Ok(()), true) => failures.push(format!(
                "{name} now decodes: remove it from NOT_DECODED_YET"
            )),
            (Err(reason), false) => failures.push(format!("{name}: {reason}")),
            _ => {}
        }
    }
    for listed in not_decoded_yet {
        if !outcomes.iter().any(|(name, _)| name == listed) {
            failures.push(format!(
                "{listed} is in NOT_DECODED_YET but not in the manifest"
            ));
        }
    }
    failures
}

#[test]
fn every_golden_fixture_decodes_to_its_expected_values() {
    let path = repo_root().join("test/fixtures/protocol_golden/manifest.json");
    let text =
        std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("read {}: {e}", path.display()));
    let manifest = parse_json(&text).unwrap();
    let fixtures = manifest
        .as_array()
        .expect("the manifest is a list of fixtures");
    assert!(!fixtures.is_empty(), "the golden manifest is empty");
    let outcomes: Vec<(String, Result<(), String>)> = fixtures
        .iter()
        .map(|fixture| {
            let name = fixture
                .get("name")
                .and_then(Json::as_str)
                .unwrap_or("?")
                .to_string();
            (name, check(fixture))
        })
        .collect();
    let failures = failures(&outcomes, NOT_DECODED_YET);
    assert!(
        failures.is_empty(),
        "golden fixtures failed:\n{}",
        failures.join("\n")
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
    let failures = failures(&outcomes, &["now_works", "still_stubbed", "gone"]);
    assert_eq!(
        failures,
        vec![
            "now_works now decodes: remove it from NOT_DECODED_YET".to_string(),
            "broken: mismatch".to_string(),
            "gone is in NOT_DECODED_YET but not in the manifest".to_string(),
        ]
    );
}
