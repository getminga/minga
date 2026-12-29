//! Tests for the model source: how the widget's presented rows map to the store, where a pointer lands in the BEAM's terms, and the text a selection puts on the primary selection.

use minga_reference::bugs::{set_resident_sections, text_window};
use minga_reference::generate::content_hash;
use minga_reference::state::{HiddenRange, InlineObject, StoreMode, Window as NeutralWindow};
use minga_wire::generated::messages::GuiWindowContentSelection;

use super::{ModelSource, TextHit};
use crate::editor::source::{EditorSource, INLINE_OBJECT_IMAGE, INLINE_OBJECT_PASTE};
use crate::shell::chrome::WindowChrome;
use crate::shell::testing;

fn source(window: &NeutralWindow) -> ModelSource {
    testing::source(window, None)
}

fn selected(
    window: &mut NeutralWindow,
    type_: u8,
    start: (u16, u16),
    end: (u16, u16),
) -> Option<String> {
    window.selection = Some(GuiWindowContentSelection {
        type_,
        start_row: start.0,
        start_col: start.1,
        end_row: end.0,
        end_col: end.1,
    });
    source(window).selected_text()
}

#[test]
fn a_hit_names_the_row_and_the_utf16_offset_of_the_column() {
    let window = text_window(1, 1, StoreMode::Windowed, &["héllo 🙂 x", "second"]);
    let source = source(&window);
    // "h é l l o ␠" are six columns; the emoji takes two columns and two UTF-16 units.
    let hit = source.hit(0, 6).unwrap();
    assert_eq!(hit.utf16_offset, 6);
    assert_eq!(hit.store_index, 0);
    assert_eq!(source.hit(0, 9).unwrap().utf16_offset, 9);
    let second = source.hit(1, 3).unwrap();
    assert_eq!(
        second,
        TextHit {
            store_index: 1,
            row_id: source.row_identity(1).unwrap().0,
            utf16_offset: 3,
        }
    );
    assert!(source.hit(2, 0).is_none());
}

#[test]
fn a_selection_puts_its_text_on_the_primary_selection() {
    let mut window = text_window(1, 1, StoreMode::Windowed, &["alpha", "beta", "gamma"]);
    assert_eq!(
        selected(&mut window, 1, (0, 2), (1, 2)).as_deref(),
        Some("pha\nbe")
    );
    assert_eq!(
        selected(&mut window, 2, (1, 0), (2, 0)).as_deref(),
        Some("beta\ngamma")
    );
    assert_eq!(
        selected(&mut window, 3, (0, 1), (2, 3)).as_deref(),
        Some("lp\net\nam")
    );
    window.selection = None;
    assert_eq!(source(&window).selected_text(), None);
}

#[test]
fn rows_a_fold_hides_are_skipped_and_mapped_back_to_the_store() {
    let mut window = text_window(1, 1, StoreMode::Resident, &["a", "b", "c", "d", "e", "f"]);
    window.hidden_rows = vec![
        HiddenRange {
            start_row: 1,
            row_count: 2,
        },
        HiddenRange {
            start_row: 4,
            row_count: 1,
        },
    ];
    let source = source(&window);
    assert_eq!(source.row_count(), 3);
    let presented: Vec<_> = (0..3).map(|i| source.store_index(i)).collect();
    assert_eq!(presented, vec![0, 3, 5]);
    let back: Vec<_> = (0..6).map(|s| source.presented_index(s)).collect();
    assert_eq!(back, vec![Some(0), None, None, Some(1), None, Some(2)]);
    assert_eq!(source.row(1).unwrap().text, "d");
    assert_eq!(source.hit(2, 0).unwrap().store_index, 5);
}

