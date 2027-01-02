//! Pointer input on an editor pane, turned into the events the macOS app sends (`macos/Sources/Views/Editor/EditorNSView+Mouse.swift`, `EditorNSView+Scroll.swift`).
//!
//! - **Text.** A press, release or drag over a document's text is `editor_text_event`, naming the presentation the user saw, the row's store index and id, and the UTF-16 offset of the column. A point below the last row snaps to the last row, as macOS snaps to the nearest drawn row; only a pane left with no rows gets a zero target, as macOS sends for a release whose captured rows are gone.
//! - **Elsewhere** (the gutter, or a window the BEAM gave no presentation) a press or release is `mouse_event` at the screen cell.
//! - **Middle-click** over text pastes the primary selection (`docs/design/linux.md`, "Keys").
//! - **Wheel and touchpad.** Vertical motion is `scroll_batch` in whole rows; horizontal motion is `horizontal_pan` in whole columns, only where the window's scroll presentation allows panning and only as far as its pan limit. A fraction of a row or column waits for the next event.

use gtk::gdk;
use gtk4 as gtk;
use minga_wire::outbound::{EditorTextEvent, MouseEvent};

use super::keys::modifier_bits;
use super::source::ModelSource;
use crate::editor::{PointerArea, PointerCell, PointerEvent};

/// `mouse_event` and `editor_text_event` buttons.
pub mod button {
    pub const LEFT: u8 = 0;
    pub const MIDDLE: u8 = 1;
    pub const RIGHT: u8 = 2;
    pub const NONE: u8 = 3;
    pub const WHEEL_UP: u8 = 0x40;
    pub const WHEEL_DOWN: u8 = 0x41;
}

/// `mouse_event` and `editor_text_event` event types.
pub mod event {
    pub const PRESS: u8 = 0;
    pub const RELEASE: u8 = 1;
    pub const MOTION: u8 = 2;
    pub const DRAG: u8 = 3;
}

/// `editor_text_event` with no terminal caret row to report.
const NO_TERMINAL_CARET: u16 = 0xFFFF;
/// Rows one notch of a mouse wheel scrolls, and columns one notch of a horizontal wheel pans: the usual three lines of a Linux desktop.
const WHEEL_STEP: f64 = 3.0;
/// Scroll presentation flag bit 2: the pane may pan horizontally.
const SCROLL_PANS: u8 = 0x04;

/// What a pointer event asks the shell to do.
#[derive(Clone, Debug, PartialEq)]
pub enum PointerIntent {
    Text(EditorTextEvent),
    Mouse(MouseEvent),
    /// Paste the primary selection at the cursor.
    PastePrimary,
    Scroll {
        window_id: u16,
        rows: i16,
    },
    Pan {
        window_id: u16,
        columns: i16,
    },
    /// A click on Minga's caret chip: run its command.
    Command(String),
}

/// The fractions of a row and a column a pane's scrolling has not sent yet.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct ScrollRemainder {
    rows: f64,
    columns: f64,
}

impl ScrollRemainder {
    /// Sub-row vertical scroll fraction remaining after emitting whole rows.
    pub fn vertical_fraction(&self) -> f64 {
        self.rows
    }

    /// Clears the vertical sub-row fraction (used on authoritative resets or edge clamps).
    pub fn clear_vertical(&mut self) {
        self.rows = 0.0;
    }
}

/// Where the pane sits in the BEAM's grid, for events that name screen cells.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct PaneOrigin {
    pub row: u16,
    pub col: u16,
}

fn wire_button(button: u32) -> Option<u8> {
    match button {
        gdk::BUTTON_PRIMARY => Some(button::LEFT),
        gdk::BUTTON_MIDDLE => Some(button::MIDDLE),
        gdk::BUTTON_SECONDARY => Some(button::RIGHT),
        _ => None,
    }
}

/// The button, modifiers, event type and click count of a pointer event.
#[derive(Clone, Copy)]
struct Gesture {
    button: u8,
    modifiers: u8,
    event_type: u8,
    click_count: u8,
}

