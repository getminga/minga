//! The reference's own rules, one small case each. The bug tests and the corpus replay cover the same ground from the outside; these pin the rules the README states, so a change to one of them fails a test named after it.

use minga_reference::bugs::{
    append_row, append_row_commands, missing_row_delta, text_row, text_window, theme_state,
    with_semantics,
};
use minga_reference::build::{
    Entry, Sections, Splice, SpliceList, guide_replacement, hydration, overlay_delta,
    register_font, resident_semantics, rows_delta, theme, theme_slots, viewport_delta,
};
use minga_reference::corpus::{Json, base64_decode, parse_json, replay};
use minga_reference::frame::{Frame, FrameEnd, Item, Status, split_transactions};
use minga_reference::generate::{
    content_hash, content_header, full_window, plain_semantics, rows_delta_header, sections_of,
    semantics_delta, spliced_semantics, viewport_delta_header, window_commands,
};
use minga_reference::gutter::{
    self, CHUNKS, SINGLETONS, authorship_section, every_section_twice, label, labels_section,
    pending, repeated_authorship,
};
use minga_reference::reference::REQUIRED_THEME_SLOTS;
use minga_reference::rows::{
    ROW_FOLD_START, ROW_VIRTUAL_LINE, ROW_WRAP_CONTINUATION, anchor_index,
    hidden_rows_are_well_formed, source_lines,
};
use minga_reference::state::{Cursor, Cursorline, HiddenRange, StoreMode, Window};
use minga_reference::{Committed, Reference};
use minga_wire::Command;
use minga_wire::generated::enums::FrameRejectionReason as Reason;
use minga_wire::generated::messages::Span;
use minga_wire::hand::begin_frame::BeginFrame;
use minga_wire::hand::commit_frame::CommitFrame;
use minga_wire::hand::gui_resident_semantics::{GuideReplacement, ResidentMode};
use minga_wire::hand::gui_theme::GuiTheme;

/// A reference that has applied a keyframe (generation 1, `frame_seq` 1) holding `windows`.
fn holding(windows: &[Window]) -> Reference {
    let mut commands = vec![theme(1)];
    for window in windows {
        commands.extend(window_commands(window));
    }
    let mut reference = Reference::new();
    let keyframe = Frame::committed(1, 1, 0, commands);
    assert_eq!(reference.apply(&keyframe), Some(Status::applied(&keyframe)));
    reference
}

/// Applies a delta (generation 1, `frame_seq` 2, base 1) and returns its status.
fn delta(reference: &mut Reference, commands: Vec<Command>) -> Option<Status> {
    reference.apply(&Frame::committed(1, 2, 1, commands))
}

fn reason(status: &Option<Status>) -> Option<Reason> {
    status.as_ref().and_then(Status::reason)
}

fn is_ref_miss(status: &Option<Status>, window: u16) -> bool {
    matches!(status, Some(Status::RefMiss(miss)) if miss.window_id == window)
}

fn splices(window: &Window, result_row_count: u32, splices: Vec<Splice>) -> Command {
    rows_delta(
        Some(&rows_delta_header(window)),
        None,
        Some(&SpliceList {
            base_row_count: window.rows.len() as u32,
            result_row_count,
            splices,
        }),
        &sections_of(window),
    )
}

#[test]
fn a_full_window_leaves_exactly_that_window_in_every_store_mode() {
    for mode in [
        StoreMode::Windowed,
        StoreMode::Resident,
        StoreMode::ResidentWrapped,
    ] {
        let window = text_window(3, 7, mode, &["one", "two", "three"]);
        let reference = holding(std::slice::from_ref(&window));
        assert_eq!(reference.committed().windows, vec![window]);
        assert_eq!(reference.committed().theme, theme_state(1));
    }
}

#[test]
fn the_theme_list_has_every_required_slot_once() {
    let mut slots = REQUIRED_THEME_SLOTS.to_vec();
    slots.sort_unstable();
    slots.dedup();
    assert_eq!(slots.len(), REQUIRED_THEME_SLOTS.len());
}

#[test]
fn the_checks_run_in_the_documented_order() {
    let one = text_window(1, 1, StoreMode::Windowed, &["one"]);
    let mut reference = holding(std::slice::from_ref(&one));
    reference.apply(&Frame::committed(
        2,
        5,
        0,
        vec![theme(1), full_window(&one)],
    ));
    let before = reference.committed().clone();

    // Everything is wrong with this frame: an older generation, cut short, an old frame_seq, a wrong base, a failing command.
    let bad = vec![overlay_delta(9, 1, Cursor::default(), None, None)];
    let begin = |generation, frame_seq, base_frame_seq| BeginFrame {
        frame_seq,
        base_frame_seq,
        generation,
    };
    let frame = |generation, frame_seq, base, end| {
        Frame::new(begin(generation, frame_seq, base), bad.clone(), end).expect("a frame")
    };
    let commit = |frame_seq| {
        FrameEnd::Commit(CommitFrame {
            frame_seq,
            input_seq: 0,
        })
    };

    assert_eq!(reference.apply(&frame(1, 5, 3, FrameEnd::Truncated)), None);
    assert_eq!(
        reason(&reference.apply(&frame(2, 5, 3, FrameEnd::Truncated))),
        Some(Reason::Truncation)
    );
    assert_eq!(
        reason(&reference.apply(&frame(2, 5, 3, FrameEnd::DecodeFailure))),
        Some(Reason::DecodeFailure)
    );
    assert_eq!(
        reason(&reference.apply(&frame(2, 5, 3, commit(6)))),
        Some(Reason::CommitSequenceMismatch)
    );
    assert_eq!(
        reason(&reference.apply(&frame(2, 5, 3, commit(5)))),
        Some(Reason::FrameSequenceNotIncreasing)
    );
    assert_eq!(
        reason(&reference.apply(&frame(2, 6, 3, commit(6)))),
        Some(Reason::BaseSequenceMismatch)
    );
    assert!(is_ref_miss(&reference.apply(&frame(2, 6, 5, commit(6))), 9));
    assert_eq!(reference.committed(), &before);
}