#[test]
fn committed_resident_anchor_ranks_distinguish_zero_from_an_absent_target() {
    let mut folded = text_window(
        1,
        1,
        StoreMode::Resident,
        &["above", "a", "inside", "after"],
    );
    let above = &mut folded.rows[0];
    above.row_type = 2;
    above.source_lines = 0;
    above.content_hash = content_hash(above);
    let header = &mut folded.rows[1];
    header.row_type = 1;
    header.content_hash = content_hash(header);
    folded.hidden_rows = vec![HiddenRange {
        start_row: 2,
        row_count: 1,
    }];
    set_resident_sections(&mut folded);
    let folded_source = source(&folded);
    let folded = folded_source.window();
    assert_eq!(folded.resident_clamped_rank(0, 0), Some(0));
    assert_eq!(folded.resident_clamped_rank(0, u16::MAX), Some(1));
    assert_eq!(folded.resident_clamped_rank(1, 0), None);
    assert_eq!(folded.resident_clamped_rank(u32::MAX, 0), Some(2));

    let empty = source(&text_window(1, 1, StoreMode::Resident, &[]));
    assert_eq!(empty.window().resident_clamped_rank(0, 0), None);
    let windowed = source(&text_window(1, 1, StoreMode::Windowed, &["a"]));
    assert_eq!(windowed.window().resident_clamped_rank(0, 0), None);
}

/// A resident window's source lines resolve thousands of rows from the top, through the store's line index, where they once stopped 1024 rows from it.
#[test]
fn source_lines_resolve_anywhere_in_a_large_resident_window() {
    let texts: Vec<String> = (0..5_000).map(|line| format!("line {line}")).collect();
    let texts: Vec<&str> = texts.iter().map(String::as_str).collect();
    let mut window = text_window(1, 1, StoreMode::Resident, &texts);
    // Row 10 is a virtual line, which stands for no source line, so every row after it is on the line before its index.
    window.rows[10].row_type = 2;
    window.rows[10].source_lines = 0;
    window.rows[10].content_hash = content_hash(&window.rows[10]);
    set_resident_sections(&mut window);
    let source = source(&window);
    assert_eq!(source.committed_rank(), 0);
    assert_eq!(source.source_line(9), Some(9));
    assert_eq!(source.source_line(10), None);
    assert_eq!(source.source_line(4_000), Some(3_999));
    assert_eq!(source.source_line(4_999), Some(4_998));
    assert_eq!(source.scroll_target(4_000), Some((3_999, 0)));
    assert_eq!(source.window().resident_clamped_rank(3_999, 0), Some(4_000));
    assert_eq!(source.last_text_source_line(), 4_998);
}

#[test]
fn model_source_keeps_image_and_paste_inline_objects_and_skips_unknown_kinds() {
    let mut window = text_window(
        1,
        1,
        StoreMode::Windowed,
        &["Compare 󰋩 [Image 1]", "󰆏 [pasted 12 lines]"],
    );
    window.rows[0].inline_objects.push(InlineObject {
        start_col: 8,
        end_col: 19,
        kind: INLINE_OBJECT_IMAGE,
        object_id: 1,
        label: b"\xF3\xB0\x8B\xA9 [Image 1]".to_vec(),
        accessibility_label: b"Image 1, before.png, PNG, 10 kilobytes".to_vec(),
    });
    window.rows[0].inline_objects.push(InlineObject {
        start_col: 0,
        end_col: 7,
        kind: 99,
        object_id: 999,
        label: b"Compare".to_vec(),
        accessibility_label: b"unknown".to_vec(),
    });
    window.rows[0].content_hash = content_hash(&window.rows[0]);
    window.rows[1].inline_objects.push(InlineObject {
        start_col: 0,
        end_col: 19,
        kind: INLINE_OBJECT_PASTE,
        object_id: 0x10000,
        label: b"\xF3\xB0\x86\x8F [pasted 12 lines]".to_vec(),
        accessibility_label: b"Pasted 12 lines".to_vec(),
    });
    window.rows[1].content_hash = content_hash(&window.rows[1]);

    let source = source(&window);
    let image_row = source.row(0).unwrap();
    assert_eq!(image_row.inline_objects.len(), 1);
    assert_eq!(image_row.inline_objects[0].kind, INLINE_OBJECT_IMAGE);
    assert_eq!(image_row.inline_objects[0].object_id, 1);

    let paste_row = source.row(1).unwrap();
    assert_eq!(paste_row.inline_objects.len(), 1);
    assert_eq!(paste_row.inline_objects[0].kind, INLINE_OBJECT_PASTE);
    assert_eq!(paste_row.inline_objects[0].object_id, 0x10000);
    assert_eq!(paste_row.inline_objects[0].start_col, 0);
    assert_eq!(paste_row.inline_objects[0].end_col, 19);
    assert_eq!(
        paste_row.inline_objects[0].accessibility_label,
        "Pasted 12 lines"
    );
}

