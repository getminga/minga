//! `presentation_operation` (0x1C, framing `fixed:24`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// The `presentation_operation` postcondition vocabulary, sent as a u8. The BEAM sends one value, and the macOS decoder rejects any other.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Postcondition {
    /// The editor is visible and holds focus.
    EditorVisibleFocused,
}

impl Postcondition {
    /// The value for a wire byte, or `None` for a byte the vocabulary does not have.
    pub fn from_wire(raw: u8) -> Option<Postcondition> {
        match raw {
            1 => Some(Postcondition::EditorVisibleFocused),
            _ => None,
        }
    }

    /// The value's wire byte.
    pub fn to_wire(self) -> u8 {
        match self {
            Postcondition::EditorVisibleFocused => 1,
        }
    }
}

/// One decoded `presentation_operation` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PresentationOperation {
    /// The registered operation.
    pub operation_id: u64,
    /// The presentation target it waits for.
    pub target_token: u64,
    /// The window the target is in.
    pub window_id: u16,
    /// The application revision it expects.
    pub application_revision: u32,
    /// What must hold once the operation completes.
    pub postcondition: Postcondition,
}

/// Decodes the body of one `presentation_operation` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<PresentationOperation, ErrorKind> {
    let f_operation_id = match cursor.read_u64() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_target_token = match cursor.read_u64() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_window_id = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_application_revision = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_postcondition = match cursor.read_u8() {
        Ok(raw) => match Postcondition::from_wire(raw) {
            Some(v) => v,
            None => return Err(ErrorKind::UnknownEnumValue),
        },
        Err(e) => return Err(e),
    };
    Ok(PresentationOperation {
        operation_id: f_operation_id,
        target_token: f_target_token,
        window_id: f_window_id,
        application_revision: f_application_revision,
        postcondition: f_postcondition,
    })
}

#[cfg(test)]
impl PresentationOperation {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![
            ("OperationID", GoldenValue::Int(self.operation_id)),
            ("TargetToken", GoldenValue::Int(self.target_token)),
            ("WindowID", GoldenValue::Int(u64::from(self.window_id))),
            (
                "ApplicationRevision",
                GoldenValue::Int(u64::from(self.application_revision)),
            ),
            (
                "Postcondition",
                GoldenValue::Int(u64::from(self.postcondition.to_wire())),
            ),
        ])
    }
}