#[test]
fn only_a_keyframe_can_start_a_new_generation() {
    let window = text_window(1, 1, StoreMode::Windowed, &["old"]);
    let mut reference = holding(&[window]);
    let before = reference.committed().clone();

    let new_generation_delta = Frame::committed(2, 2, 1, vec![theme(2)]);
    assert_eq!(
        reference.apply(&new_generation_delta),
        Some(Status::rejected(
            &new_generation_delta,
            1,
            Reason::BaseSequenceMismatch
        ))
    );
    assert_eq!(reference.committed(), &before);

    let current_generation_delta = Frame::committed(1, 3, 1, vec![theme(3)]);
    assert_eq!(
        reference.apply(&current_generation_delta),
        Some(Status::applied(&current_generation_delta))
    );

    let keyframe = Frame::committed(2, 4, 0, vec![theme(4)]);
    assert_eq!(reference.apply(&keyframe), Some(Status::applied(&keyframe)));
    assert!(reference.committed().windows.is_empty());
}

#[test]
fn a_keyframe_needs_a_complete_theme_and_a_delta_needs_none() {
    let mut reference = Reference::new();
    let no_theme = Frame::committed(1, 1, 0, Vec::new());
    assert_eq!(
        reason(&reference.apply(&no_theme)),
        Some(Reason::MissingTheme)
    );

    for missing in 0..REQUIRED_THEME_SLOTS.len() {
        let mut slots = theme_slots(1);
        slots.remove(missing);
        let frame = Frame::committed(1, 1, 0, vec![Command::GuiTheme(GuiTheme { slots })]);
        assert_eq!(
            reason(&reference.apply(&frame)),
            Some(Reason::IncompleteTheme)
        );
    }
    assert_eq!(reference.committed(), &Committed::default());

    let mut reference = holding(&[]);
    // A delta with no theme keeps the committed one, a delta with a theme replaces it, and a delta's theme must be complete too.
    assert!(delta(&mut reference, Vec::new()).is_some_and(|status| status.is_applied()));
    assert_eq!(reference.committed().theme, theme_state(1));
    let mut slots = theme_slots(2);
    slots.pop();
    let partial = Frame::committed(1, 3, 2, vec![Command::GuiTheme(GuiTheme { slots })]);
    assert_eq!(
        reason(&reference.apply(&partial)),
        Some(Reason::IncompleteTheme)
    );
    let whole = Frame::committed(1, 3, 2, vec![theme(2)]);
    assert_eq!(reference.apply(&whole), Some(Status::applied(&whole)));
    assert_eq!(reference.committed().theme, theme_state(2));
}

#[test]
fn a_span_needs_its_font_and_fonts_outlive_a_keyframe() {
    let mut styled = text_window(1, 1, StoreMode::Windowed, &["styled"]);
    styled.rows[0].spans = vec![Span {
        end_col: 6,
        font_id: 4,
        ..Span::default()
    }];
    styled.rows[0].content_hash = content_hash(&styled.rows[0]);

    let mut reference = Reference::new();
    let without = Frame::committed(1, 1, 0, vec![theme(1), full_window(&styled)]);
    assert_eq!(
        reason(&reference.apply(&without)),
        Some(Reason::MissingFontResource)
    );

    // The font may be registered after the row that uses it, as long as it is in the same frame.
    let with = Frame::committed(
        1,
        1,
        0,
        vec![theme(1), full_window(&styled), register_font(4, "Mono")],
    );
    assert_eq!(reference.apply(&with), Some(Status::applied(&with)));

    // A later keyframe does not register it again, and still may use it.
    let again = Frame::committed(2, 2, 0, vec![theme(1), full_window(&styled)]);
    assert_eq!(reference.apply(&again), Some(Status::applied(&again)));
    assert_eq!(reference.committed().fonts.len(), 1);

    // Registering the same id again renames the font.
    let renamed = Frame::committed(2, 3, 2, vec![register_font(4, "Other")]);
    assert_eq!(reference.apply(&renamed), Some(Status::applied(&renamed)));
    assert_eq!(reference.committed().fonts[0].name, b"Other".to_vec());
}

#[test]
fn splices_delete_and_insert_against_the_rows_the_window_held() {
    let window = text_window(1, 1, StoreMode::Windowed, &["a", "b", "c", "d", "e"]);
    let mut reference = holding(std::slice::from_ref(&window));
    let new = text_row(1, 50, "new");
    // Delete "b", put "new" and a ref to "b" before "e". The ref names a row the first splice deletes: refs resolve against the base, not against the rows so far.
    let mut last = new.clone();
    last.buf_line = 3;
    let command = splices(
        &window,
        6,
        vec![
            Splice {
                start_index: 1,
                delete_count: 1,
                insert: Vec::new(),
            },
            Splice {
                start_index: 4,
                delete_count: 0,
                insert: vec![Entry::Full(last.clone()), Entry::to(&window.rows[1])],
            },
        ],
    );
    let status = delta(&mut reference, vec![command]);
    // "b" is on line 1 and would follow line 3, which a windowed store refuses.
    assert_eq!(reason(&status), Some(Reason::InvalidRowSplice));

    let command = splices(
        &window,
        5,
        vec![
            Splice {
                start_index: 1,
                delete_count: 1,
                insert: vec![Entry::to(&window.rows[1])],
            },
            Splice {
                start_index: 3,
                delete_count: 1,
                insert: vec![Entry::Full(last.clone())],
            },
        ],
    );
    let status = delta(&mut reference, vec![command]);
    assert!(status.is_some_and(|status| status.is_applied()));
    let rows = &reference.committed().windows[0].rows;
    assert_eq!(
        rows.to_vec(),
        vec![
            window.rows[0].clone(),
            window.rows[1].clone(),
            window.rows[2].clone(),
            last,
            window.rows[4].clone()
        ]
    );
}

