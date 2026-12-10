//! The diagnostics and annotations layers of `gui_resident_semantics` (0xA9), which the reference does not model. The rules are the macOS app's `ResidentSemanticStore.applying` (`macos/Packages/MingaProtocol/Sources/MingaProtocol/ResidentRowStore.swift`).

use minga_reference::bugs::{text_window, with_semantics};
use minga_reference::frame::Frame as ReferenceFrame;
use minga_reference::generate::{semantics_delta, spliced_semantics, window_commands};
use minga_reference::state::{StoreMode, Window as NeutralWindow};
use minga_wire::Command;
use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::hand::gui_resident_semantics::{
    AnnotationLayer, AnnotationReplacement, DiagnosticLayer, DiagnosticReplacement,
    GuiResidentSemantics, ResidentAnnotation, ResidentDiagnostic, Severity,
};

use super::{applied, apply, keyframe, neutral, rejected, row, splice, splice_delta};
use crate::model::Model;
use crate::pure::rows::ROW_NORMAL;
use crate::semantics::ResidentSemantics;

const WINDOW: u16 = 1;

/// One way to break an update's layers.
type Fault = Box<dyn Fn(&mut GuiResidentSemantics)>;

fn diagnostic(start_row: u32, end_row: u32) -> ResidentDiagnostic {
    ResidentDiagnostic {
        start_row,
        start_col: 2,
        end_row,
        end_col: 4,
        severity: Severity::Warning,
    }
}

fn annotation(row: u32, text: &[u8]) -> ResidentAnnotation {
    ResidentAnnotation {
        row,
        kind: 1,
        fg: 0x11_2233,
        bg: 0,
        text: text.to_vec(),
    }
}

/// An unwrapped resident window of six rows, with plain semantics.
fn six_rows() -> NeutralWindow {
    with_semantics(text_window(
        WINDOW,
        1,
        StoreMode::Resident,
        &["a", "b", "c", "d", "e", "f"],
    ))
}

/// The keyframe that sends `window` with its semantics, with `layers` changing the hydration's layers.
fn hydrated(
    window: &NeutralWindow,
    layers: impl FnOnce(&mut GuiResidentSemantics),
) -> ReferenceFrame {
    let mut commands = window_commands(window);
    if let Some(Command::GuiResidentSemantics(update)) = commands.last_mut() {
        layers(update);
    }
    keyframe(1, commands)
}

/// A delta that sends only a semantics delta for `window`, with no row change, and with `layers` changing its layers.
fn layers_delta(
    window: &NeutralWindow,
    frame_seq: u32,
    layers: impl FnOnce(&mut GuiResidentSemantics),
) -> ReferenceFrame {
    let held = window.semantics.as_ref().expect("semantics");
    let (after, _) = spliced_semantics(held, window, &[], 0);
    let mut command = semantics_delta(WINDOW, held.revision, &after, &[], &[]);
    if let Command::GuiResidentSemantics(update) = &mut command {
        layers(update);
    }
    ReferenceFrame::committed(1, frame_seq, frame_seq - 1, vec![command])
}

fn semantics(model: &Model) -> &ResidentSemantics {
    model
        .committed()
        .window(WINDOW)
        .and_then(|window| window.semantics())
        .expect("the window holds semantics")
}

fn starts(model: &Model, row: u32) -> Vec<(u32, u32)> {
    semantics(model)
        .diagnostics_starting_at(row)
        .iter()
        .map(|d| (d.start_row, d.end_row))
        .collect()
}

fn texts(model: &Model, row: u32) -> Vec<String> {
    semantics(model)
        .annotations_at(row)
        .iter()
        .map(|a| a.text.to_string())
        .collect()
}

