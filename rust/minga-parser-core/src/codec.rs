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
    pub fn new(bytes: &'a [u8]) -> Cursor<'a> {
        Cursor { bytes, pos: 0 }
    }

    /// Whether every byte of the payload has been read.
    pub fn is_at_end(&self) -> bool {
        self.pos >= self.bytes.len()
    }

    /// The number of bytes left to read.
    pub fn remaining(&self) -> usize {
        if self.pos < self.bytes.len() {
            self.bytes.len() - self.pos
        } else {
            0
        }
    }

    /// Moves past `len` bytes without allocating or reading them.
    pub fn skip(&mut self, len: usize) -> Result<(), ErrorKind> {
        if len > self.remaining() {
            return Err(ErrorKind::UnexpectedEnd);
        }
        self.pos += len;
        Ok(())
    }

    /// Reads one unsigned byte.
    pub fn read_u8(&mut self) -> Result<u8, ErrorKind> {
        match self.bytes.get(self.pos) {
            Some(&byte) => {
                self.pos += 1;
                Ok(byte)
            }
            None => Err(ErrorKind::UnexpectedEnd),
        }
    }

    /// Reads one big-endian `u16`.
    pub fn read_u16(&mut self) -> Result<u16, ErrorKind> {
        let b0 = match self.read_u8() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        let b1 = match self.read_u8() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        Ok(((b0 as u16) << 8) | (b1 as u16))
    }

    /// Reads one big-endian `u32`.
    pub fn read_u32(&mut self) -> Result<u32, ErrorKind> {
        let b0 = match self.read_u8() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        let b1 = match self.read_u8() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        let b2 = match self.read_u8() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        let b3 = match self.read_u8() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        Ok(((b0 as u32) << 24) | ((b1 as u32) << 16) | ((b2 as u32) << 8) | (b3 as u32))
    }

    /// Copies the next `len` bytes into a new `Vec<u8>`, checking `remaining()` before allocating.
    pub fn read_bytes(&mut self, len: usize) -> Result<Vec<u8>, ErrorKind> {
        if len > self.remaining() {
            return Err(ErrorKind::UnexpectedEnd);
        }
        let mut out = Vec::with_capacity(len);
        let mut index = 0;
        while index < len {
            match self.bytes.get(self.pos + index) {
                Some(&byte) => out.push(byte),
                None => return Err(ErrorKind::UnexpectedEnd),
            }
            index += 1;
        }
        self.pos += len;
        Ok(out)
    }

    /// Reads a byte string prefixed by a `u16` byte length.
    pub fn read_string16(&mut self) -> Result<Vec<u8>, ErrorKind> {
        let len = match self.read_u16() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        self.read_bytes(len as usize)
    }

    /// Reads a byte string prefixed by a `u32` byte length.
    pub fn read_string32(&mut self) -> Result<Vec<u8>, ErrorKind> {
        let len = match self.read_u32() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        self.read_bytes(len as usize)
    }
}

/// Appends one byte to `out`.
pub fn write_u8(out: &mut Vec<u8>, value: u8) {
    out.push(value);
}

/// Appends `value` to `out` in big-endian order.
pub fn write_u16(out: &mut Vec<u8>, value: u16) {
    out.push((value >> 8) as u8);
    out.push(value as u8);
}

/// Appends `value` to `out` in big-endian order.
pub fn write_u32(out: &mut Vec<u8>, value: u32) {
    out.push((value >> 24) as u8);
    out.push((value >> 16) as u8);
    out.push((value >> 8) as u8);
    out.push(value as u8);
}

/// Appends signed `value` to `out` in two's-complement big-endian order.
pub fn write_i32(out: &mut Vec<u8>, value: i32) {
    write_u32(out, value as u32);
}

/// Appends every byte of `bytes` without unchecked indexing.
pub fn write_bytes(out: &mut Vec<u8>, bytes: &[u8]) {
    let mut index = 0;
    while index < bytes.len() {
        if let Some(&byte) = bytes.get(index) {
            out.push(byte);
        }
        index += 1;
    }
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