#[test]
fn splices_that_do_not_fit_are_invalid_row_splice() {
    let window = text_window(1, 1, StoreMode::Windowed, &["a", "b", "c"]);
    let empty = |start_index, delete_count| Splice {
        start_index,
        delete_count,
        insert: Vec::new(),
    };
    let cases: Vec<(&str, Command)> = vec![
        ("a wrong result count", splices(&window, 4, Vec::new())),
        (
            "a splice past the end",
            splices(&window, 3, vec![empty(4, 0)]),
        ),
        (
            "a delete past the end",
            splices(&window, 1, vec![empty(2, 2)]),
        ),
        (
            "splices out of order",
            splices(&window, 1, vec![empty(2, 1), empty(0, 1)]),
        ),
        (
            "overlapping splices",
            splices(&window, 1, vec![empty(0, 2), empty(1, 1)]),
        ),
        (
            "two splices at one index",
            splices(&window, 3, vec![empty(1, 0), empty(1, 0)]),
        ),
        (
            "a wrong base count",
            rows_delta(
                Some(&rows_delta_header(&window)),
                None,
                Some(&SpliceList {
                    base_row_count: 2,
                    result_row_count: 2,
                    splices: Vec::new(),
                }),
                &Sections::default(),
            ),
        ),
        (
            "both row forms",
            rows_delta(
                Some(&rows_delta_header(&window)),
                Some(&[]),
                Some(&SpliceList {
                    base_row_count: 3,
                    result_row_count: 3,
                    splices: Vec::new(),
                }),
                &Sections::default(),
            ),
        ),
        (
            "neither row form",
            rows_delta(
                Some(&rows_delta_header(&window)),
                None,
                None,
                &Sections::default(),
            ),
        ),
    ];
    for (what, command) in cases {
        let mut reference = holding(std::slice::from_ref(&window));
        let status = delta(&mut reference, vec![command]);
        assert_eq!(reason(&status), Some(Reason::InvalidRowSplice), "{what}");
        assert_eq!(
            reference.committed().windows,
            vec![window.clone()],
            "{what}"
        );
    }
}

#[test]
fn a_ref_keeps_a_row_by_id_and_hash_and_misses_otherwise() {
    let window = text_window(1, 1, StoreMode::Windowed, &["a", "b"]);
    let wrong_hash = Entry::Ref {
        row_id: window.rows[0].row_id,
        content_hash: window.rows[0].content_hash ^ 1,
    };
    let absent = Entry::Ref {
        row_id: 424_242,
        content_hash: window.rows[0].content_hash,
    };
    for entry in [wrong_hash, absent] {
        for legacy in [false, true] {
            let mut reference = holding(std::slice::from_ref(&window));
            let entries = [entry.clone()];
            let command = if legacy {
                rows_delta(
                    Some(&rows_delta_header(&window)),
                    Some(&entries),
                    None,
                    &Sections::default(),
                )
            } else {
                viewport_delta(
                    Some(&viewport_delta_header(&window)),
                    Some(&entries),
                    &Sections::default(),
                )
            };
            assert!(is_ref_miss(&delta(&mut reference, vec![command]), 1));
        }
        let mut reference = holding(std::slice::from_ref(&window));
        assert!(is_ref_miss(
            &delta(&mut reference, vec![missing_row_delta(&window)]),
            1
        ));
    }

    // A snapshot of refs reorders nothing it should not: the second row alone is kept, exactly as it was.
    let mut reference = holding(std::slice::from_ref(&window));
    let command = viewport_delta(
        Some(&viewport_delta_header(&window)),
        Some(&[Entry::to(&window.rows[1])]),
        &Sections::default(),
    );
    assert!(delta(&mut reference, vec![command]).is_some_and(|status| status.is_applied()));
    assert_eq!(
        reference.committed().windows[0].rows,
        vec![window.rows[1].clone()]
    );

    // A row sent twice in one snapshot is two rows with one id.
    let mut reference = holding(std::slice::from_ref(&window));
    let command = viewport_delta(
        Some(&viewport_delta_header(&window)),
        Some(&[Entry::to(&window.rows[0]), Entry::to(&window.rows[0])]),
        &Sections::default(),
    );
    assert_eq!(
        reason(&delta(&mut reference, vec![command])),
        Some(Reason::InvalidRetainedRows)
    );
}

#[test]
fn a_delta_for_another_content_epoch_is_rejected() {
    let window = text_window(1, 5, StoreMode::Resident, &["a", "b"]);
    let mut other = window.clone();
    other.content_epoch = 6;
    let commands = vec![
        append_row(&other, "c").0,
        overlay_delta(1, 6, Cursor::default(), None, None),
        viewport_delta(
            Some(&viewport_delta_header(&other)),
            Some(&[]),
            &Sections::default(),
        ),
    ];
    for command in commands {
        let mut reference = holding(std::slice::from_ref(&window));
        assert_eq!(
            reason(&delta(&mut reference, vec![command])),
            Some(Reason::WindowEpochMismatch)
        );
    }
}

