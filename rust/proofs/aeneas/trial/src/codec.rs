//! A byte cursor over one frame payload, as the wire crate's decoders will use it.

/// Why a decoder refused its input.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DecodeError {
    /// The payload ended before the message did.
    UnexpectedEnd,
    /// The payload starts with a different opcode.
    WrongOpcode,
    /// The payload has bytes after the message.
    TrailingBytes,
}

/// Reads big-endian integers from a borrowed payload, never past its end.
pub struct Cursor<'a> {
    pub bytes: &'a [u8],
    pub pos: usize,
}

impl<'a> Cursor<'a> {
    pub fn new(bytes: &'a [u8]) -> Cursor<'a> {
        Cursor { bytes, pos: 0 }
    }

    /// Whether every byte of the payload has been read.
    pub fn is_at_end(&self) -> bool {
        self.pos >= self.bytes.len()
    }

    pub fn read_u8(&mut self) -> Result<u8, DecodeError> {
        if self.pos < self.bytes.len() {
            let byte = self.bytes[self.pos];
            self.pos += 1;
            Ok(byte)
        } else {
            Err(DecodeError::UnexpectedEnd)
        }
    }

    pub fn read_u32(&mut self) -> Result<u32, DecodeError> {
        let b0 = match self.read_u8() {
            Ok(b) => b,
            Err(e) => return Err(e),
        };
        let b1 = match self.read_u8() {
            Ok(b) => b,
            Err(e) => return Err(e),
        };
        let b2 = match self.read_u8() {
            Ok(b) => b,
            Err(e) => return Err(e),
        };
        let b3 = match self.read_u8() {
            Ok(b) => b,
            Err(e) => return Err(e),
        };
        Ok(((b0 as u32) << 24) | ((b1 as u32) << 16) | ((b2 as u32) << 8) | (b3 as u32))
    }
}

/// Appends `value` to `out` in big-endian order.
pub fn write_u32(out: &mut Vec<u8>, value: u32) {
    out.push((value >> 24) as u8);
    out.push((value >> 16) as u8);
    out.push((value >> 8) as u8);
    out.push(value as u8);
}
