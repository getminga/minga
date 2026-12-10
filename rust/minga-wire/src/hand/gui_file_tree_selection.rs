//! `gui_file_tree_selection` (0x94, framing `len16`).
//!
//! The selection and focus of an unchanged file tree: `flags(u8, bit 0 focused) + generation(u32) + selected_id(string16)` (docs/GUI_PROTOCOL.md, 0x94). A frontend applies it only to the `gui_file_tree` of the same generation.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_file_tree_selection` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiFileTreeSelection {
    /// Bit 0: the tree has focus.
    pub flags: u8,
    /// The `gui_file_tree` generation this selection belongs to.
    pub generation: u32,
    /// The selected row's stable id, empty for none.
    pub selected_id: Vec<u8>,
}

/// Decodes the body of one `gui_file_tree_selection` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiFileTreeSelection, ErrorKind> {
    let flags = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let generation = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let selected_id = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(GuiFileTreeSelection {
        flags,
        generation,
        selected_id,
    })
}

/// The decoded command as the golden fixtures key it.
#[cfg(test)]
pub fn golden(value: &GuiFileTreeSelection) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    GoldenValue::Map(vec![
        ("Flags", GoldenValue::Int(u64::from(value.flags))),
        ("Generation", GoldenValue::Int(u64::from(value.generation))),
        ("SelectedID", GoldenValue::Bytes(value.selected_id.clone())),
    ])
}
