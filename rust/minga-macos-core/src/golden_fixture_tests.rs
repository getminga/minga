//! The core's tests read the protocol golden fixtures through minga-wire's reader (`minga_wire::test_support`, behind its `golden` feature), never through a reader of their own, so there is one interpretation of `test/fixtures/protocol_golden/` and of what counts as a match.

use minga_wire::generated::golden::GoldenValue;
use minga_wire::test_support::{Json, load_fixtures, matches, name_of, opcode_of, payload_of};
use minga_wire::{Command, decode_command};

#[test]
fn a_golden_case_loads_and_matches_through_minga_wires_reader() {
    let fixtures = load_fixtures("beam_to_frontend.json");
    let case = fixtures
        .iter()
        .find(|f| name_of(f) == "begin_frame.keyframe")
        .expect("the begin_frame.keyframe fixture");

    let payload = payload_of(case).expect("payload");
    assert_eq!(Ok(payload[0]), opcode_of(case));
    let expected = case.get("expected").expect("expected values");
    let (command, end) = decode_command(&payload, 0).expect("decode the fixture");

    assert_eq!(end, payload.len());
    let Command::BeginFrame(begin) = command else {
        panic!("decoded {command:?}, not begin_frame");
    };
    let frame_seq = expected.get("FrameSeq").expect("FrameSeq");
    assert!(frame_seq.matches_int(u64::from(begin.frame_seq)));
    assert!(matches(
        &GoldenValue::Int(u64::from(begin.generation)),
        expected.get("Generation").expect("Generation")
    ));
    assert!(!matches(
        &GoldenValue::Int(u64::from(begin.generation) + 1),
        expected.get("Generation").expect("Generation")
    ));
    assert!(Json::Null.as_bytes().is_none());
}