#[test]
fn hidden_rows_follow_the_command_that_set_the_rows() {
    let mut window = text_window(1, 1, StoreMode::Resident, &["a", "b", "c", "d"]);
    window.hidden_rows = vec![HiddenRange {
        start_row: 1,
        row_count: 2,
    }];
    let mut reference = holding(std::slice::from_ref(&window));
    assert_eq!(
        reference.committed().windows[0].hidden_rows,
        window.hidden_rows
    );

    // A cursor move keeps them.
    let moved = overlay_delta(
        1,
        1,
        Cursor {
            visible: true,
            row: 2,
            col: 3,
            shape: 1,
        },
        Some(Cursorline { row: 2, bg: 0x10 }),
        None,
    );
    assert!(delta(&mut reference, vec![moved]).is_some_and(|status| status.is_applied()));
    let held = &reference.committed().windows[0];
    assert_eq!(held.hidden_rows, window.hidden_rows);
    assert_eq!(held.cursor.row, 2);
    assert_eq!(held.cursorline, Some(Cursorline { row: 2, bg: 0x10 }));

    // A row delta that carries no hidden-row section shows every row again.
    let mut shown = window.clone();
    shown.hidden_rows = Vec::new();
    let unchanged = splices(&shown, 4, Vec::new());
    let frame = Frame::committed(1, 3, 2, vec![unchanged]);
    assert_eq!(reference.apply(&frame), Some(Status::applied(&frame)));
    assert!(reference.committed().windows[0].hidden_rows.is_empty());
    assert_eq!(reference.committed().windows[0].cursorline, None);
}

#[test]
fn hidden_row_lists_must_be_well_formed_and_inside_an_unwrapped_resident_store() {
    let range = |start_row, row_count| HiddenRange {
        start_row,
        row_count,
    };
    assert!(hidden_rows_are_well_formed(&[]));
    assert!(hidden_rows_are_well_formed(&[range(1, 2), range(4, 1)]));
    assert!(!hidden_rows_are_well_formed(&[range(0, 1)]));
    assert!(!hidden_rows_are_well_formed(&[range(1, 0)]));
    assert!(!hidden_rows_are_well_formed(&[range(1, 2), range(3, 1)]));
    assert!(!hidden_rows_are_well_formed(&[range(4, 1), range(1, 1)]));

    let texts = ["a", "b", "c", "d"];
    let cases = [
        (StoreMode::Resident, vec![range(1, 2)], None),
        (
            StoreMode::Resident,
            vec![range(3, 2)],
            Some(Reason::InvalidRetainedRows),
        ),
        (
            StoreMode::Resident,
            vec![range(0, 1)],
            Some(Reason::InvalidRetainedRows),
        ),
        (
            StoreMode::Windowed,
            vec![range(1, 1)],
            Some(Reason::InvalidRetainedRows),
        ),
        (
            StoreMode::ResidentWrapped,
            vec![range(1, 1)],
            Some(Reason::InvalidRetainedRows),
        ),
    ];
    for (mode, hidden, expected) in cases {
        let mut window = text_window(1, 1, mode, &texts);
        window.hidden_rows = hidden.clone();
        let mut reference = Reference::new();
        let frame = Frame::committed(1, 1, 0, vec![theme(1), full_window(&window)]);
        let status = reference.apply(&frame);
        assert_eq!(reason(&status), expected, "{mode:?} {hidden:?}");
    }

    // The anchor row may not be hidden.
    let mut window = text_window(1, 1, StoreMode::Resident, &texts);
    window.hidden_rows = vec![range(2, 1)];
    if let Some(geometry) = &mut window.geometry {
        geometry.viewport_top = 2;
    }
    let mut reference = Reference::new();
    let frame = Frame::committed(1, 1, 0, vec![theme(1), full_window(&window)]);
    assert_eq!(
        reason(&reference.apply(&frame)),
        Some(Reason::InvalidRetainedRows)
    );
}

#[test]
fn a_resident_store_numbers_its_rows_and_checks_its_geometry() {
    let mut window = text_window(1, 1, StoreMode::ResidentWrapped, &["a", "b", "c"]);
    window.rows[1].row_type = ROW_WRAP_CONTINUATION;
    window.rows[1].source_lines = 0;
    window.rows[2].row_type = ROW_FOLD_START;
    window.rows[2].source_lines = 4;
    let mut virtual_line = text_row(1, 9, "virtual");
    virtual_line.row_type = ROW_VIRTUAL_LINE;
    virtual_line.source_lines = 0;
    window.rows.push(virtual_line);
    window.rows.push(text_row(1, 10, "after the fold"));
    assert_eq!(source_lines(&window.rows), vec![0, 0, 1, 1, 5]);
    assert_eq!(anchor_index(&window.rows, 0, 1), Some(1));
    assert_eq!(anchor_index(&window.rows, 3, 0), Some(2));
    assert_eq!(anchor_index(&window.rows, 5, 0), Some(4));
    assert_eq!(anchor_index(&window.rows, 6, 0), None);
    assert_eq!(anchor_index(&window.rows, 0, 2), None);

    // The rows are sent with line numbers the store ignores, and committed with the lines their counts give.
    for (row, line) in window.rows.iter_mut().zip([40, 41, 42, 43, 44]) {
        row.buf_line = line;
    }
    window.semantics = None;
    minga_reference::bugs::set_resident_sections(&mut window);
    let reference = holding(std::slice::from_ref(&window));
    for (row, line) in window.rows.iter_mut().zip([0, 0, 1, 1, 5]) {
        row.buf_line = line;
    }
    let lines: Vec<u32> = reference.committed().windows[0]
        .rows
        .iter()
        .map(|row| row.buf_line)
        .collect();
    assert_eq!(lines, vec![0, 0, 1, 1, 5]);

    // Geometry that miscounts the rows or the lines, and a missing geometry, are each refused.
    let header = content_header(&window);
    for change in 0..3 {
        let mut sections = sections_of(&window);
        match (change, &mut sections.geometry) {
            (0, Some(geometry)) => geometry.viewport_total_visual_rows += 1,
            (1, Some(geometry)) => geometry.viewport_total_lines -= 1,
            _ => sections.geometry = None,
        }
        let command =
            minga_reference::build::window_content(Some(&header), Some(&window.rows), &sections);
        let semantics = hydration(1, &plain_semantics(&window, 1, 1));
        let mut reference = Reference::new();
        let frame = Frame::committed(1, 1, 0, vec![theme(1), command, semantics]);
        assert_eq!(
            reason(&reference.apply(&frame)),
            Some(Reason::InvalidRetainedRows),
            "change {change}"
        );
    }

    // The same rows are not a valid unwrapped resident store: it has no wrap continuation and no fold of several lines.
    let mut unwrapped = window.clone();
    unwrapped.mode = StoreMode::Resident;
    unwrapped.scroll_presentation = None;
    let mut reference = Reference::new();
    let frame = Frame::committed(1, 1, 0, vec![theme(1), full_window(&unwrapped)]);
    assert_eq!(
        reason(&reference.apply(&frame)),
        Some(Reason::InvalidRetainedRows)
    );
}

