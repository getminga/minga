//! The editor surface: a window's text drawn as one GTK widget (#5483).
//!
//! [`EditorView`] draws rows with Pango inside `snapshot()` rather than through `GtkTextView`, which would own the buffer, caret and selection that the BEAM owns (`rust/AGENTS.md`). It reads one window's committed content through the [`EditorSource`] trait, and the app shell hands it a new source for each presented frame.
//!
//! - **Rows** are shaped once per row identity and drawn from a cached render node, so an unchanged row costs nothing however far it scrolls ([`cache`]). Every grapheme sits on the column the BEAM assigned ([`columns`], [`text`]); the widget never re-flows a row.
//! - **Colours** come from the rows themselves and from the [`EditorTheme`] the caller passes, built from the stylesheet's design roles and the theme's editor slots. A new theme rebuilds the render nodes and keeps the shaped text.
//! - **Motion** is the macOS app's: the caret glides 35 ms in a straight line and blinks 530 ms on, 530 ms off ([`motion`]); with Reduce Motion on it jumps and stays solid.
//! - **Row fit** belongs to the frontend (ADR-0001): the widget reports the rows and columns that fit whenever they change, through [`EditorView::connect_grid_size`]. A local scroll offset only moves where rows are drawn ([`EditorView::set_local_offset`]).
//! - **Input** leaves as rows and columns: clicks, drags and scrolls go to [`EditorView::connect_pointer`]; turning them into protocol messages is the app shell's job.
//! - **Assistive technology** reads the presented rows, caret and selection through GTK's accessible text interface ([`accessible`]).

pub mod accessible;
pub mod authorship;
pub mod cache;
pub mod columns;
pub mod motion;
pub mod paint;
pub mod scenes;
pub mod source;
pub mod text;
pub mod theme;
mod widget;
pub mod wire_source;

use gtk::gdk;
use gtk4 as gtk;

pub use source::EditorSource;
pub use text::{CellMetrics, FontSpec};
pub use theme::EditorTheme;
pub use widget::{
    EditorView, GUTTER_LEFT_MARGIN, GUTTER_RIGHT_GAP, HoveredCapsule, InlineObjectEvent,
    PresentedCapsule,
};
pub use wire_source::WireSource;

/// The rows and columns that fit the widget, which the app shell reports to the BEAM in `ready` and `resize`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct GridSize {
    pub rows: u16,
    pub cols: u16,
}

/// Which part of the pane a pointer is over.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PointerArea {
    Gutter,
    Text,
}

/// Text the input method is composing, drawn at the caret until it is committed or cancelled. It is a local presentation the BEAM never sees (`docs/agents/rendering-ownership.md`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Preedit {
    pub text: String,
    /// The input method's cursor, as a byte offset into `text`.
    pub cursor: usize,
}

/// A press whose release the BEAM is still owed: its button, and whether it landed on text, which captures the release as a text event even over the gutter, as macOS captures the gesture.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct OwedRelease {
    pub button: u32,
    pub on_text: bool,
}

/// The press the widget is still owed a release for. Two GTK gestures report releases (the click gesture, and the drag gesture, because GTK may stop the click gesture once a drag moves past the double-click distance), and the BEAM must see exactly one release per press.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ReleaseLedger {
    owed: Option<OwedRelease>,
}

impl ReleaseLedger {
    /// A press of `next`, or `None` for a click the widget handles itself. Returns a release still owed for an earlier button, which is sent before the new press so no press is left without its release.
    pub fn press(&mut self, next: Option<OwedRelease>) -> Option<OwedRelease> {
        std::mem::replace(&mut self.owed, next)
    }

    /// A gesture reported `button`'s release. Returns the release to send, or `None` when it was already sent or no press of that button is owed.
    pub fn release(&mut self, button: u32) -> Option<OwedRelease> {
        match self.owed {
            Some(owed) if owed.button == button => self.owed.take(),
            _ => None,
        }
    }
}

