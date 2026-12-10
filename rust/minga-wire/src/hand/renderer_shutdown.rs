//! `renderer_shutdown` (0x14, framing `fixed:1`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// One decoded `renderer_shutdown` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RendererShutdown {}

/// Decodes the body of one `renderer_shutdown` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(_cursor: &mut Cursor<'_>) -> Result<RendererShutdown, ErrorKind> {
    Ok(RendererShutdown {})
}

#[cfg(test)]
impl RendererShutdown {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![])
    }
}
