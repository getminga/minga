//! `gui_completion_selection` (0xA6, framing `len16`).
//!
//! A selection-only completion update: `generation(u32) + selected_item_id(string8) + documentation(string16)` (docs/GUI_PROTOCOL.md, 0xA6). A frontend applies it only to the completion of the same generation.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_completion_selection` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiCompletionSelection {
    /// The `gui_completion` generation this selection belongs to.
    pub generation: u32,
    /// The selected item's opaque id, empty for none.
    pub selected_item_id: Vec<u8>,
    /// The selected item's documentation, empty when it has none.
    pub documentation: Vec<u8>,
}

/// Decodes the body of one `gui_completion_selection` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiCompletionSelection, ErrorKind> {
    let generation = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let selected_item_id = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let documentation = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(GuiCompletionSelection {
        generation,
        selected_item_id,
        documentation,
    })
}

/// The decoded command as the golden fixtures key it.
#[cfg(test)]
pub fn golden(value: &GuiCompletionSelection) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    GoldenValue::Map(vec![
        ("Generation", GoldenValue::Int(u64::from(value.generation))),
        (
            "SelectedItemID",
            GoldenValue::Bytes(value.selected_item_id.clone()),
        ),
        (
            "Documentation",
            GoldenValue::Bytes(value.documentation.clone()),
        ),
    ])
}