#[test]
fn model_source_cursor_hit_resolves_focused_unfocused_and_accessibility_cursors() {
    let mut window = text_window(65_534, 1, StoreMode::Windowed, &["hello", "world"]);
    window.cursor.row = 1;
    window.cursor.col = 3;
    window.cursor.visible = true;
    let focused = source(&window);
    let focused_hit = focused.cursor_hit().expect("focused cursor hit");
    assert_eq!(focused_hit.store_index, 1);
    assert_eq!(focused_hit.row_id, window.rows[1].row_id);
    assert_eq!(focused_hit.utf16_offset, 3);

    // Unfocused composer (`cursor.visible == false`) still resolves the committed cursor position.
    window.cursor.visible = false;
    let unfocused = source(&window);
    assert!(unfocused.caret().is_none());
    let unfocused_hit = unfocused.cursor_hit().expect("unfocused cursor hit");
    assert_eq!(unfocused_hit, focused_hit);

    // Accessibility cursor takes precedence and clamps to the row's UTF-16 length.
    let chrome = WindowChrome {
        accessibility_cursor: Some((0, 99)),
        ..WindowChrome::default()
    };
    let with_acc = ModelSource::new(unfocused.window(), Some(&chrome));
    let acc_hit = with_acc.cursor_hit().expect("accessibility cursor hit");
    assert_eq!(acc_hit.store_index, 0);
    assert_eq!(acc_hit.row_id, window.rows[0].row_id);
    assert_eq!(acc_hit.utf16_offset, 5);

    // Out-of-range windowed cursor row returns None instead of substituting another visible row.
    window.cursor.row = 9;
    window.cursor.col = 2;
    let scrolled_above = source(&window);
    assert_eq!(scrolled_above.cursor_hit(), None);
    assert_eq!(scrolled_above.prompt_cursor_hit(false, 9), None);

    // Focused composer with invisible cursor means the cursor was scrolled off-screen -> None.
    window.cursor.row = 0;
    window.cursor.col = 0;
    window.cursor.visible = false;
    let focused_scrolled = source(&window);
    assert_eq!(focused_scrolled.prompt_cursor_hit(true, 0), None);

    // Unfocused composer scrolled below the cursor (`sent_buf_line` mismatches `prompt_cursor_line`) -> None.
    let mut below = text_window(65_534, 1, StoreMode::Windowed, &["line 5", "line 6"]);
    below.rows[0].buf_line = 5;
    below.rows[0].content_hash = content_hash(&below.rows[0]);
    below.rows[1].buf_line = 6;
    below.rows[1].content_hash = content_hash(&below.rows[1]);
    below.cursor.row = 0;
    below.cursor.col = 2;
    below.cursor.visible = false;
    let scrolled_below = source(&below);
    assert_eq!(scrolled_below.prompt_cursor_hit(false, 0), None);
    assert_eq!(
        scrolled_below.prompt_cursor_hit(false, 5),
        Some(TextHit {
            store_index: 0,
            row_id: below.rows[0].row_id,
            utf16_offset: 2,
        })
    );

    // Unfocused top row that is a wrap continuation at row 0 may be scrolled past the cursor -> None.
    below.rows[0].row_type = 4;
    below.rows[0].source_lines = 0;
    below.rows[0].content_hash = content_hash(&below.rows[0]);
    let wrapped_top = source(&below);
    assert_eq!(wrapped_top.prompt_cursor_hit(false, 5), None);
}
