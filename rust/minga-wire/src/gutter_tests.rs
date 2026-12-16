//! Tests for repeatable `gui_gutter` counted-array sections across multiple chunks.

use crate::codec::{EncodeErrorKind, ErrorKind};
use crate::generated::command::{Command, decode_command, encode_command};
use crate::generated::encode::{
    encode_gui_gutter_authorship_added, encode_gui_gutter_authorship_removed,
    encode_gui_gutter_diagnostic_overview_marks, encode_gui_gutter_resident_overrides,
    encode_gui_gutter_review_marks,
};
use crate::generated::messages::{
    GuiGutter, GutterAuthoredRegion, GutterDiagnosticMark, GutterEntry, GutterReviewMark,
};
use crate::generated::opcodes;

fn push_section(packet: &mut Vec<u8>, id: u8, body: &[u8]) {
    packet.push(id);
    let len = u16::try_from(body.len()).expect("section fits in u16");
    packet.extend_from_slice(&len.to_be_bytes());
    packet.extend_from_slice(body);
}

fn build_gutter_packet(sections: &[(u8, Vec<u8>)]) -> Vec<u8> {
    let mut packet = Vec::new();
    packet.push(opcodes::GUI_GUTTER);
    packet.push(u8::try_from(sections.len()).expect("section count fits in u8"));
    for (id, body) in sections {
        push_section(&mut packet, *id, body);
    }
    packet
}

fn encode_round_trip(command: &Command) -> Vec<u8> {
    let mut packet = Vec::new();
    encode_command(command, &mut packet).expect("gutter encodes");
    let (decoded, end) = decode_command(&packet, 0).expect("encoded gutter decodes");
    assert_eq!(end, packet.len());
    assert_eq!(&decoded, command);
    packet
}

fn authored_region(line: u32) -> GutterAuthoredRegion {
    GutterAuthoredRegion {
        role: 0,
        unit: u64::from(line) + 1,
        first_line: line,
        first_column: line % 80,
        last_line: line,
    }
}

#[test]
fn decodes_multi_chunk_resident_overrides_in_order() {
    let chunk1 = vec![
        GutterEntry {
            buf_line: 1,
            display_type: 0,
            sign_type: 1,
            fold_end_line: u32::MAX,
            sign_fg: 0,
            sign_text: Vec::new(),
        },
        GutterEntry {
            buf_line: 2,
            display_type: 0,
            sign_type: 8,
            fold_end_line: u32::MAX,
            sign_fg: 0x00FF_00AA,
            sign_text: b"OK".to_vec(),
        },
    ];
    let chunk2 = vec![GutterEntry {
        buf_line: 10,
        display_type: 1,
        sign_type: 8,
        fold_end_line: 15,
        sign_fg: 0x0011_2233,
        sign_text: b"!".to_vec(),
    }];

    let mut b1 = Vec::new();
    encode_gui_gutter_resident_overrides(&chunk1, &mut b1).unwrap();
    let mut b2 = Vec::new();
    encode_gui_gutter_resident_overrides(&chunk2, &mut b2).unwrap();

    let packet = build_gutter_packet(&[(0x05, b1), (0x05, b2)]);
    let (cmd, end) = decode_command(&packet, 0).expect("multi-chunk resident_overrides decodes");
    assert_eq!(end, packet.len());
    let Command::GuiGutter(gutter) = cmd else {
        panic!("expected GuiGutter");
    };
    let mut expected = chunk1;
    expected.extend(chunk2);
    assert_eq!(gutter.resident_overrides, Some(expected));
}

#[test]
fn round_trips_multi_chunk_authorship_added_over_3120_regions_in_order() {
    // 65,533 / 21 = 3,120 regions max per chunk; split 3,300 regions across two chunks.
    let all: Vec<GutterAuthoredRegion> = (0..3300).map(authored_region).collect();
    let (chunk1, chunk2) = all.split_at(3120);

    let mut b1 = Vec::new();
    encode_gui_gutter_authorship_added(chunk1, &mut b1).unwrap();
    let mut b2 = Vec::new();
    encode_gui_gutter_authorship_added(chunk2, &mut b2).unwrap();

    let packet = build_gutter_packet(&[(0x07, b1), (0x07, b2)]);
    let (cmd, end) = decode_command(&packet, 0).expect("multi-chunk authorship_added decodes");
    assert_eq!(end, packet.len());
    let Command::GuiGutter(gutter) = &cmd else {
        panic!("expected GuiGutter");
    };
    assert_eq!(gutter.authorship_added.as_deref(), Some(all.as_slice()));
    assert_eq!(encode_round_trip(&cmd), packet);
}