#[test]
fn a_packet_splits_into_transactions_and_commands_outside_them() {
    let begin = |frame_seq| {
        Command::BeginFrame(BeginFrame {
            frame_seq,
            base_frame_seq: 0,
            generation: 1,
        })
    };
    let commit = |frame_seq| {
        Command::CommitFrame(CommitFrame {
            frame_seq,
            input_seq: 0,
        })
    };
    let items = split_transactions(vec![
        theme(1),
        commit(9),
        begin(1),
        theme(2),
        commit(1),
        begin(2),
        begin(3),
        theme(3),
    ]);
    assert_eq!(items.len(), 5);
    assert!(matches!(&items[0], Item::Outside(command) if **command == theme(1)));
    assert!(matches!(&items[1], Item::Outside(command) if **command == commit(9)));
    let Item::Frame(whole) = &items[2] else {
        panic!("a whole frame");
    };
    assert_eq!(whole, &Frame::committed(1, 1, 0, vec![theme(2)]));
    let Item::Frame(cut_by_begin) = &items[3] else {
        panic!("a frame cut short by the next begin_frame");
    };
    assert_eq!(cut_by_begin.end(), &FrameEnd::Truncated);
    assert_eq!(cut_by_begin.frame_seq(), 2);
    let Item::Frame(cut_by_end) = &items[4] else {
        panic!("a frame cut short by the end of the packet");
    };
    assert_eq!(cut_by_end.end(), &FrameEnd::Truncated);
    assert_eq!(cut_by_end.commands(), &[theme(3)]);

    assert!(
        Frame::new(
            BeginFrame {
                frame_seq: 1,
                base_frame_seq: 0,
                generation: 1
            },
            vec![begin(2)],
            FrameEnd::Truncated
        )
        .is_none()
    );
}

