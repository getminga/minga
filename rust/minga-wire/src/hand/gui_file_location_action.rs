//! `gui_file_location_action` (0xB2, framing `len16`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// The `gui_file_location_action` kind vocabulary, sent as a u8.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FileLocationKind {
    /// Reveal the path in the file manager.
    Reveal,
    /// Open the directory in a terminal.
    Terminal,
}

impl FileLocationKind {
    /// The value for a wire byte, or `None` for a byte the vocabulary does not have.
    pub fn from_wire(raw: u8) -> Option<FileLocationKind> {
        match raw {
            0 => Some(FileLocationKind::Reveal),
            1 => Some(FileLocationKind::Terminal),
            _ => None,
        }
    }

    /// The value's wire byte.
    pub fn to_wire(self) -> u8 {
        match self {
            FileLocationKind::Reveal => 0,
            FileLocationKind::Terminal => 1,
        }
    }
}

/// One decoded `gui_file_location_action` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GuiFileLocationAction {
    /// What to do with the path.
    pub kind: FileLocationKind,
    /// The path, as sent.
    pub path: Vec<u8>,
}

/// Decodes the body of one `gui_file_location_action` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiFileLocationAction, ErrorKind> {
    let f_kind = match cursor.read_u8() {
        Ok(raw) => match FileLocationKind::from_wire(raw) {
            Some(v) => v,
            None => return Err(ErrorKind::UnknownEnumValue),
        },
        Err(e) => return Err(e),
    };
    let f_path = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(GuiFileLocationAction {
        kind: f_kind,
        path: f_path,
    })
}

#[cfg(test)]
impl GuiFileLocationAction {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![
            ("Kind", GoldenValue::Int(u64::from(self.kind.to_wire()))),
            ("Path", GoldenValue::Bytes(self.path.clone())),
        ])
    }
}