fn text_event(
    source: &ModelSource,
    presentation_id: u64,
    cell: PointerCell,
    gesture: Gesture,
    edge: (i8, i8),
) -> EditorTextEvent {
    // A point past the last row snaps to it, as macOS snaps a hit to the nearest drawn row (`PresentedTextLayout.hit(at:snapToRow:)`), so a click below the end of the file moves the cursor to its last line and a drag past it keeps extending. Only a pane with no rows has no target.
    let last = crate::editor::EditorSource::row_count(source).checked_sub(1);
    let hit = last.and_then(|last| source.hit(cell.row.min(last), cell.col));
    let (presentation_id, row_index, row_id, utf16_offset) = match hit {
        Some(hit) => (
            presentation_id,
            hit.store_index,
            hit.row_id,
            hit.utf16_offset,
        ),
        None => (0, 0, 0, 0),
    };
    EditorTextEvent {
        window_id: source.window_id(),
        presentation_id,
        row_index,
        row_id,
        utf16_offset,
        button: gesture.button,
        modifiers: gesture.modifiers,
        event_type: gesture.event_type,
        click_count: gesture.click_count,
        scroll_x: edge.0,
        scroll_y: edge.1,
        anchor_row: 0,
        anchor_col: 0,
        terminal_caret_row: NO_TERMINAL_CARET,
    }
}

fn screen_cell(source: &ModelSource, origin: PaneOrigin, cell: PointerCell) -> (i16, i16) {
    let row = cell.row.saturating_sub(source_top(source));
    let col = match cell.area {
        PointerArea::Gutter => 0,
        PointerArea::Text => {
            cell.col
                .saturating_sub(u32::from(source.window().scroll_left()))
                + u32::from(crate::editor::EditorSource::gutter_layout(source).cells())
        }
    };
    (
        i16::try_from(usize::from(origin.row) + row).unwrap_or(i16::MAX),
        i16::try_from(u32::from(origin.col) + col).unwrap_or(i16::MAX),
    )
}

fn source_top(source: &ModelSource) -> usize {
    crate::editor::EditorSource::top_row(source)
}