#[test]
fn round_trips_an_empty_repeatable_array_without_emitting_absent_arrays() {
    let command = Command::GuiGutter(GuiGutter {
        resident_overrides: Some(Vec::new()),
        diagnostic_overview_marks: Some(Vec::new()),
        ..GuiGutter::default()
    });

    assert_eq!(
        encode_round_trip(&command),
        build_gutter_packet(&[(0x05, vec![0, 0]), (0x0B, vec![0, 0])])
    );
}

#[test]
fn round_trips_variable_sized_resident_overrides_at_the_byte_limit() {
    let custom_sign = |buf_line, text_bytes| GutterEntry {
        buf_line,
        sign_type: 8,
        sign_text: vec![b'x'; text_bytes],
        ..GutterEntry::default()
    };
    // 243 * 269 + 166 + the two-byte count exactly fills a u16 section.
    let mut overrides: Vec<_> = (0..243).map(|line| custom_sign(line, 255)).collect();
    overrides.push(custom_sign(243, 152));
    overrides.push(GutterEntry {
        buf_line: 244,
        ..GutterEntry::default()
    });

    let packet = encode_round_trip(&Command::GuiGutter(GuiGutter {
        resident_overrides: Some(overrides),
        ..GuiGutter::default()
    }));
    assert_eq!(
        &packet[..7],
        &[opcodes::GUI_GUTTER, 2, 0x05, 0xFF, 0xFF, 0, 244]
    );
    let second = 5 + usize::from(u16::MAX);
    assert_eq!(&packet[second..second + 5], &[0x05, 0, 12, 0, 1]);
}

#[test]
fn round_trips_255_sections_and_refuses_a_256th() {
    const REGIONS_PER_SECTION: u32 = 3120;
    let last_full_command = (u32::from(u8::MAX) - 1) * REGIONS_PER_SECTION + 1;
    let mut command = Command::GuiGutter(GuiGutter {
        authorship_added: Some((0..last_full_command).map(authored_region).collect()),
        ..GuiGutter::default()
    });
    let mut packet = encode_round_trip(&command);
    assert_eq!(packet[1], u8::MAX);

    for extra_section in [0x07, 0x0C, 0x0D] {
        let Command::GuiGutter(gutter) = &mut command else {
            panic!("expected GuiGutter");
        };
        let regions = gutter.authorship_added.as_mut().unwrap();
        // Overflow within one array, in a later repeatable field, or in a later singleton.
        if extra_section == 0x07 {
            regions.extend(
                (last_full_command..last_full_command + REGIONS_PER_SECTION).map(authored_region),
            );
        } else {
            regions.truncate(last_full_command as usize);
        }
        gutter.review_marks = (extra_section == 0x0C).then(Vec::new);
        gutter.authorship_labels = (extra_section == 0x0D).then(Vec::new);
        packet.clear();
        let error =
            encode_command(&command, &mut packet).expect_err("the 256th section cannot fit");
        assert_eq!(error.kind, EncodeErrorKind::TooLarge);
    }
}

#[test]
fn decodes_multi_chunk_authorship_removed_in_order() {
    let all: Vec<GutterAuthoredRegion> = (0..3250).map(authored_region).collect();
    let (chunk1, rest) = all.split_at(1500);
    let (chunk2, chunk3) = rest.split_at(1500);

    let mut b1 = Vec::new();
    encode_gui_gutter_authorship_removed(chunk1, &mut b1).unwrap();
    let mut b2 = Vec::new();
    encode_gui_gutter_authorship_removed(chunk2, &mut b2).unwrap();
    let mut b3 = Vec::new();
    encode_gui_gutter_authorship_removed(chunk3, &mut b3).unwrap();

    let packet = build_gutter_packet(&[(0x08, b1), (0x08, b2), (0x08, b3)]);
    let (cmd, end) = decode_command(&packet, 0).expect("multi-chunk authorship_removed decodes");
    assert_eq!(end, packet.len());
    let Command::GuiGutter(gutter) = cmd else {
        panic!("expected GuiGutter");
    };
    assert_eq!(gutter.authorship_removed, Some(all));
}

#[test]
fn decodes_multi_chunk_diagnostic_overview_marks_in_order() {
    let chunk1 = vec![
        GutterDiagnosticMark {
            line: 0,
            severity: 0,
        },
        GutterDiagnosticMark {
            line: 5,
            severity: 1,
        },
    ];
    let chunk2 = vec![
        GutterDiagnosticMark {
            line: 12,
            severity: 2,
        },
        GutterDiagnosticMark {
            line: 99,
            severity: 3,
        },
    ];

    let mut b1 = Vec::new();
    encode_gui_gutter_diagnostic_overview_marks(&chunk1, &mut b1).unwrap();
    let mut b2 = Vec::new();
    encode_gui_gutter_diagnostic_overview_marks(&chunk2, &mut b2).unwrap();

    let packet = build_gutter_packet(&[(0x0B, b1), (0x0B, b2)]);
    let (cmd, end) =
        decode_command(&packet, 0).expect("multi-chunk diagnostic_overview_marks decodes");
    assert_eq!(end, packet.len());
    let Command::GuiGutter(gutter) = cmd else {
        panic!("expected GuiGutter");
    };
    let mut expected = chunk1;
    expected.extend(chunk2);
    assert_eq!(gutter.diagnostic_overview_marks, Some(expected));
}

