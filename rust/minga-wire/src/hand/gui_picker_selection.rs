//! `gui_picker_selection` (0xA7, framing `len16`).
//!
//! A selection-only picker update: `activation_generation(u32) + selected_item_id(u32) + reserved_zero(u32)` (docs/GUI_PROTOCOL.md, 0xA7). A frontend applies it only to the picker of the same activation generation and finds the item by its id, not its position.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_picker_selection` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiPickerSelection {
    /// The `gui_picker` activation generation this selection belongs to.
    pub activation_generation: u32,
    /// The selected item's opaque id.
    pub selected_item_id: u32,
    /// Four bytes the BEAM writes as zero, kept as sent.
    pub reserved_zero: u32,
}

/// Decodes the body of one `gui_picker_selection` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiPickerSelection, ErrorKind> {
    let activation_generation = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let selected_item_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let reserved_zero = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(GuiPickerSelection {
        activation_generation,
        selected_item_id,
        reserved_zero,
    })
}

/// The decoded command as the golden fixtures key it.
#[cfg(test)]
pub fn golden(value: &GuiPickerSelection) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    GoldenValue::Map(vec![
        (
            "ActivationGeneration",
            GoldenValue::Int(u64::from(value.activation_generation)),
        ),
        (
            "SelectedItemID",
            GoldenValue::Int(u64::from(value.selected_item_id)),
        ),
        (
            "ReservedZero",
            GoldenValue::Int(u64::from(value.reserved_zero)),
        ),
    ])
}
