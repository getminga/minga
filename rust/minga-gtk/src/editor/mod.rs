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
pub use widget::{EditorView, GUTTER_LEFT_MARGIN, GUTTER_RIGHT_GAP};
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
    },
    Drag {
        cell: PointerCell,
    },
    /// A wheel or touchpad scroll, in GTK's units, with the row pitch so the shell can turn pixels into rows.
    Scroll {
        dx: f64,
        dy: f64,
        unit: gdk::ScrollUnit,
        pitch: f64,
    },
    /// A click on Minga's caret chip: the opaque `execute_command` action it carries.
    MingaChip {
        target: String,
    },
}
