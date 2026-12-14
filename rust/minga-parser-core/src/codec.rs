//! Byte primitives for decoding commands and encoding events.
//!
//! Written in the pure, Aeneas-friendly subset: no `unsafe`, no interior mutability,
//! no unchecked slice indexing, no `core::fmt`, and compare-before-arithmetic bounds checks.

/// Why a primitive, decoder, or framing check refused its input.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ErrorKind {
    /// The payload ended before the message did.
    UnexpectedEnd,
    /// The payload has bytes after the message.
    TrailingBytes,
    /// The opcode is not a `beam_to_parser` opcode this crate knows.
    UnknownOpcode,
    /// An enum field carries a value outside its closed vocabulary.
    UnknownEnumValue,
    /// A count says there are more elements than the bytes left could hold.
    CountExceedsWindow,
    /// A packet's length prefix is over `MAX_PACKET_BYTES`.
    PacketTooLarge,
}

/// A decoder or framing failure, with the opcode it was reading and the byte offset where it stopped.
///
/// `opcode` is `None` only when the failure comes before any opcode byte, such as an empty slice
/// or a truncated packet length prefix.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DecodeError {
    pub opcode: Option<u8>,
    pub offset: usize,
    pub kind: ErrorKind,
}

/// A length, count, or bounded field does not fit its wire limit.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TooLarge;

/// Why an encoder refused a message or packet.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EncodeErrorKind {
    /// A length, count, or bounded field does not fit its wire limit.
    TooLarge,
    /// A packet payload exceeds `MAX_PACKET_BYTES`.
    PacketTooLarge,
}

/// An encoder failure, with the opcode it was writing and the output byte offset where it stopped.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct EncodeError {
    pub opcode: u8,
    pub offset: usize,
    pub kind: EncodeErrorKind,
}

/// Reads big-endian integers and byte slices from a borrowed payload without reading past the end.
pub struct Cursor<'a> {
    pub bytes: &'a [u8],
    pub pos: usize,
}

impl<'a> Cursor<'a> {
    /// Creates a cursor positioned at the start of `bytes`.
    #[inline]
    pub fn new(bytes: &'a [u8]) -> Cursor<'a> {
        Cursor { bytes, pos: 0 }
    }

    /// Whether every byte of the payload has been read.
    #[inline]
    pub fn is_at_end(&self) -> bool {
        self.pos >= self.bytes.len()
    }

    /// The number of bytes left to read.
    #[inline]
    pub fn remaining(&self) -> usize {
        if self.pos < self.bytes.len() {
            self.bytes.len() - self.pos
        } else {
            0
        }
    }

    /// Moves past `len` bytes without allocating or reading them.
    #[inline]
    pub fn skip(&mut self, len: usize) -> Result<(), ErrorKind> {
        if len > self.remaining() {
            return Err(ErrorKind::UnexpectedEnd);
        }
        self.pos += len;
        Ok(())
    }

    /// Reads one unsigned byte.
    #[inline]
    pub fn read_u8(&mut self) -> Result<u8, ErrorKind> {
        if self.pos < self.bytes.len() {
            let byte = self.bytes[self.pos];
            self.pos += 1;
            Ok(byte)
        } else {
            Err(ErrorKind::UnexpectedEnd)
        }
    }

    /// Reads one big-endian `u16`.
    #[inline]
    pub fn read_u16(&mut self) -> Result<u16, ErrorKind> {
        if self.bytes.len() < 2 || self.pos > self.bytes.len() - 2 {
            return Err(ErrorKind::UnexpectedEnd);
        }
        let p = self.pos;
        let value = u16::from_be_bytes([self.bytes[p], self.bytes[p + 1]]);
        self.pos = p + 2;
        Ok(value)
    }

    /// Reads one big-endian `u32`.
    #[inline]
    pub fn read_u32(&mut self) -> Result<u32, ErrorKind> {
        if self.bytes.len() < 4 || self.pos > self.bytes.len() - 4 {
            return Err(ErrorKind::UnexpectedEnd);
        }
        let p = self.pos;
        let value = u32::from_be_bytes([
            self.bytes[p],
            self.bytes[p + 1],
            self.bytes[p + 2],
            self.bytes[p + 3],
        ]);
        self.pos = p + 4;
        Ok(value)
    }

    /// Borrows the next `len` bytes without allocating, checking `remaining()` first.
    #[inline]
    pub fn read_slice(&mut self, len: usize) -> Result<&'a [u8], ErrorKind> {
        if len > self.remaining() {
            return Err(ErrorKind::UnexpectedEnd);
        }
        let start = self.pos;
        let end = start + len;
        self.pos = end;
        Ok(&self.bytes[start..end])
    }