#[test]
fn the_corpus_reader_reads_json_and_base64() {
    let json =
        parse_json(r#"{"a": [1, -2.5, true, null], "b": "x\né🙂", "c": {}}"#).expect("valid JSON");
    assert_eq!(
        json.get("a").and_then(Json::as_array).map(<[Json]>::len),
        Some(4)
    );
    assert_eq!(
        json.get("a").and_then(Json::as_array).unwrap()[0].as_u64(),
        Some(1)
    );
    assert_eq!(
        json.get("a").and_then(Json::as_array).unwrap()[1].as_u64(),
        None
    );
    assert_eq!(json.get("b").and_then(Json::as_str), Some("x\né🙂"));
    assert!(parse_json("{\"a\": 1} x").is_err());
    assert!(parse_json("[1, 2").is_err());

    assert_eq!(base64_decode("").unwrap(), b"");
    assert_eq!(base64_decode("TQ==").unwrap(), b"M");
    assert_eq!(base64_decode("TWE=").unwrap(), b"Ma");
    assert_eq!(base64_decode("TWFu").unwrap(), b"Man");
    assert_eq!(base64_decode("/+8=").unwrap(), [0xFF, 0xEF]);
    assert!(base64_decode("T!==").is_err());
}

#[test]
fn the_corpus_replay_covers_applied_rejected_and_missed_frames() {
    let report = replay::<Reference>().expect("the corpus replays");
    assert!(report.applied >= 100, "{report:?}");
    assert!(report.rejected >= 8, "{report:?}");
    assert!(report.ref_misses >= 2, "{report:?}");
    assert!(report.wrapped_commands >= 50, "{report:?}");
}

#[test]
fn the_three_source_lists_are_the_same() {
    let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
    let read = |path: &str| std::fs::read_to_string(root.join(path)).expect("a sources.txt");
    let list = read("sources.txt");
    assert!(list.contains("rust/minga-model/src/**/*.rs"));
    assert_eq!(read("src/sources.txt"), list);
    assert_eq!(read("tests/sources.txt"), list);
}

/// Applies a keyframe (generation 1, `frame_seq` 1) to a new reference and returns the rejection reason, or `None` when it applied.
fn keyframe_reason(commands: Vec<Command>) -> Option<Reason> {
    let mut reference = Reference::new();
    let frame = Frame::committed(1, 1, 0, [vec![theme(1)], commands].concat());
    let status = reference.apply(&frame);
    assert!(status.is_some());
    reason(&status)
}

#[test]
fn a_wrapped_window_needs_its_keyframe_semantics_in_the_same_frame() {
    let window = text_window(1, 1, StoreMode::ResidentWrapped, &["a", "b"]);
    let semantics = plain_semantics(&window, 1, 1);
    let content = full_window(&window);
    let whole = || guide_replacement(&semantics.guide_levels, 0, 2);

    assert_eq!(
        keyframe_reason(vec![content.clone(), hydration(1, &semantics)]),
        None
    );
    // Without the semantics, with them before the rows, and with a delta in their place.
    assert_eq!(
        keyframe_reason(vec![content.clone()]),
        Some(Reason::InvalidRetainedRows)
    );
    assert_eq!(
        keyframe_reason(vec![hydration(1, &semantics), content.clone()]),
        Some(Reason::InvalidRetainedRows)
    );
    let as_delta = resident_semantics(
        1,
        ResidentMode::Delta,
        0,
        &semantics,
        &[],
        vec![whole()],
        true,
    );
    assert_eq!(
        keyframe_reason(vec![content.clone(), as_delta]),
        Some(Reason::InvalidRetainedRows)
    );
    // The same holds in a delta frame, and for a window that was wrapped before.
    let mut reference = holding(std::slice::from_ref(&window));
    assert_eq!(
        reason(&delta(&mut reference, vec![content.clone()])),
        Some(Reason::InvalidRetainedRows)
    );
    let both = vec![content.clone(), hydration(1, &semantics)];
    assert!(delta(&mut reference, both).is_some_and(|status| status.is_applied()));

    // Semantics for a window the frame does not hold are invalid, not a missing reference, and so are semantics for a windowed window.
    assert_eq!(
        keyframe_reason(vec![hydration(5, &semantics)]),
        Some(Reason::InvalidRetainedRows)
    );
    let windowed = text_window(1, 1, StoreMode::Windowed, &["a", "b"]);
    assert_eq!(
        keyframe_reason(vec![full_window(&windowed), hydration(1, &semantics)]),
        Some(Reason::InvalidRetainedRows)
    );
}

#[test]
fn keyframe_semantics_must_describe_the_rows() {
    let window = text_window(1, 1, StoreMode::ResidentWrapped, &["a", "b"]);
    let good = plain_semantics(&window, 1, 1);
    let whole = |semantics: &minga_reference::state::Semantics| {
        vec![guide_replacement(&semantics.guide_levels, 0, 2)]
    };
    type Change = fn(&mut minga_reference::state::Semantics);
    let changes: Vec<(&str, Change)> = vec![
        ("another row count", |s| s.row_count = 3),
        ("another first row", |s| s.first_row_id += 1),
        ("another last row", |s| s.last_row_id += 1),
        ("another content epoch", |s| s.content_epoch = 2),
        ("revision 0", |s| s.revision = 0),
        ("row revision 0", |s| s.row_revision = 0),
        ("tab width 0", |s| s.tab_width = 0),
        ("guide columns out of order", |s| s.guide_cols = vec![4, 4]),
        ("a cursor past the rows", |s| s.cursor_row = 2),
    ];
    for (what, change) in changes {
        let mut semantics = good.clone();
        change(&mut semantics);
        let command = resident_semantics(
            1,
            ResidentMode::Keyframe,
            0,
            &semantics,
            &[],
            whole(&good),
            true,
        );
        assert_eq!(
            keyframe_reason(vec![full_window(&window), command]),
            Some(Reason::InvalidRetainedRows),
            "{what}"
        );
    }

    let keyframe = ResidentMode::Keyframe;
    let half = vec![guide_replacement(&good.guide_levels, 0, 1)];
    let two = vec![
        guide_replacement(&good.guide_levels, 0, 1),
        guide_replacement(&good.guide_levels, 1, 2),
    ];
    let gap = vec![GuideReplacement {
        start_row: 0,
        end_row: 2,
        runs: guide_replacement(&good.guide_levels, 0, 1).runs,
    }];
    let commands = vec![
        (
            "no guide levels",
            resident_semantics(1, keyframe, 0, &good, &[], Vec::new(), true),
        ),
        (
            "guide levels for half the rows",
            resident_semantics(1, keyframe, 0, &good, &[], half, true),
        ),
        (
            "two guide replacements",
            resident_semantics(1, keyframe, 0, &good, &[], two, true),
        ),
        (
            "runs that do not cover their range",
            resident_semantics(1, keyframe, 0, &good, &[], gap, true),
        ),
        (
            "a base revision",
            resident_semantics(1, keyframe, 1, &good, &[], whole(&good), true),
        ),
        (
            "splices",
            resident_semantics(1, keyframe, 0, &good, &[(0, 0, 1)], whole(&good), true),
        ),
        (
            "retained layers",
            resident_semantics(1, keyframe, 0, &good, &[], whole(&good), false),
        ),
    ];
    for (what, command) in commands {
        assert_eq!(
            keyframe_reason(vec![full_window(&window), command]),
            Some(Reason::InvalidRetainedRows),
            "{what}"
        );
    }

    // A window with no rows has semantics with no boundary rows.
    let empty = text_window(2, 1, StoreMode::ResidentWrapped, &[]);
    assert_eq!(keyframe_reason(window_commands(&empty)), None);
}

#[test]
fn a_spliced_wrapped_window_needs_a_semantics_delta_with_the_same_splices() {
    let window = text_window(1, 1, StoreMode::ResidentWrapped, &["a", "b"]);
    let held = window
        .semantics
        .clone()
        .expect("a wrapped window has semantics");
    let (commands, after) = append_row_commands(&window, "c");
    let rows = commands[0].clone();

    let mut reference = holding(std::slice::from_ref(&window));
    assert!(delta(&mut reference, commands.clone()).is_some_and(|status| status.is_applied()));
    assert_eq!(reference.committed().windows, vec![after.clone()]);
    let committed = after.semantics.clone().expect("semantics");
    assert_eq!(
        (
            committed.revision,
            committed.row_revision,
            committed.row_count
        ),
        (2, 2, 3)
    );

    let after_semantics =
        |splices: &[(u32, u32, u32)]| spliced_semantics(&held, &after, splices, 0);
    let (good, inserted) = after_semantics(&[(2, 0, 1)]);
    let refused: Vec<(&str, Vec<Command>)> = vec![
        ("no semantics", vec![rows.clone()]),
        ("a keyframe", vec![rows.clone(), hydration(1, &good)]),
        (
            "the semantics before the rows",
            vec![commands[1].clone(), rows.clone()],
        ),
        (
            "another splice start",
            vec![
                rows.clone(),
                semantics_delta(1, 1, &good, &[(1, 0, 1)], &[(1, 2)]),
            ],
        ),
        (
            "two splices for one",
            vec![
                rows.clone(),
                semantics_delta(1, 1, &good, &[(1, 0, 0), (2, 0, 1)], &inserted),
            ],
        ),
        (
            "no guide level for the new row",
            vec![
                rows.clone(),
                semantics_delta(1, 1, &good, &[(2, 0, 1)], &[]),
            ],
        ),
        (
            "another base revision",
            vec![
                rows.clone(),
                semantics_delta(1, 2, &good, &[(2, 0, 1)], &inserted),
            ],
        ),
        ("a row revision that did not move", {
            let mut stale = good.clone();
            stale.row_revision = 1;
            vec![
                rows.clone(),
                semantics_delta(1, 1, &stale, &[(2, 0, 1)], &inserted),
            ]
        }),
        ("a second splice before the semantics", {
            let (second, _) = append_row(&after, "d");
            vec![rows.clone(), second, commands[1].clone()]
        }),
    ];
    for (what, commands) in refused {
        let mut reference = holding(std::slice::from_ref(&window));
        assert_eq!(
            reason(&delta(&mut reference, commands)),
            Some(Reason::InvalidRetainedRows),
            "{what}"
        );
        assert_eq!(
            reference.committed().windows,
            vec![window.clone()],
            "{what}"
        );
    }

    // With no row change the window owes nothing: no semantics is fine, a delta with no splices is fine, and a delta with splices is not.
    let unchanged = splices(&window, 2, Vec::new());
    let mut reference = holding(std::slice::from_ref(&window));
    assert!(delta(&mut reference, vec![unchanged.clone()]).is_some_and(|s| s.is_applied()));
    let (moved, _) = spliced_semantics(&held, &window, &[], 0);
    let mut reference = holding(std::slice::from_ref(&window));
    let only_semantics = semantics_delta(1, 1, &moved, &[], &[]);
    assert!(delta(&mut reference, vec![only_semantics]).is_some_and(|s| s.is_applied()));
    assert_eq!(
        reference.committed().windows[0]
            .semantics
            .as_ref()
            .map(|s| (s.revision, s.row_revision)),
        Some((2, 1))
    );
    let mut reference = holding(std::slice::from_ref(&window));
    let with_splices = semantics_delta(1, 1, &good, &[(2, 0, 1)], &inserted);
    assert_eq!(
        reason(&delta(&mut reference, vec![with_splices])),
        Some(Reason::InvalidRetainedRows)
    );
}

#[test]
fn an_unwrapped_resident_window_owes_semantics_only_once_it_has_had_some() {
    // Without semantics, rows come and go with no 0xA9.
    let plain = text_window(1, 1, StoreMode::Resident, &["a", "b"]);
    let mut reference = holding(std::slice::from_ref(&plain));
    let (rows, _) = append_row(&plain, "c");
    assert!(delta(&mut reference, vec![rows]).is_some_and(|status| status.is_applied()));

    // With semantics, every row command needs them again: a splice, a snapshot, and a whole new window.
    let window = with_semantics(plain.clone());
    let (commands, after) = append_row_commands(&window, "c");
    let kept: Vec<Entry> = window.rows.iter().map(Entry::to).collect();
    let snapshot = viewport_delta(
        Some(&viewport_delta_header(&window)),
        Some(&kept),
        &sections_of(&window),
    );
    for (what, alone) in [
        ("a splice", commands[0].clone()),
        ("a snapshot", snapshot.clone()),
        ("a new window", full_window(&plain)),
    ] {
        let mut reference = holding(std::slice::from_ref(&window));
        assert_eq!(
            reason(&delta(&mut reference, vec![alone])),
            Some(Reason::InvalidRetainedRows),
            "{what}"
        );
    }
    let mut reference = holding(std::slice::from_ref(&window));
    assert!(delta(&mut reference, commands).is_some_and(|status| status.is_applied()));
    assert_eq!(reference.committed().windows, vec![after]);
    // A snapshot may be followed by a keyframe, which an unwrapped store takes at any time.
    let mut reference = holding(std::slice::from_ref(&window));
    let again = hydration(1, &plain_semantics(&window, 9, 4));
    assert!(delta(&mut reference, vec![snapshot, again]).is_some_and(|s| s.is_applied()));

    // A keyframe owes nothing to what was retained, and a windowed window drops the semantics.
    let mut reference = holding(std::slice::from_ref(&window));
    let keyframe = Frame::committed(2, 2, 0, vec![theme(1), full_window(&plain)]);
    assert_eq!(reference.apply(&keyframe), Some(Status::applied(&keyframe)));
    assert_eq!(reference.committed().windows[0].semantics, None);
    let mut reference = holding(std::slice::from_ref(&window));
    let windowed = text_window(1, 1, StoreMode::Windowed, &["a"]);
    assert!(delta(&mut reference, vec![full_window(&windowed)]).is_some_and(|s| s.is_applied()));
    assert_eq!(reference.committed().windows, vec![windowed]);
}

/// The `gui_gutter` section ids in `docs/protocol_schema.toml`: those marked `repeatable`, then the others, each ascending.
fn schema_gutter_sections() -> (Vec<u8>, Vec<u8>) {
    let path = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../docs/protocol_schema.toml"
    );
    let schema = std::fs::read_to_string(path).expect("the protocol schema is readable");
    let (mut chunks, mut singletons) = (Vec::new(), Vec::new());
    for block in schema
        .split("[[")
        .filter(|block| block.starts_with("sections]]"))
    {
        let field = |name: &str| {
            block.lines().find_map(|line| {
                let (key, value) = line.split_once('=')?;
                (key.trim() == name).then(|| value.trim().to_string())
            })
        };
        if field("opcode").as_deref() != Some("\"gui_gutter\"") {
            continue;
        }
        let id = field("id").expect("a section has an id");
        let id = u8::from_str_radix(id.trim_start_matches("0x"), 16).expect("a hex section id");
        if field("repeatable").as_deref() == Some("true") {
            chunks.push(id);
        } else {
            singletons.push(id);
        }
    }
    chunks.sort_unstable();
    singletons.sort_unstable();
    (chunks, singletons)
}

