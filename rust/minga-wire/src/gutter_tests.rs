//! Tests for repeatable `gui_gutter` counted-array sections across multiple chunks.

use crate::codec::ErrorKind;
use crate::generated::command::{Command, decode_command};
use crate::generated::encode::{
    encode_gui_gutter_authorship_added, encode_gui_gutter_authorship_removed,
    encode_gui_gutter_diagnostic_overview_marks, encode_gui_gutter_resident_overrides,
    encode_gui_gutter_review_marks,
};
use crate::generated::messages::{
    GutterAuthoredRegion, GutterDiagnosticMark, GutterEntry, GutterReviewMark,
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
fn decodes_multi_chunk_authorship_added_over_3120_regions_in_order() {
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
    let Command::GuiGutter(gutter) = cmd else {
        panic!("expected GuiGutter");
    };
    let decoded = gutter.authorship_added.expect("authorship_added present");
    assert_eq!(decoded.len(), 3300);
    assert_eq!(decoded, all);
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