#[test]
fn a_whole_replacement_is_kept_by_row() {
    let window = six_rows();
    let mut model = Model::new();
    applied(apply(
        &mut model,
        &hydrated(&window, |update| {
            update.diagnostics = DiagnosticLayer::Replace(vec![
                diagnostic(1, 3),
                diagnostic(4, 4),
                diagnostic(1, 1),
            ]);
            update.annotations = AnnotationLayer::Replace(vec![
                annotation(2, b"two"),
                annotation(2, b"\xEF\xBB\xBFsecond"),
            ]);
        }),
    ));
    assert_eq!(starts(&model, 1), vec![(1, 3), (1, 1)]);
    assert_eq!(starts(&model, 4), vec![(4, 4)]);
    let covering: Vec<u32> = semantics(&model)
        .diagnostics_covering(3)
        .iter()
        .map(|d| d.start_row)
        .collect();
    assert_eq!(covering, vec![1]);
    assert_eq!(texts(&model, 2), vec!["two", "second"]);
    assert!(texts(&model, 3).is_empty());
}

/// Every way an entry or a range replacement can fall outside the rows rejects the frame with `invalid_retained_rows`, and the frame changes nothing.
#[test]
fn entries_and_ranges_outside_the_rows_reject_the_frame() {
    let window = six_rows();
    let mut keyframe_faults: Vec<Fault> = vec![
        Box::new(|u| u.diagnostics = DiagnosticLayer::Replace(vec![diagnostic(5, 6)])),
        Box::new(|u| u.diagnostics = DiagnosticLayer::Replace(vec![diagnostic(6, 6)])),
        Box::new(|u| u.diagnostics = DiagnosticLayer::Replace(vec![diagnostic(3, 2)])),
        Box::new(|u| {
            let mut backwards = diagnostic(2, 2);
            backwards.start_col = 5;
            u.diagnostics = DiagnosticLayer::Replace(vec![backwards]);
        }),
        Box::new(|u| u.annotations = AnnotationLayer::Replace(vec![annotation(6, b"x")])),
        Box::new(|u| {
            let mut unknown = annotation(1, b"x");
            unknown.kind = 3;
            u.annotations = AnnotationLayer::Replace(vec![unknown]);
        }),
        Box::new(|u| u.annotations = AnnotationLayer::Replace(vec![annotation(1, b"\xFF")])),
    ];
    let mut delta_faults: Vec<Fault> = vec![
        // A range past the rows, a range that ends before it starts, and ranges out of order.
        Box::new(|u| u.diagnostics = ranges(&[(4, 7, &[])])),
        Box::new(|u| u.diagnostics = ranges(&[(3, 2, &[])])),
        Box::new(|u| u.diagnostics = ranges(&[(2, 4, &[]), (3, 5, &[])])),
        // A diagnostic that starts outside its range, and one that ends past the rows.
        Box::new(|u| u.diagnostics = ranges(&[(2, 3, &[diagnostic(3, 3)])])),
        Box::new(|u| u.diagnostics = ranges(&[(2, 3, &[diagnostic(2, 6)])])),
        Box::new(|u| u.annotations = annotation_ranges(&[(4, 7, &[])])),
        Box::new(|u| u.annotations = annotation_ranges(&[(2, 4, &[]), (3, 5, &[])])),
        Box::new(|u| u.annotations = annotation_ranges(&[(2, 3, &[3])])),
    ];

    for fault in keyframe_faults.drain(..) {
        let mut model = Model::new();
        let frame = hydrated(&window, fault);
        assert_eq!(
            rejected(apply(&mut model, &frame)),
            FrameRejectionReason::InvalidRetainedRows
        );
        assert!(model.committed().identity().is_none());
    }
    for fault in delta_faults.drain(..) {
        let mut model = Model::new();
        applied(apply(&mut model, &hydrated(&window, |_| {})));
        let before = neutral(&model);
        assert_eq!(
            rejected(apply(&mut model, &layers_delta(&window, 2, fault))),
            FrameRejectionReason::InvalidRetainedRows
        );
        assert_eq!(neutral(&model), before);
    }
}

fn ranges(list: &[(u32, u32, &[ResidentDiagnostic])]) -> DiagnosticLayer {
    DiagnosticLayer::ReplaceRanges(
        list.iter()
            .map(|(start_row, end_row, diagnostics)| DiagnosticReplacement {
                start_row: *start_row,
                end_row: *end_row,
                diagnostics: diagnostics.to_vec(),
            })
            .collect(),
    )
}