/// What `event` on the pane showing `source` asks for. `remainder` carries the pane's unsent scroll fractions between calls.
pub fn translate(
    event: &PointerEvent,
    source: &ModelSource,
    origin: PaneOrigin,
    remainder: &mut ScrollRemainder,
) -> Vec<PointerIntent> {
    let presentation = source.presentation_id();
    match event {
        PointerEvent::Press {
            cell,
            button,
            n_press,
            modifiers,
        } => {
            let Some(button) = wire_button(*button) else {
                return Vec::new();
            };
            let modifiers = modifier_bits(*modifiers);
            let clicks = u8::try_from(*n_press).unwrap_or(u8::MAX);
            match (cell.area, presentation) {
                (PointerArea::Text, _) if button == button::MIDDLE => {
                    vec![PointerIntent::PastePrimary]
                }
                (PointerArea::Text, Some(id)) => vec![PointerIntent::Text(text_event(
                    source,
                    id,
                    *cell,
                    Gesture {
                        button,
                        modifiers,
                        event_type: event::PRESS,
                        click_count: clicks,
                    },
                    (0, 0),
                ))],
                _ => {
                    let (row, col) = screen_cell(source, origin, *cell);
                    vec![PointerIntent::Mouse(MouseEvent {
                        row,
                        col,
                        button,
                        modifiers,
                        event_type: event::PRESS,
                        click_count: clicks,
                    })]
                }
            }
        }
        PointerEvent::Release {
            cell,
            button,
            modifiers,
        } => {
            let Some(button) = wire_button(*button) else {
                return Vec::new();
            };
            let modifiers = modifier_bits(*modifiers);
            match (cell.area, presentation) {
                (PointerArea::Text, _) if button == button::MIDDLE => Vec::new(),
                (PointerArea::Text, Some(id)) => vec![PointerIntent::Text(text_event(
                    source,
                    id,
                    *cell,
                    Gesture {
                        button,
                        modifiers,
                        event_type: event::RELEASE,
                        click_count: 1,
                    },
                    (0, 0),
                ))],
                _ => {
                    let (row, col) = screen_cell(source, origin, *cell);
                    vec![PointerIntent::Mouse(MouseEvent {
                        row,
                        col,
                        button,
                        modifiers,
                        event_type: event::RELEASE,
                        click_count: 1,
                    })]
                }
            }
        }
        PointerEvent::Motion { cell, modifiers } => {
            let mods_u8 = modifier_bits(*modifiers);
            let (screen_row, screen_col) = screen_cell(source, origin, *cell);
            if cell.area == PointerArea::Text
                && let Some(id) = presentation
                && let Some(hit) = source.hit(cell.row, cell.col)
            {
                let anchor_row = u16::try_from(screen_row.max(0)).unwrap_or(u16::MAX);
                let anchor_col = u16::try_from(screen_col.max(0)).unwrap_or(u16::MAX);
                vec![PointerIntent::Text(EditorTextEvent {
                    window_id: source.window_id(),
                    presentation_id: id,
                    row_index: hit.store_index,
                    row_id: hit.row_id,
                    utf16_offset: hit.utf16_offset,
                    button: button::NONE,
                    modifiers: mods_u8,
                    event_type: event::MOTION,
                    click_count: 1,
                    scroll_x: 0,
                    scroll_y: 0,
                    anchor_row,
                    anchor_col,
                    terminal_caret_row: NO_TERMINAL_CARET,
                })]
            } else {
                let effective_mods = if presentation.is_some() {
                    mods_u8 & !(super::keys::mods::CTRL | super::keys::mods::SUPER)
                } else {
                    mods_u8
                };
                vec![PointerIntent::Mouse(MouseEvent {
                    row: screen_row,
                    col: screen_col,
                    button: button::NONE,
                    modifiers: effective_mods,
                    event_type: event::MOTION,
                    click_count: 1,
                })]
            }
        }
        PointerEvent::Leave => vec![PointerIntent::Mouse(MouseEvent {
            row: -1,
            col: -1,
            button: button::NONE,
            modifiers: 0,
            event_type: event::MOTION,
            click_count: 1,
        })],
        PointerEvent::Drag {
            cell,
            modifiers,
            edge,
        } => {
            let modifiers = modifier_bits(*modifiers);
            match presentation {
                Some(id) => vec![PointerIntent::Text(text_event(
                    source,
                    id,
                    PointerCell {
                        area: PointerArea::Text,
                        ..*cell
                    },
                    Gesture {
                        button: button::LEFT,
                        modifiers,
                        event_type: event::DRAG,
                        click_count: 1,
                    },
                    *edge,
                ))],
                None => {
                    let (row, col) = screen_cell(source, origin, *cell);
                    vec![PointerIntent::Mouse(MouseEvent {
                        row,
                        col,
                        button: button::LEFT,
                        modifiers,
                        event_type: event::DRAG,
                        click_count: 1,
                    })]
                }
            }
        }
        PointerEvent::Scroll {
            dx,
            dy,
            unit,
            pitch,
            cell_w,
        } => scroll(
            source,
            origin,
            remainder,
            (*dx, *dy),
            *unit,
            (*pitch, *cell_w),
        ),
        PointerEvent::MingaChip { target } => vec![PointerIntent::Command(target.clone())],
    }
}