/// The entries of two chunks of a section, in order.
fn both<T: Clone>(first: &Option<Vec<T>>, second: &Option<Vec<T>>) -> Option<Vec<T>> {
    let mut all = first.clone().unwrap_or_default();
    all.extend(second.clone().unwrap_or_default());
    Some(all)
}

#[test]
fn a_repeated_gutter_section_takes_its_last_value_and_a_chunk_adds_up() {
    let (chunks, singletons) = schema_gutter_sections();
    assert_eq!(
        chunks, CHUNKS,
        "the chunks are the sections the schema marks repeatable"
    );
    assert_eq!(
        singletons, SINGLETONS,
        "every other gutter section takes its last value"
    );

    let sections = every_section_twice(4);
    let decoded = gutter::decoded(&sections);
    assert_eq!(
        decoded,
        gutter::meaning(&sections),
        "the wire decoder reads a repeated section as the rule says"
    );

    let second = gutter::meaning(&sections[sections.len() / 2..]);
    let first = gutter::meaning(&sections[..sections.len() / 2]);
    assert_ne!(first.window, second.window);
    assert_eq!(decoded.window, second.window);
    assert_eq!(decoded.config, second.config);
    assert_eq!(decoded.entries, second.entries);
    assert_eq!(decoded.resident, second.resident);
    assert_eq!(decoded.authorship, second.authorship);
    assert_eq!(decoded.cursor_diagnostic, second.cursor_diagnostic);
    assert_eq!(decoded.diagnostic_overview, second.diagnostic_overview);
    assert_eq!(decoded.authorship_labels, second.authorship_labels);
    assert_ne!(first.blame_column, second.blame_column);
    assert_eq!(decoded.blame_column, second.blame_column);
    assert_eq!(
        decoded.resident_overrides,
        both(&first.resident_overrides, &second.resident_overrides)
    );
    assert_eq!(
        decoded.authorship_added,
        both(&first.authorship_added, &second.authorship_added)
    );
    assert_eq!(
        decoded.authorship_removed,
        both(&first.authorship_removed, &second.authorship_removed)
    );
    assert_eq!(
        decoded.diagnostic_overview_marks,
        both(
            &first.diagnostic_overview_marks,
            &second.diagnostic_overview_marks
        )
    );
    assert_eq!(
        decoded.review_marks,
        both(&first.review_marks, &second.review_marks)
    );
    assert_eq!(
        decoded.blame_chunks,
        both(&first.blame_chunks, &second.blame_chunks)
    );
}