    /// Copies the next `len` bytes into a new `Vec<u8>`, checking `remaining()` before allocating.
    #[inline]
    pub fn read_bytes(&mut self, len: usize) -> Result<Vec<u8>, ErrorKind> {
        let slice = match self.read_slice(len) {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        let mut out = Vec::with_capacity(len);
        out.extend_from_slice(slice);
        Ok(out)
    }

    /// Borrows a byte string prefixed by a `u16` byte length.
    #[inline]
    pub fn read_string16_slice(&mut self) -> Result<&'a [u8], ErrorKind> {
        let len = match self.read_u16() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        self.read_slice(len as usize)
    }

    /// Borrows a byte string prefixed by a `u32` byte length.
    #[inline]
    pub fn read_string32_slice(&mut self) -> Result<&'a [u8], ErrorKind> {
        let len = match self.read_u32() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        self.read_slice(len as usize)
    }

    /// Reads a byte string prefixed by a `u16` byte length.
    #[inline]
    pub fn read_string16(&mut self) -> Result<Vec<u8>, ErrorKind> {
        let len = match self.read_u16() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        self.read_bytes(len as usize)
    }

    /// Reads a byte string prefixed by a `u32` byte length.
    #[inline]
    pub fn read_string32(&mut self) -> Result<Vec<u8>, ErrorKind> {
        let len = match self.read_u32() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        self.read_bytes(len as usize)
    }
}

/// Appends one byte to `out`.
#[inline]
pub fn write_u8(out: &mut Vec<u8>, value: u8) {
    out.push(value);
}

/// Appends `value` to `out` in big-endian order.
#[inline]
pub fn write_u16(out: &mut Vec<u8>, value: u16) {
    out.extend_from_slice(&value.to_be_bytes());
}

/// Appends `value` to `out` in big-endian order.
#[inline]
pub fn write_u32(out: &mut Vec<u8>, value: u32) {
    out.extend_from_slice(&value.to_be_bytes());
}

/// Appends signed `value` to `out` in two's-complement big-endian order.
#[inline]
pub fn write_i32(out: &mut Vec<u8>, value: i32) {
    write_u32(out, value as u32);
}

/// Appends every byte of `bytes` in bulk.
#[inline]
pub fn write_bytes(out: &mut Vec<u8>, bytes: &[u8]) {
    out.extend_from_slice(bytes);
}

/// Appends `len` as a `u16` count, refusing a count over `0xFFFF`.
pub fn write_count_u16(out: &mut Vec<u8>, len: usize) -> Result<(), TooLarge> {
    if len > 0xFFFF {
        return Err(TooLarge);
    }
    write_u16(out, len as u16);
    Ok(())
}

/// Appends `len` as a `u32` count, refusing a count over `0xFFFF_FFFF`.
pub fn write_count_u32(out: &mut Vec<u8>, len: usize) -> Result<(), TooLarge> {
    if len > 0xFFFF_FFFF {
        return Err(TooLarge);
    }
    write_u32(out, len as u32);
    Ok(())
}

/// Writes a byte string prefixed by a `u16` byte length.
pub fn write_string16(out: &mut Vec<u8>, bytes: &[u8]) -> Result<(), TooLarge> {
    match write_count_u16(out, bytes.len()) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    write_bytes(out, bytes);
    Ok(())
}

/// Writes a byte string prefixed by a `u32` byte length.
pub fn write_string32(out: &mut Vec<u8>, bytes: &[u8]) -> Result<(), TooLarge> {
    match write_count_u32(out, bytes.len()) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    write_bytes(out, bytes);
    Ok(())
}
