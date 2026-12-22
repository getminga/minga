//! Platform-neutral gutter layout dimensions and line-number formatting modes.

/// How the gutter is laid out, in cells (`gui_gutter` section 0x02).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct GutterLayout {
    /// Cells for line numbers, including one spacing cell; 0 when numbers are hidden.
    pub line_number_width: u16,
    /// 0 for no signs, 2 for signs, 3 for signs and a fold column.
    pub sign_col_width: u16,
}

impl GutterLayout {
    /// Total cell width of the gutter (line numbers plus signs/fold column).
    pub fn cells(&self) -> u16 {
        self.line_number_width + self.sign_col_width
    }
}

/// Line number style (`docs/GUI_PROTOCOL.md`, 0x7B "Line number style values").
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[repr(u8)]
pub enum LineNumberStyle {
    #[default]
    Hybrid = 0,
    Absolute = 1,
    Relative = 2,
    None = 3,
}

impl LineNumberStyle {
    /// Decodes a wire `line_number_style` byte into [`LineNumberStyle`].
    pub fn from_wire(raw: u8) -> LineNumberStyle {
        match raw {
            1 => LineNumberStyle::Absolute,
            2 => LineNumberStyle::Relative,
            3 => LineNumberStyle::None,
            _ => LineNumberStyle::Hybrid,
        }
    }

    /// Encodes this style back to its wire `u8` representation.
    pub fn to_wire(self) -> u8 {
        self as u8
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gutter_layout_cells_sums_widths() {
        let layout = GutterLayout {
            line_number_width: 4,
            sign_col_width: 3,
        };
        assert_eq!(layout.cells(), 7);
    }

    #[test]
    fn line_number_style_wire_roundtrip() {
        for (raw, expected) in [
            (0, LineNumberStyle::Hybrid),
            (1, LineNumberStyle::Absolute),
            (2, LineNumberStyle::Relative),
            (3, LineNumberStyle::None),
            (99, LineNumberStyle::Hybrid),
        ] {
            let style = LineNumberStyle::from_wire(raw);
            assert_eq!(style, expected);
            if raw <= 3 {
                assert_eq!(style.to_wire(), raw);
            }
        }
    }
}
