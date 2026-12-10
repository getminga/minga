//! Truncated input for the chrome decoders (#5459): every golden fixture of these opcodes is cut at every length, and each cut must come back as a `DecodeError`, never a panic.
//!
//! Two layers are checked. A whole command cut short is refused by `decode_command`, which for a length-prefixed or sectioned opcode is the framing's doing. So each cut body is also fed straight to the hand decoder, through a cursor that ends at the cut, which is what the decoder would see if the length prefix had been rewritten to match: the decoder itself must refuse it. The only cuts a decoder may accept are those that leave a whole, shorter command, which happens only where the protocol makes a tail optional.

use crate::codec::{Cursor, ErrorKind};
use crate::generated::command::decode_command;
use crate::hand;
use crate::test_support::{Json, base64_decode, parse_json, repo_root};

type Decode = fn(&mut Cursor<'_>) -> Result<(), ErrorKind>;

struct Case {
    message: &'static str,
    /// The opcode and any length prefix in front of the body.
    header: usize,
    /// A custom-framed body runs to the end of the packet, so the decoder alone finds the command's end.
    custom: bool,
    /// Whether the body ends in an optional tail, so a cut at a boundary inside it is a whole, shorter command.
    optional_tail: bool,
    decode: Decode,
}

fn unit<T>(result: Result<T, ErrorKind>) -> Result<(), ErrorKind> {
    result.map(|_| ())
}

const CASES: &[Case] = &[
    Case {
        message: "gui_status_bar",
        header: 1,
        custom: false,
        optional_tail: false,
        decode: |c| unit(hand::gui_status_bar::decode(c)),
    },
    Case {
        message: "gui_picker_preview",
        header: 1,
        custom: true,
        optional_tail: false,
        decode: |c| unit(hand::gui_picker_preview::decode(c)),
    },
    Case {
        message: "gui_split_separators",
        header: 1,
        custom: true,
        optional_tail: false,
        decode: |c| unit(hand::gui_split_separators::decode(c)),
    },
    Case {
        message: "gui_indent_guides",
        header: 3,
        custom: false,
        // The indent levels are optional.
        optional_tail: true,
        decode: |c| unit(hand::gui_indent_guides::decode(c)),
    },
    Case {
        message: "gui_file_tree",
        header: 5,
        custom: false,
        // The empty list and the close hint are optional.
        optional_tail: true,
        decode: |c| unit(hand::gui_file_tree::decode(c)),
    },
    Case {
        message: "gui_file_tree_selection",
        header: 3,
        custom: false,
        optional_tail: false,
        decode: |c| unit(hand::gui_file_tree_selection::decode(c)),
    },
    Case {
        message: "gui_hover_action",
        header: 3,
        custom: false,
        optional_tail: false,
        decode: |c| unit(hand::gui_hover_action::decode(c)),
    },
    Case {
        message: "gui_observatory",
        header: 5,
        custom: false,
        // The sections have no count, so a cut between two sections leaves a whole payload.
        optional_tail: true,
        decode: |c| unit(hand::gui_observatory::decode(c)),
    },
    Case {
        message: "gui_sidebars",
        header: 5,
        custom: false,
        optional_tail: false,
        decode: |c| unit(hand::gui_sidebars::decode(c)),
    },
    Case {
        message: "gui_window_overlay_delta",
        header: 1,
        custom: true,
        optional_tail: false,
        decode: |c| unit(hand::gui_window_overlay_delta::decode(c)),
    },
    Case {
        message: "gui_empty_state",
        header: 3,
        custom: false,
        optional_tail: false,
        decode: |c| unit(hand::gui_empty_state::decode(c)),
    },
    Case {
        message: "gui_completion_selection",
        header: 3,
        custom: false,
        optional_tail: false,
        decode: |c| unit(hand::gui_completion_selection::decode(c)),
    },
    Case {
        message: "gui_picker_selection",
        header: 3,
        custom: false,
        optional_tail: false,
        decode: |c| unit(hand::gui_picker_selection::decode(c)),
    },
    Case {
        message: "gui_resident_semantics",
        header: 5,
        custom: false,
        optional_tail: false,
        decode: |c| unit(hand::gui_resident_semantics::decode(c)),
    },
    Case {
        message: "gui_agent_help",
        header: 5,
        custom: false,
        optional_tail: false,
        decode: |c| unit(hand::gui_agent_help::decode(c)),
    },
];

fn fixtures() -> Vec<(String, String, Vec<u8>)> {
    let path = repo_root().join("test/fixtures/protocol_golden/beam_to_frontend.json");
    let text = std::fs::read_to_string(&path).expect("read the inbound fixtures");
    let json = parse_json(&text).expect("parse the inbound fixtures");
    let mut out = Vec::new();
    for fixture in json.as_array().expect("a list of fixtures") {
        let message = fixture.get("message").and_then(Json::as_str).unwrap_or("");
        let name = fixture.get("name").and_then(Json::as_str).unwrap_or("?");
        let payload = fixture
            .get("payload")
            .and_then(Json::as_str)
            .expect("a payload");
        out.push((
            message.to_string(),
            name.to_string(),
            base64_decode(payload).expect("base64"),
        ));
    }
    out
}

#[test]
fn every_cut_of_every_chrome_fixture_is_a_decode_error() {
    let fixtures = fixtures();
    let mut problems = Vec::new();
    for case in CASES {
        let mine: Vec<_> = fixtures.iter().filter(|f| f.0 == case.message).collect();
        assert!(!mine.is_empty(), "no fixtures for {}", case.message);
        for (_, name, payload) in mine {
            // The whole command, cut short.
            for cut in 0..payload.len() {
                match decode_command(&payload[..cut], 0) {
                    Err(e) if e.kind != ErrorKind::NotDecodedYet => {}
                    other => problems.push(format!("{name} cut to {cut} bytes: {other:?}")),
                }
            }
            // The body alone, cut short, so the decoder itself sees the end.
            for cut in case.header..payload.len() {
                let mut cursor = Cursor {
                    bytes: &payload[..cut],
                    pos: case.header,
                };
                match ((case.decode)(&mut cursor), cursor.pos == cut) {
                    (Err(ErrorKind::NotDecodedYet), _) => {
                        problems.push(format!("{name} body cut to {cut}: NotDecodedYet"))
                    }
                    (Err(_), _) => {}
                    // A framed decoder that stops short is refused as `TrailingBytes` by the caller.
                    (Ok(()), false) if !case.custom => {}
                    // A whole, shorter command where the tail is optional.
                    (Ok(()), true) if case.optional_tail => {}
                    (Ok(()), _) => problems.push(format!("{name} body cut to {cut} decoded")),
                }
            }
        }
    }
    assert!(problems.is_empty(), "{}", problems.join("\n"));
}

#[test]
fn every_chrome_fixture_body_decodes_to_its_end() {
    let fixtures = fixtures();
    for case in CASES {
        for (_, name, payload) in fixtures.iter().filter(|f| f.0 == case.message) {
            let mut cursor = Cursor {
                bytes: payload,
                pos: case.header,
            };
            assert_eq!((case.decode)(&mut cursor), Ok(()), "{name}");
            assert_eq!(cursor.pos, payload.len(), "{name}");
        }
    }
}