fn annotation_ranges(list: &[(u32, u32, &[u32])]) -> AnnotationLayer {
    AnnotationLayer::ReplaceRanges(
        list.iter()
            .map(|(start_row, end_row, rows)| AnnotationReplacement {
                start_row: *start_row,
                end_row: *end_row,
                annotations: rows.iter().map(|row| annotation(*row, b"r")).collect(),
            })
            .collect(),
    )
}

/// A range replacement replaces what starts inside its range and keeps the rest, including a diagnostic that starts before the range and reaches into it.
#[test]
fn a_range_replacement_replaces_only_its_range() {
    let window = six_rows();
    let mut model = Model::new();
    applied(apply(
        &mut model,
        &hydrated(&window, |update| {
            update.diagnostics = DiagnosticLayer::Replace(vec![
                diagnostic(0, 3),
                diagnostic(2, 2),
                diagnostic(4, 5),
            ]);
            update.annotations =
                AnnotationLayer::Replace(vec![annotation(1, b"one"), annotation(3, b"three")]);
        }),
    ));
    applied(apply(
        &mut model,
        &layers_delta(&window, 2, |update| {
            update.diagnostics = ranges(&[(1, 3, &[diagnostic(1, 5)]), (4, 4, &[])]);
            update.annotations = annotation_ranges(&[(3, 6, &[5])]);
        }),
    ));
    assert_eq!(starts(&model, 0), vec![(0, 3)]);
    assert_eq!(starts(&model, 1), vec![(1, 5)]);
    assert!(starts(&model, 2).is_empty());
    assert_eq!(starts(&model, 4), vec![(4, 5)]);
    assert_eq!(texts(&model, 1), vec!["one"]);
    assert!(texts(&model, 3).is_empty());
    assert_eq!(texts(&model, 5), vec!["r"]);
}

/// Retained entries move with their rows when rows are spliced: what is on a deleted row goes, what is after the splice moves by what it changed, and a diagnostic that starts before the splice and reaches into it ends where `crate::pure::semantics::spliced_diagnostic_end` says.
#[test]
fn retained_entries_move_with_their_rows() {
    let window = six_rows();
    let mut model = Model::new();
    applied(apply(
        &mut model,
        &hydrated(&window, |update| {
            update.diagnostics = DiagnosticLayer::Replace(vec![
                diagnostic(1, 3),
                diagnostic(0, 0),
                diagnostic(1, 2),
                diagnostic(4, 4),
                diagnostic(2, 2),
            ]);
            update.annotations =
                AnnotationLayer::Replace(vec![annotation(2, b"deleted"), annotation(4, b"moves")]);
        }),
    ));

    // Row 2 replaced by two new rows.
    let inserted = [row(9001, ROW_NORMAL, 1, "x"), row(9002, ROW_NORMAL, 1, "y")];
    let mut after = window.clone();
    after.rows.splice(2..3, inserted.iter().cloned());
    after.geometry.as_mut().unwrap().viewport_total_visual_rows = 7;
    after.geometry.as_mut().unwrap().viewport_total_lines = 7;
    let held = window.semantics.as_ref().unwrap();
    let shapes = [(2, 1, 2)];
    let (semantics, gaps) = spliced_semantics(held, &after, &shapes, 0);
    after.semantics = Some(semantics.clone());
    let frame = ReferenceFrame::committed(
        1,
        2,
        1,
        vec![
            splice_delta(&window, &after, vec![splice(2, 1, &inserted)]),
            semantics_delta(WINDOW, held.revision, &semantics, &shapes, &gaps),
        ],
    );
    applied(apply(&mut model, &frame));

    // 1..3 ends after the deleted row, so it moves with the rows after it; 1..2 ends on the deleted row, so it ends on the last inserted row; 0..0 ends before the splice and stays.
    assert_eq!(starts(&model, 0), vec![(0, 0)]);
    assert_eq!(starts(&model, 1), vec![(1, 4), (1, 3)]);
    assert!(starts(&model, 2).is_empty());
    assert_eq!(starts(&model, 5), vec![(5, 5)]);
    assert!(texts(&model, 2).is_empty());
    assert_eq!(texts(&model, 5), vec!["moves"]);

    // Delete rows 2..5 outright: 1..4 now ends inside the deleted rows with nothing inserted, so it ends on row 1.
    let mut trimmed = after.clone();
    trimmed.rows.drain(2..5);
    trimmed
        .geometry
        .as_mut()
        .unwrap()
        .viewport_total_visual_rows = 4;
    trimmed.geometry.as_mut().unwrap().viewport_total_lines = 4;
    let held = after.semantics.as_ref().unwrap();
    let shapes = [(2, 3, 0)];
    let (semantics, gaps) = spliced_semantics(held, &trimmed, &shapes, 0);
    let frame = ReferenceFrame::committed(
        1,
        3,
        2,
        vec![
            splice_delta(&after, &trimmed, vec![splice(2, 3, &[])]),
            semantics_delta(WINDOW, held.revision, &semantics, &shapes, &gaps),
        ],
    );
    applied(apply(&mut model, &frame));
    assert_eq!(starts(&model, 1), vec![(1, 1), (1, 1)]);
    assert_eq!(starts(&model, 2), vec![(2, 2)]);
    assert_eq!(texts(&model, 2), vec!["moves"]);
}

