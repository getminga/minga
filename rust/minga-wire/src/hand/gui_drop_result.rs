//! `gui_drop_result` (0xB7, framing `len32`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// The `gui_drop_result` outcome vocabulary, sent as a u8.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DropOutcome {
    /// The files were attached.
    Attached,
    /// Nothing was attached or opened.
    Refused,
    /// The files were opened in an editor pane.
    Opened,
}

impl DropOutcome {
    /// The value for a wire byte, or `None` for a byte the vocabulary does not have.
    pub fn from_wire(raw: u8) -> Option<DropOutcome> {
        match raw {
            0 => Some(DropOutcome::Attached),
            1 => Some(DropOutcome::Refused),
            2 => Some(DropOutcome::Opened),
            _ => None,
        }
    }

    /// The value's wire byte.
    pub fn to_wire(self) -> u8 {
        match self {
            DropOutcome::Attached => 0,
            DropOutcome::Refused => 1,
            DropOutcome::Opened => 2,
        }
    }
}

/// One decoded `gui_drop_result` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GuiDropResult {
    /// The `drop_files` action this answers.
    pub drop_id: u32,
    /// What became of the drop.
    pub outcome: DropOutcome,
    /// The sentence a screen reader speaks, as sent.
    pub announcement: Vec<u8>,
}

/// Decodes the body of one `gui_drop_result` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiDropResult, ErrorKind> {
    let f_drop_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_outcome = match cursor.read_u8() {
        Ok(raw) => match DropOutcome::from_wire(raw) {
            Some(v) => v,
            None => return Err(ErrorKind::UnknownEnumValue),
        },
        Err(e) => return Err(e),
    };
    let f_announcement = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(GuiDropResult {
        drop_id: f_drop_id,
        outcome: f_outcome,
        announcement: f_announcement,
    })
}

#[cfg(test)]
impl GuiDropResult {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![
            ("DropID", GoldenValue::Int(u64::from(self.drop_id))),
            (
                "Outcome",
                GoldenValue::Int(u64::from(self.outcome.to_wire())),
            ),
            (
                "Announcement",
                GoldenValue::Bytes(self.announcement.clone()),
            ),
        ])
    }
}