fn scroll(
    source: &ModelSource,
    origin: PaneOrigin,
    remainder: &mut ScrollRemainder,
    (dx, dy): (f64, f64),
    unit: gdk::ScrollUnit,
    (pitch, cell_w): (f64, f64),
) -> Vec<PointerIntent> {
    let window = source.window();
    let (rows, columns) = match unit {
        gdk::ScrollUnit::Surface => (dy / pitch.max(1.0), dx / cell_w.max(1.0)),
        _ => (dy * WHEEL_STEP, dx * WHEEL_STEP),
    };
    remainder.rows += rows;
    remainder.columns += columns;
    let whole_rows = remainder.rows.trunc();
    remainder.rows -= whole_rows;
    let whole_columns = remainder.columns.trunc();
    remainder.columns -= whole_columns;

    let mut intents = Vec::new();
    let window_id = window.window_id();
    if whole_rows != 0.0 {
        let rows = whole_rows.clamp(f64::from(i16::MIN), f64::from(i16::MAX)) as i16;
        if window.scroll_presentation().is_some() || window.anchor().is_some() {
            intents.push(PointerIntent::Scroll { window_id, rows });
        } else {
            // A pane with no scroll presentation takes wheel clicks at its cell, as macOS sends them when nothing scrolls smoothly.
            let wheel = if rows > 0 {
                button::WHEEL_DOWN
            } else {
                button::WHEEL_UP
            };
            for _ in 0..rows.unsigned_abs().min(u16::from(u8::MAX)) {
                intents.push(PointerIntent::Mouse(MouseEvent {
                    row: i16::try_from(origin.row).unwrap_or(i16::MAX),
                    col: i16::try_from(origin.col).unwrap_or(i16::MAX),
                    button: wheel,
                    modifiers: 0,
                    event_type: event::PRESS,
                    click_count: 1,
                }));
            }
        }
    }
    if whole_columns != 0.0
        && let Some(scroll) = window.scroll_presentation()
        && scroll.flags & SCROLL_PANS != 0
    {
        let left = i32::from(window.scroll_left());
        let right = (i32::from(scroll.horizontal_pan_limit) - left).max(0);
        let columns = (whole_columns as i32).clamp(-left, right);
        if columns != 0 {
            intents.push(PointerIntent::Pan {
                window_id,
                columns: columns.clamp(i32::from(i16::MIN), i32::from(i16::MAX)) as i16,
            });
        } else {
            remainder.columns = 0.0;
        }
    }
    intents
}

#[cfg(test)]
mod tests {
    use gtk::gdk;
    use minga_reference::bugs::text_window;
    use minga_reference::state::StoreMode;
    use minga_wire::generated::messages::GuiWindowContentScrollPresentation;

    use super::*;
    use crate::editor::EditorSource;
    use crate::shell::testing;

    fn cell(row: usize, col: u32, area: PointerArea) -> PointerCell {
        PointerCell { row, col, area }
    }

    fn press(cell: PointerCell, button: u32) -> PointerEvent {
        PointerEvent::Press {
            cell,
            button,
            n_press: 2,
            modifiers: gdk::ModifierType::SHIFT_MASK,
        }
    }

    fn wheel(dx: f64, dy: f64) -> PointerEvent {
        PointerEvent::Scroll {
            dx,
            dy,
            unit: gdk::ScrollUnit::Wheel,
            pitch: 20.0,
            cell_w: 10.0,
        }
    }

    #[test]
    fn a_press_on_text_names_the_presentation_row_and_offset() {
        let source = testing::source(&text_window(3, 1, StoreMode::Windowed, &["añb"]), Some(11));
        let intents = translate(
            &press(cell(0, 2, PointerArea::Text), gdk::BUTTON_PRIMARY),
            &source,
            PaneOrigin::default(),
            &mut ScrollRemainder::default(),
        );
        let [PointerIntent::Text(event)] = intents.as_slice() else {
            panic!("{intents:?}");
        };
        assert_eq!(event.window_id, 3);
        assert_eq!(event.presentation_id, 11);
        assert_eq!(event.utf16_offset, 2);
        assert_eq!(event.event_type, event::PRESS);
        assert_eq!(event.click_count, 2);
        assert_eq!(event.modifiers, super::super::keys::mods::SHIFT);
    }

    #[test]
    fn a_press_without_a_presentation_or_on_the_gutter_is_a_mouse_event_at_the_screen_cell() {
        let source = testing::source(&text_window(1, 1, StoreMode::Windowed, &["abc"]), None);
        let origin = PaneOrigin { row: 2, col: 5 };
        for area in [PointerArea::Text, PointerArea::Gutter] {
            let intents = translate(
                &press(cell(0, 1, area), gdk::BUTTON_SECONDARY),
                &source,
                origin,
                &mut ScrollRemainder::default(),
            );
            let [PointerIntent::Mouse(event)] = intents.as_slice() else {
                panic!("{intents:?}");
            };
            assert_eq!((event.row, event.button), (2, button::RIGHT));
            assert_eq!(event.col, if area == PointerArea::Gutter { 5 } else { 6 });
        }
    }

