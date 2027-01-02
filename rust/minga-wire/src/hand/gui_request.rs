//! `gui_request` (0x87, framing `len16`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// The `gui_request` type vocabulary, sent as a u8.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RequestType {
    /// Choose a file to open.
    Open,
    /// Choose where to save the buffer.
    SaveAs,
    /// Choose one or more files to attach to an Agent draft.
    AttachFiles,
}

impl RequestType {
    /// The value for a wire byte, or `None` for a byte the vocabulary does not have.
    pub fn from_wire(raw: u8) -> Option<RequestType> {
        match raw {
            0 => Some(RequestType::Open),
            1 => Some(RequestType::SaveAs),
            2 => Some(RequestType::AttachFiles),
            _ => None,
        }
    }

    /// The value's wire byte.
    pub fn to_wire(self) -> u8 {
        match self {
            RequestType::Open => 0,
            RequestType::SaveAs => 1,
            RequestType::AttachFiles => 2,
        }
    }
}

/// One decoded `gui_request` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GuiRequest {
    /// The id the frontend's result echoes.
    pub request_id: u32,
    /// Which dialog to open.
    pub request_type: RequestType,
    /// The path to suggest, as sent; empty for Open.
    pub suggested_path: Vec<u8>,
}

/// Decodes the body of one `gui_request` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiRequest, ErrorKind> {
    let f_request_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_request_type = match cursor.read_u8() {
        Ok(raw) => match RequestType::from_wire(raw) {
            Some(v) => v,
            None => return Err(ErrorKind::UnknownEnumValue),
        },
        Err(e) => return Err(e),
    };
    let f_suggested_path = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(GuiRequest {
        request_id: f_request_id,
        request_type: f_request_type,
        suggested_path: f_suggested_path,
    })
}

#[cfg(test)]
impl GuiRequest {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![
            ("RequestID", GoldenValue::Int(u64::from(self.request_id))),
            (
                "RequestType",
                GoldenValue::Int(u64::from(self.request_type.to_wire())),
            ),
            (
                "SuggestedPath",
                GoldenValue::Bytes(self.suggested_path.clone()),
            ),
        ])
    }
}