/// Of the diagnostics that start on the same row before a splice, only those that reach the splice move. This is a deliberate difference from the macOS app: its `spliceDiagnostics` (`ResidentRowStore.swift` lines 781-808) transforms every value held at a start row that has any crossing diagnostic, so there the diagnostic ending on row 1 below would also be moved to end on row 2, under a row it never covered.
#[test]
fn only_diagnostics_that_reach_a_splice_move_with_it() {
    let window = six_rows();
    let mut model = Model::new();
    applied(apply(
        &mut model,
        &hydrated(&window, |update| {
            update.diagnostics = DiagnosticLayer::Replace(vec![diagnostic(1, 1), diagnostic(1, 3)]);
        }),
    ));

    // One row inserted at row 2: the diagnostic ending on row 1 ends before it, the one ending on row 3 crosses it.
    let inserted = [row(9001, ROW_NORMAL, 1, "x")];
    let mut after = window.clone();
    after.rows.insert(2, inserted[0].clone());
    after.geometry.as_mut().unwrap().viewport_total_visual_rows = 7;
    after.geometry.as_mut().unwrap().viewport_total_lines = 7;
    let held = window.semantics.as_ref().unwrap();
    let shapes = [(2, 0, 1)];
    let (spliced, gaps) = spliced_semantics(held, &after, &shapes, 0);
    let frame = ReferenceFrame::committed(
        1,
        2,
        1,
        vec![
            splice_delta(&window, &after, vec![splice(2, 0, &inserted)]),
            semantics_delta(WINDOW, held.revision, &spliced, &shapes, &gaps),
        ],
    );
    applied(apply(&mut model, &frame));
    assert_eq!(starts(&model, 1), vec![(1, 1), (1, 4)]);
    let covering: Vec<(u32, u32)> = semantics(&model)
        .diagnostics_covering(2)
        .iter()
        .map(|d| (d.start_row, d.end_row))
        .collect();
    assert_eq!(covering, vec![(1, 4)]);
}

/// A keyframe 0xA9 replaces both layers, so nothing a window had before survives a `gui_window_content` and its hydration.
#[test]
fn a_hydration_starts_both_layers_again() {
    let window = six_rows();
    let mut model = Model::new();
    applied(apply(
        &mut model,
        &hydrated(&window, |update| {
            update.diagnostics = DiagnosticLayer::Replace(vec![diagnostic(1, 1)]);
            update.annotations = AnnotationLayer::Replace(vec![annotation(1, b"old")]);
        }),
    ));
    let commands = window_commands(&window);
    assert!(matches!(commands[0], Command::GuiWindowContent(_)));
    applied(apply(
        &mut model,
        &ReferenceFrame::committed(1, 2, 1, commands),
    ));
    assert!(starts(&model, 1).is_empty());
    assert!(texts(&model, 1).is_empty());
}
