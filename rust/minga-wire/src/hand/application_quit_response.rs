//! `application_quit_response` (0x1A, framing `len16`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
use crate::generated::enums::ApplicationQuitOutcome;
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// One decoded `application_quit_response` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ApplicationQuitResponse {
    /// The `application_quit_request` this answers.
    pub request_id: u32,
    /// What the BEAM decided.
    pub outcome: ApplicationQuitOutcome,
    /// How many buffers are unsaved.
    pub dirty_count: u16,
    /// The buffer the outcome names, as sent.
    pub buffer_name: Vec<u8>,
    /// The failure detail, as sent; at most 32,000 bytes.
    pub detail: Vec<u8>,
}

/// Decodes the body of one `application_quit_response` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<ApplicationQuitResponse, ErrorKind> {
    let f_request_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_outcome = match cursor.read_u8() {
        Ok(raw) => match ApplicationQuitOutcome::from_wire(raw) {
            Some(v) => v,
            None => return Err(ErrorKind::UnknownEnumValue),
        },
        Err(e) => return Err(e),
    };
    let f_dirty_count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_buffer_name = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_detail = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ApplicationQuitResponse {
        request_id: f_request_id,
        outcome: f_outcome,
        dirty_count: f_dirty_count,
        buffer_name: f_buffer_name,
        detail: f_detail,
    })
}

#[cfg(test)]
impl ApplicationQuitResponse {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![
            ("RequestID", GoldenValue::Int(u64::from(self.request_id))),
            (
                "Outcome",
                GoldenValue::Int(u64::from(self.outcome.to_wire())),
            ),
            ("DirtyCount", GoldenValue::Int(u64::from(self.dirty_count))),
            ("BufferName", GoldenValue::Bytes(self.buffer_name.clone())),
            ("Detail", GoldenValue::Bytes(self.detail.clone())),
        ])
    }
}
