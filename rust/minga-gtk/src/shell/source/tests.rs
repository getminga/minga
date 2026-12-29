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

fn decode_hex_command(hex: &str) -> minga_wire::Command {
    let bytes: Vec<u8> = (0..hex.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).expect("valid hex byte"))
        .collect();
    let (cmd, consumed) = minga_wire::decode_command(&bytes, 0).expect("valid wire command");
    assert_eq!(consumed, bytes.len());
    cmd
}

fn commit_prompt_wire_hex(hex: &str) -> ModelSource {
    let cmd = decode_hex_command(hex);
    let rf = minga_reference::frame::Frame::committed(
        1,
        1,
        0,
        vec![minga_reference::build::theme(1), cmd],
    );
    let minga_reference::FrameEnd::Commit(commit) = rf.end() else {
        panic!("not committed: {:?}", rf.end());
    };
    let mut model = minga_model::Model::new();
    let chrome = crate::shell::chrome::Chrome::default();
    let frame = minga_model::Frame {
        begin: rf.begin(),
        commands: rf.commands(),
        end: minga_model::FrameEnd::Commit(commit),
    };
    let (status, staged) = model.apply_staged(&frame, |next, f| chrome.stage(next, f));
    assert!(
        matches!(status, Some(minga_model::Status::Applied(_))),
        "{status:?}"
    );
    let chrome = staged.expect("staged chrome").chrome;
    ModelSource::new(
        model.committed().window(65_534).expect("prompt window"),
        chrome.window(65_534),
    )
}

#[test]
fn model_source_prompt_cursor_hit_uses_real_wrapped_composer_accessibility_cursor() {
    // Real `PromptRenderWindow` + `WindowEncoder` `0x80` frames for `"aaaabbbbccccddddeeeeffffgggghhhhiii"` wrapped to 4x2 and scrolled to rows 4..5 (`"eeee"`, `"ffff"`), unfocused (`cursor_visible = false`). Both frames emit `row_type = 0` (`:normal`), `buf_line = 0`, and `cursor_row = 0`; only `accessibility_cursor` distinguishes an off-screen cursor at `{0, 1}` (absent) from an on-screen cursor at `{0, 17}` (`(0, 1)`).
    const OFFSCREEN_ABOVE_HEX: &str = "800000015d0a010000000efffe000000000101000006801f6e02000000600000000200100000000000000400000000079a4109000000010000000465656565000100000004c6d0f530344600000000000010000000000000050000000001adda5e000000010000000466666666000100000004c6d0f53034460000000000030000000100040000000200000500000002000006000000020000070000000200000800000050fffe00000000000400020000000000040002000000000004000200000000000000020000000000040002000000000000000200040000000100000004000000090000000001010000000000040002fffe0a00000045fffe0000000000000000000000000000000001000000000000000106801f6e02bca5a2000000010000000000000000000000000000000000000000000000000000000000000c0000001e0000000000000385ffffffffffff0000000c4167656e742070726f6d7074";
    const ONSCREEN_UNFOCUSED_HEX: &str = "800000015d0a010000000efffe000000000101000006801f6e02000000600000000200100000000000000400000000079a4109000000010000000465656565000100000004c6d0f530344600000000000010000000000000050000000001adda5e000000010000000466666666000100000004c6d0f53034460000000000030000000100040000000200000500000002000006000000020000070000000200000800000050fffe00000000000400020000000000040002000000000004000200000000000000020000000000040002000000000000000200040000000100000004000000090000000001010000000000040002fffe0a00000045fffe0000000000000000000000000000000001000000000000000106801f6e02bca5a2000000010000000000000000000000000000000000000000000000000000000000000c0000001e00000000000003860000000000010000000c4167656e742070726f6d7074";

    let offscreen = commit_prompt_wire_hex(OFFSCREEN_ABOVE_HEX);
    assert!(offscreen.caret().is_none());
    assert_eq!(offscreen.row(0).unwrap().row_type, 0);
    assert_eq!(offscreen.row(0).unwrap().text.as_ref(), "eeee");
    assert_eq!(offscreen.prompt_cursor_hit(), None);
    assert_eq!(offscreen.prompt_cursor_cell(), None);

    let onscreen = commit_prompt_wire_hex(ONSCREEN_UNFOCUSED_HEX);
    assert!(onscreen.caret().is_none());
    assert_eq!(onscreen.row(0).unwrap().text.as_ref(), "eeee");
    assert_eq!(
        onscreen.prompt_cursor_hit(),
        Some(TextHit {
            store_index: 0,
            row_id: 1_152_921_504_606_846_980,
            utf16_offset: 1,
        })
    );
    assert_eq!(onscreen.prompt_cursor_cell(), Some((0, 1)));

    // Wide glyphs and supplementary-plane characters map their UTF-16 offset to exact display columns.
    let wide_win = text_window(65_534, 1, StoreMode::Windowed, &["é界x"]);
    let wide_base = source(&wide_win);
    let wide_chrome = WindowChrome {
        accessibility_cursor: Some((0, 2)),
        ..WindowChrome::default()
    };
    let wide_src = ModelSource::new(wide_base.window(), Some(&wide_chrome));
    assert_eq!(wide_src.prompt_cursor_cell(), Some((0, 3)));

    // Accessibility cursor clamps UTF-16 to the row length and returns None when its row is out of range or absent.
    let mut window = text_window(65_534, 1, StoreMode::Windowed, &["hello", "world"]);
    window.cursor.visible = true;
    let base = source(&window);
    assert_eq!(base.prompt_cursor_hit(), None);
    assert_eq!(base.prompt_cursor_cell(), None);

    let clamped_chrome = WindowChrome {
        accessibility_cursor: Some((0, 99)),
        ..WindowChrome::default()
    };
    let clamped = ModelSource::new(base.window(), Some(&clamped_chrome));
    assert_eq!(
        clamped.prompt_cursor_hit(),
        Some(TextHit {
            store_index: 0,
            row_id: window.rows[0].row_id,
            utf16_offset: 5,
        })
    );
    assert_eq!(clamped.prompt_cursor_cell(), Some((0, 5)));

    let oob_chrome = WindowChrome {
        accessibility_cursor: Some((9, 0)),
        ..WindowChrome::default()
    };
    let oob = ModelSource::new(base.window(), Some(&oob_chrome));
    assert_eq!(oob.prompt_cursor_hit(), None);
    assert_eq!(oob.prompt_cursor_cell(), None);
}