#[test]
fn decodes_multi_chunk_review_marks_in_order() {
    let chunk1 = vec![
        GutterReviewMark { row_id: 1, kind: 1 },
        GutterReviewMark { row_id: 2, kind: 2 },
    ];
    let chunk2 = vec![GutterReviewMark { row_id: 9, kind: 1 }];

    let mut b1 = Vec::new();
    encode_gui_gutter_review_marks(&chunk1, &mut b1).unwrap();
    let mut b2 = Vec::new();
    encode_gui_gutter_review_marks(&chunk2, &mut b2).unwrap();

    let packet = build_gutter_packet(&[(0x0C, b1), (0x0C, b2)]);
    let (cmd, end) = decode_command(&packet, 0).expect("multi-chunk review_marks decodes");
    assert_eq!(end, packet.len());
    let Command::GuiGutter(gutter) = cmd else {
        panic!("expected GuiGutter");
    };
    let mut expected = chunk1;
    expected.extend(chunk2);
    assert_eq!(gutter.review_marks, Some(expected));
}

#[test]
fn malformed_second_chunk_in_repeatable_section_propagates_error() {
    let chunk1 = vec![authored_region(0), authored_region(1)];
    let mut b1 = Vec::new();
    encode_gui_gutter_authorship_added(&chunk1, &mut b1).unwrap();

    // Second chunk claims 2 items (count = 2) but carries only 1 byte of body, violating window.
    let bad_b2 = vec![0x00, 0x02, 0x00];
    let packet_count_err = build_gutter_packet(&[(0x07, b1.clone()), (0x07, bad_b2)]);
    let err = decode_command(&packet_count_err, 0).expect_err("truncated second chunk must fail");
    assert_eq!(err.kind, ErrorKind::CountExceedsWindow);

    // Second chunk has valid 1 item plus 1 trailing byte.
    let mut b2_trailing = Vec::new();
    encode_gui_gutter_authorship_added(&[authored_region(2)], &mut b2_trailing).unwrap();
    b2_trailing.push(0xAA);
    let packet_trailing = build_gutter_packet(&[(0x07, b1), (0x07, b2_trailing)]);
    let err = decode_command(&packet_trailing, 0).expect_err("trailing byte in second chunk fails");
    assert_eq!(err.kind, ErrorKind::TrailingBytes);
}

#[test]
fn a_second_copy_of_a_singleton_section_is_refused_while_region_chunks_repeat() {
    // Authorship header 0x06: kind 0 (snapshot), base 0, revision 5.
    let mut header = vec![0];
    header.extend_from_slice(&0u64.to_be_bytes());
    header.extend_from_slice(&5u64.to_be_bytes());
    // Unit labels 0x0D: one label for unit 1.
    let mut labels = 1u16.to_be_bytes().to_vec();
    labels.extend_from_slice(&1u64.to_be_bytes());
    labels.extend_from_slice(&5u16.to_be_bytes());
    labels.extend_from_slice(b"agent");
    let mut regions = Vec::new();
    encode_gui_gutter_authorship_added(&[authored_region(0)], &mut regions).unwrap();

    // Two region chunks are one repeatable section.
    let repeated = build_gutter_packet(&[
        (0x06, header.clone()),
        (0x07, regions.clone()),
        (0x07, regions.clone()),
        (0x0D, labels.clone()),
    ]);
    let (Command::GuiGutter(gutter), _) = decode_command(&repeated, 0).expect("chunks decode")
    else {
        panic!("expected GuiGutter");
    };
    assert_eq!(gutter.authorship_added.map(|r| r.len()), Some(2));

    let mut later_header = header.clone();
    later_header[16] = 6;
    for (name, sections) in [
        ("header", vec![(0x06, header.clone()), (0x06, later_header)]),
        (
            "labels",
            vec![(0x06, header), (0x0D, labels.clone()), (0x0D, labels)],
        ),
    ] {
        let err = decode_command(&build_gutter_packet(&sections), 0)
            .expect_err("a duplicate singleton section must not replace the first");
        assert_eq!(err.kind, ErrorKind::DuplicateSection, "{name}");
    }
}
