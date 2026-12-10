//! Truncated input for the panel and popup decoders (#5509): every golden fixture of these nine opcodes is cut at every length, and each cut must come back as a `DecodeError`, never a panic.
//!
//! As in `chrome_cut_tests`, two layers are checked. A whole command cut short is refused by `decode_command`, which for a length-prefixed opcode is the framing's doing, so each cut body is also fed straight to the decoder through a cursor that ends at the cut, which is what the decoder would see if the length prefix had been rewritten to match. None of these opcodes has an optional tail, so no cut may decode. `gui_notifications` and `gui_extension_overlay` are generated, so their generated decoders are the ones cut.

use crate::codec::{Cursor, ErrorKind};
use crate::generated::command::decode_command;
use crate::generated::decode;
use crate::hand;
use crate::test_support::{Json, base64_decode, parse_json, repo_root};

type Decode = fn(&mut Cursor<'_>) -> Result<(), ErrorKind>;

struct Case {
    message: &'static str,
    /// The opcode and any length prefix in front of the body.
    header: usize,
    /// A custom-framed body runs to the end of the packet, so the decoder alone finds the command's end.
    custom: bool,
    decode: Decode,
}

fn unit<T>(result: Result<T, ErrorKind>) -> Result<(), ErrorKind> {
    result.map(|_| ())
}

const CASES: &[Case] = &[
    Case {
        message: "gui_which_key",
        header: 1,
        custom: true,
        decode: |c| unit(hand::gui_which_key::decode(c)),
    },
    Case {
        message: "gui_minibuffer",
        header: 1,
        custom: true,
        decode: |c| unit(hand::gui_minibuffer::decode(c)),
    },
    Case {
        message: "gui_hover_popup",
        header: 1,
        custom: true,
        decode: |c| unit(hand::gui_hover_popup::decode(c)),
    },
    Case {
        message: "gui_signature_help",
        header: 1,
        custom: true,
        decode: |c| unit(hand::gui_signature_help::decode(c)),
    },
    Case {
        message: "gui_float_popup",
        header: 1,
        custom: true,
        decode: |c| unit(hand::gui_float_popup::decode(c)),
    },
    Case {
        message: "gui_notifications",
        header: 3,
        custom: false,
        decode: |c| unit(decode::decode_gui_notifications(c)),
    },
    Case {
        message: "gui_edit_timeline",
        header: 3,
        custom: false,
        decode: |c| unit(hand::gui_edit_timeline::decode(c)),
    },
    Case {
        message: "gui_extension_overlay",
        header: 3,
        custom: false,
        decode: |c| unit(decode::decode_gui_extension_overlay(c)),
    },
    Case {
        message: "gui_extension_panel",
        header: 3,
        custom: false,
        decode: |c| unit(hand::gui_extension_panel::decode(c)),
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
fn every_cut_of_every_panel_fixture_is_a_decode_error() {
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
                    (Ok(()), _) => problems.push(format!("{name} body cut to {cut} decoded")),
                }
            }
        }
    }
    assert!(problems.is_empty(), "{}", problems.join("\n"));
}

#[test]
fn every_panel_fixture_body_decodes_to_its_end_and_splits_as_one_command() {
    let fixtures = fixtures();
    for case in CASES {
        for (_, name, payload) in fixtures.iter().filter(|f| f.0 == case.message) {
            let mut cursor = Cursor {
                bytes: payload,
                pos: case.header,
            };
            assert_eq!((case.decode)(&mut cursor), Ok(()), "{name}");
            assert_eq!(cursor.pos, payload.len(), "{name}");
            let spans = crate::split_commands(payload).expect("splits");
            assert_eq!(spans.len(), 1, "{name}");
            assert_eq!(spans[0].end, payload.len(), "{name}");
        }
    }
}