    #[test]
    fn a_press_below_the_last_row_snaps_to_it() {
        let source = testing::source(
            &text_window(1, 1, StoreMode::Windowed, &["first", "last"]),
            Some(4),
        );
        let intents = translate(
            &press(cell(9, 2, PointerArea::Text), gdk::BUTTON_PRIMARY),
            &source,
            PaneOrigin::default(),
            &mut ScrollRemainder::default(),
        );
        let [PointerIntent::Text(event)] = intents.as_slice() else {
            panic!("{intents:?}");
        };
        assert_eq!(event.presentation_id, 4);
        assert_eq!(event.row_index, 1);
        assert_eq!(event.row_id, source.row_identity(1).unwrap().0);
        assert_eq!(event.utf16_offset, 2);
    }

    #[test]
    fn a_drag_past_the_last_row_keeps_extending_on_it_and_scrolls_with_its_modifiers() {
        let source = testing::source(
            &text_window(1, 1, StoreMode::Windowed, &["first", "last"]),
            Some(4),
        );
        let intents = translate(
            &PointerEvent::Drag {
                cell: cell(30, 1, PointerArea::Text),
                modifiers: gdk::ModifierType::ALT_MASK,
                edge: (0, 1),
            },
            &source,
            PaneOrigin::default(),
            &mut ScrollRemainder::default(),
        );
        let [PointerIntent::Text(event)] = intents.as_slice() else {
            panic!("{intents:?}");
        };
        assert_eq!((event.row_index, event.utf16_offset), (1, 1));
        assert_ne!(event.row_id, 0);
        assert_eq!((event.scroll_x, event.scroll_y), (0, 1));
        assert_eq!(event.event_type, event::DRAG);
        assert_eq!(event.modifiers, super::super::keys::mods::ALT);
    }

    #[test]
    fn a_release_carries_its_modifiers_and_a_pane_with_no_rows_names_no_target() {
        let source = testing::source(&text_window(1, 1, StoreMode::Windowed, &[]), Some(4));
        let intents = translate(
            &PointerEvent::Release {
                cell: cell(0, 0, PointerArea::Text),
                button: gdk::BUTTON_PRIMARY,
                modifiers: gdk::ModifierType::CONTROL_MASK,
            },
            &source,
            PaneOrigin::default(),
            &mut ScrollRemainder::default(),
        );
        let [PointerIntent::Text(event)] = intents.as_slice() else {
            panic!("{intents:?}");
        };
        assert_eq!(event.modifiers, super::super::keys::mods::CTRL);
        assert_eq!(
            (
                event.presentation_id,
                event.row_index,
                event.row_id,
                event.utf16_offset
            ),
            (0, 0, 0, 0)
        );
        assert_eq!(event.window_id, 1);
    }

    #[test]
    fn a_middle_click_on_text_pastes_the_primary_selection() {
        let source = testing::source(&text_window(1, 1, StoreMode::Windowed, &["abc"]), Some(1));
        let mut remainder = ScrollRemainder::default();
        let at = cell(0, 1, PointerArea::Text);
        let pressed = translate(
            &press(at, gdk::BUTTON_MIDDLE),
            &source,
            PaneOrigin::default(),
            &mut remainder,
        );
        assert_eq!(pressed, vec![PointerIntent::PastePrimary]);
        let released = translate(
            &PointerEvent::Release {
                cell: at,
                button: gdk::BUTTON_MIDDLE,
                modifiers: gdk::ModifierType::empty(),
            },
            &source,
            PaneOrigin::default(),
            &mut remainder,
        );
        assert!(released.is_empty());
    }

    #[test]
    fn touchpad_scrolling_sends_whole_rows_and_keeps_the_fraction() {
        let mut window = text_window(1, 1, StoreMode::Resident, &["a", "b"]);
        window.scroll_presentation = Some(GuiWindowContentScrollPresentation {
            window_id: 1,
            content_epoch: 1,
            ..GuiWindowContentScrollPresentation::default()
        });
        let source = testing::source(&window, Some(1));
        let mut remainder = ScrollRemainder::default();
        let smooth = |dy| PointerEvent::Scroll {
            dx: 0.0,
            dy,
            unit: gdk::ScrollUnit::Surface,
            pitch: 20.0,
            cell_w: 10.0,
        };
        assert!(
            translate(
                &smooth(15.0),
                &source,
                PaneOrigin::default(),
                &mut remainder
            )
            .is_empty()
        );
        assert_eq!(
            translate(
                &smooth(15.0),
                &source,
                PaneOrigin::default(),
                &mut remainder
            ),
            vec![PointerIntent::Scroll {
                window_id: 1,
                rows: 1
            }]
        );
        assert_eq!(
            translate(
                &wheel(0.0, -1.0),
                &source,
                PaneOrigin::default(),
                &mut remainder
            ),
            vec![PointerIntent::Scroll {
                window_id: 1,
                rows: -2
            }]
        );
    }

