//! Tests for the model source: how the widget's presented rows map to the store, where a pointer lands in the BEAM's terms, and the text a selection puts on the primary selection.

use minga_reference::bugs::text_window;
use minga_reference::state::{HiddenRange, StoreMode, Window as NeutralWindow};
use minga_wire::generated::messages::GuiWindowContentSelection;

use super::{ModelSource, TextHit};
use crate::editor::source::EditorSource;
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