#[test]
fn a_frame_whose_gutter_repeats_its_authorship_revision_and_labels_is_applied() {
    let window = text_window(3, 7, StoreMode::Resident, &["one", "two", "three"]);
    let sections = repeated_authorship(&window);
    assert_eq!(sections.iter().filter(|(id, _)| *id == 0x06).count(), 2);
    assert_eq!(sections.iter().filter(|(id, _)| *id == 0x0D).count(), 2);

    let read = gutter::decoded(&sections);
    assert_eq!(read, gutter::meaning(&sections));
    let last_revision = gutter::decoded(&[authorship_section(0, 0, 2)]).authorship;
    assert_eq!(read.authorship, last_revision);
    assert_eq!(read.authorship_labels, Some(vec![label(7, "agent")]));
    assert_eq!(read.authorship_added, Some(vec![pending(7, 0)]));
    assert_ne!(
        gutter::decoded(&[labels_section(&[label(7, "stale")])]).authorship_labels,
        read.authorship_labels
    );

    let mut commands = vec![theme(1)];
    commands.extend(window_commands(&window));
    commands.push(gutter::command(&sections));
    let mut reference = Reference::new();
    let keyframe = Frame::committed(1, 1, 0, commands);
    assert_eq!(reference.apply(&keyframe), Some(Status::applied(&keyframe)));
    assert_eq!(reference.committed().windows, vec![window]);
}