    #[test]
    fn horizontal_scrolling_pans_only_where_the_window_allows_and_only_to_its_limit() {
        let mut window = text_window(1, 1, StoreMode::Resident, &["a long line"]);
        let mut presentation = GuiWindowContentScrollPresentation {
            window_id: 1,
            content_epoch: 1,
            horizontal_pan_limit: 4,
            ..GuiWindowContentScrollPresentation::default()
        };
        window.scroll_presentation = Some(presentation.clone());
        let fixed = testing::source(&window, Some(1));
        assert!(
            translate(
                &wheel(1.0, 0.0),
                &fixed,
                PaneOrigin::default(),
                &mut ScrollRemainder::default()
            )
            .is_empty()
        );

        presentation.flags = SCROLL_PANS;
        window.scroll_presentation = Some(presentation);
        let pans = testing::source(&window, Some(1));
        assert_eq!(
            translate(
                &wheel(5.0, 0.0),
                &pans,
                PaneOrigin::default(),
                &mut ScrollRemainder::default()
            ),
            vec![PointerIntent::Pan {
                window_id: 1,
                columns: 4
            }]
        );
        assert!(
            translate(
                &wheel(-1.0, 0.0),
                &pans,
                PaneOrigin::default(),
                &mut ScrollRemainder::default()
            )
            .is_empty()
        );
    }

    #[test]
    fn motion_on_text_sends_editor_text_hover_and_leave_clears_link_hover() {
        let source = testing::source(
            &text_window(3, 1, StoreMode::Windowed, &["def foo"]),
            Some(11),
        );

        // Motion on a displayed row emits an EditorTextEvent with MOTION (2) and modifiers.
        let on_text = translate(
            &PointerEvent::Motion {
                cell: cell(0, 4, PointerArea::Text),
                modifiers: gdk::ModifierType::CONTROL_MASK,
            },
            &source,
            PaneOrigin { row: 1, col: 2 },
            &mut ScrollRemainder::default(),
        );
        let [PointerIntent::Text(text)] = on_text.as_slice() else {
            panic!("{on_text:?}");
        };
        assert_eq!(text.window_id, 3);
        assert_eq!(text.presentation_id, 11);
        assert_eq!(text.event_type, event::MOTION);
        assert_eq!(text.button, button::NONE);
        assert_eq!(text.modifiers, crate::shell::keys::mods::CTRL);
        assert_eq!(text.utf16_offset, 4);
        assert_eq!(text.anchor_row, 1);
        assert_eq!(text.anchor_col, 6);

        // Motion below the last row does not snap onto the last line with CTRL held.
        let past_end = translate(
            &PointerEvent::Motion {
                cell: cell(5, 4, PointerArea::Text),
                modifiers: gdk::ModifierType::CONTROL_MASK,
            },
            &source,
            PaneOrigin::default(),
            &mut ScrollRemainder::default(),
        );
        let [PointerIntent::Mouse(mouse)] = past_end.as_slice() else {
            panic!("{past_end:?}");
        };
        assert_eq!(mouse.event_type, event::MOTION);
        assert_eq!(mouse.modifiers, 0);

        // Pointer leave sends (-1, -1) motion to clear cmd_hover_link.
        let left = translate(
            &PointerEvent::Leave,
            &source,
            PaneOrigin::default(),
            &mut ScrollRemainder::default(),
        );
        assert_eq!(
            left,
            vec![PointerIntent::Mouse(MouseEvent {
                row: -1,
                col: -1,
                button: button::NONE,
                modifiers: 0,
                event_type: event::MOTION,
                click_count: 1,
            })]
        );
    }
}