/// A pointer position as the user sees it: the presented row (through any local scroll offset) and the display column in that row (counting the BEAM's horizontal scroll).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PointerCell {
    pub row: usize,
    pub col: u32,
    pub area: PointerArea,
}

/// A click, drag or scroll on the widget.
#[derive(Clone, Debug, PartialEq)]
pub enum PointerEvent {
    Press {
        cell: PointerCell,
        button: u32,
        n_press: u32,
        modifiers: gdk::ModifierType,
    },
    Release {
        cell: PointerCell,
        button: u32,
        modifiers: gdk::ModifierType,
    },
    /// The pointer moved over the widget without an active drag.
    Motion {
        cell: PointerCell,
        modifiers: gdk::ModifierType,
    },
    /// The pointer left the widget.
    Leave,
    /// The pointer moved with the primary button held. `cell` is the cell under the pointer clamped into the widget, as macOS clamps the point into the pane, so a drag past an edge keeps naming the nearest drawn cell.
    Drag {
        cell: PointerCell,
        modifiers: gdk::ModifierType,
        /// -1, 0 or 1 for each axis: whether the pointer is past the pane's left or top edge (-1) or its right or bottom edge (1), so the BEAM scrolls the selection along (`editor_text_event` `scroll_x` and `scroll_y`).
        edge: (i8, i8),
    },
    /// A wheel or touchpad scroll, in GTK's units, with the row pitch so the shell can turn pixels into rows.
    Scroll {
        dx: f64,
        dy: f64,
        unit: gdk::ScrollUnit,
        pitch: f64,
        /// One column's width, so the shell can turn horizontal pixels into columns.
        cell_w: f64,
    },
    /// A click on Minga's caret chip: the opaque `execute_command` action it carries.
    MingaChip { target: String },
}

#[cfg(test)]
mod tests {
    use super::{OwedRelease, ReleaseLedger};

    const PRIMARY: u32 = 1;
    const MIDDLE: u32 = 2;

    fn owed(button: u32) -> Option<OwedRelease> {
        Some(OwedRelease {
            button,
            on_text: true,
        })
    }

    #[test]
    fn a_click_release_then_a_drag_end_send_one_release() {
        let mut ledger = ReleaseLedger::default();
        assert_eq!(ledger.press(owed(PRIMARY)), None);
        // The click gesture reports first; the drag gesture's end finds nothing owed.
        assert_eq!(ledger.release(PRIMARY), owed(PRIMARY));
        assert_eq!(ledger.release(PRIMARY), None);
    }

    #[test]
    fn a_drag_end_then_a_click_release_send_one_release() {
        let mut ledger = ReleaseLedger::default();
        ledger.press(owed(PRIMARY));
        // The drag gesture ends first; the click gesture's late release finds nothing owed.
        assert_eq!(ledger.release(PRIMARY), owed(PRIMARY));
        assert_eq!(ledger.release(PRIMARY), None);
    }

    #[test]
    fn a_middle_button_drag_sends_its_one_release() {
        let mut ledger = ReleaseLedger::default();
        ledger.press(owed(MIDDLE));
        assert_eq!(ledger.release(PRIMARY), None);
        assert_eq!(ledger.release(MIDDLE), owed(MIDDLE));
        assert_eq!(ledger.release(MIDDLE), None);
    }

    #[test]
    fn a_second_press_while_the_first_is_held_releases_the_first() {
        let mut ledger = ReleaseLedger::default();
        ledger.press(owed(PRIMARY));
        assert_eq!(ledger.press(owed(MIDDLE)), owed(PRIMARY));
        assert_eq!(ledger.release(PRIMARY), None);
        assert_eq!(ledger.release(MIDDLE), owed(MIDDLE));
        // A click the widget handles itself owes nothing, but still settles the one before it.
        ledger.press(owed(PRIMARY));
        assert_eq!(ledger.press(None), owed(PRIMARY));
        assert_eq!(ledger.release(PRIMARY), None);
    }
}
