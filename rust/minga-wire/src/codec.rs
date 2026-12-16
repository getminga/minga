//! The byte primitives every decoder and encoder in this crate is built from.
//!
//! `Cursor`, `read_u8`, `read_u32` and `write_u32` are copied from the proof trial (`rust/proofs/aeneas/trial/src/codec.rs`) without changing their shape, so the lemmas proved there carry over. The other widths are built the same way, one `read_u8` or `push` per byte, so one lemma per primitive covers every generated message. Keep this file inside the provable subset recorded on #5399: no `unsafe`, no interior mutability, plain `while` loops with an index, and `match` on error paths in place of `?`.

/// Why a primitive, a decoder or a framing check refused its input.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ErrorKind {
    /// The payload ended before the message did.
    UnexpectedEnd,
    /// The payload starts with a different opcode.
    WrongOpcode,
    /// The payload has bytes after the message.
    TrailingBytes,
    /// The opcode is not a `beam_to_frontend` opcode this crate knows, and its size cannot be read from the wire.
    UnknownOpcode,
    /// An enum field carries a value its vocabulary does not have. The `ready` handshake requires an exact protocol version, so this means the two sides disagree about the protocol.
    UnknownEnumValue,
    /// A count says there are more elements than the bytes left could hold.
    CountExceedsWindow,
    /// A packet's length prefix is over `MAX_PACKET_BYTES`.
    PacketTooLarge,
    /// The opcode is known, but its decoder has not been written yet.
    NotDecodedYet,
    /// A sectioned command carries a second copy of a section the schema does not mark repeatable.
    DuplicateSection,
}

/// A decoder or framing failure, with the opcode it was reading and the byte offset where it stopped.
///
/// `opcode` is `None` only when the failure comes before any opcode byte, such as a truncated packet length prefix. `offset` counts from the start of the slice the caller passed in: the stream for packet framing, the packet for commands.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DecodeError {
    pub opcode: Option<u8>,
    pub offset: usize,
    pub kind: ErrorKind,
}

impl core::fmt::Display for DecodeError {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        match self.opcode {
            Some(opcode) => write!(
                f,
                "{:?} in opcode 0x{opcode:02X} at byte {}",
                self.kind, self.offset
            ),
            None => write!(f, "{:?} at byte {}", self.kind, self.offset),
        }
    }
}

impl std::error::Error for DecodeError {}

/// A length or count does not fit its wire width, so the value cannot be encoded.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TooLarge;

/// Why an encoder refused a message.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EncodeErrorKind {
    /// A length, count or 24-bit value does not fit its wire width.
    TooLarge,
    /// The opcode is known, but its encoder has not been written yet.
    NotEncodedYet,
}

/// An encoder failure, with the opcode it was writing and the output length when it stopped.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct EncodeError {
    pub opcode: u8,
    pub offset: usize,
    pub kind: EncodeErrorKind,
}

impl core::fmt::Display for EncodeError {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        write!(
            f,
            "{:?} in opcode 0x{:02X} at output byte {}",
            self.kind, self.opcode, self.offset
        )
    }
}

impl std::error::Error for EncodeError {}

/// Reads big-endian integers from a borrowed payload, never past its end.
///
/// `pos` is an offset into `bytes`. A decoder that must stay inside a section reads through a `window`, which ends `bytes` at the section's end but keeps offsets counting from the same start, so an error offset always points into the caller's packet.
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

    /// The number of bytes left to read.
    pub fn remaining(&self) -> usize {
        if self.pos < self.bytes.len() {
            self.bytes.len() - self.pos
        } else {
            0
        }
    }

    /// A cursor over the next `len` bytes, at the same offsets. It does not move this cursor.
    pub fn window(&self, len: usize) -> Result<Cursor<'a>, ErrorKind> {
        // `pos` is public, so a hand decoder could move it past the end; refuse that instead of panicking on the slice.
        if self.pos > self.bytes.len() || len > self.remaining() {
            return Err(ErrorKind::UnexpectedEnd);
        }
        Ok(Cursor {
            bytes: &self.bytes[..self.pos + len],
            pos: self.pos,
        })
    }

    /// Moves past `len` bytes without reading them.
    pub fn skip(&mut self, len: usize) -> Result<(), ErrorKind> {
        if len > self.remaining() {
            return Err(ErrorKind::UnexpectedEnd);
        }
        self.pos += len;
        Ok(())
    }

    pub fn read_u8(&mut self) -> Result<u8, ErrorKind> {
        if self.pos < self.bytes.len() {
            let byte = self.bytes[self.pos];
            self.pos += 1;
            Ok(byte)
        } else {
            Err(ErrorKind::UnexpectedEnd)
        }
    }

    pub fn read_u16(&mut self) -> Result<u16, ErrorKind> {
        let b0 = match self.read_u8() {
            Ok(b) => b,
            Err(e) => return Err(e),
        };
        let b1 = match self.read_u8() {
            Ok(b) => b,
            Err(e) => return Err(e),
        };
        Ok(((b0 as u16) << 8) | (b1 as u16))
    }

    pub fn read_u24(&mut self) -> Result<u32, ErrorKind> {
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
        Ok(((b0 as u32) << 16) | ((b1 as u32) << 8) | (b2 as u32))
    }

    pub fn read_u32(&mut self) -> Result<u32, ErrorKind> {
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

    pub fn read_u64(&mut self) -> Result<u64, ErrorKind> {
        let high = match self.read_u32() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        let low = match self.read_u32() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        Ok(((high as u64) << 32) | (low as u64))
    }

    /// Copies the next `len` bytes. The length is checked against the bytes left before anything is allocated.
    pub fn read_bytes(&mut self, len: usize) -> Result<Vec<u8>, ErrorKind> {
        if len > self.remaining() {
            return Err(ErrorKind::UnexpectedEnd);
        }
        let mut out = Vec::with_capacity(len);
        let mut index = 0;
        while index < len {
            out.push(self.bytes[self.pos + index]);
            index += 1;
        }
        self.pos += len;
        Ok(out)
    }

    /// A string with a u8 byte length. The bytes are returned as sent; checking UTF-8 is the reader's job.
    pub fn read_string8(&mut self) -> Result<Vec<u8>, ErrorKind> {
        let len = match self.read_u8() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        self.read_bytes(len as usize)
    }

    /// A string with a u16 byte length.
    pub fn read_string16(&mut self) -> Result<Vec<u8>, ErrorKind> {
        let len = match self.read_u16() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        self.read_bytes(len as usize)
    }

    /// A string with a u32 byte length.
    pub fn read_string32(&mut self) -> Result<Vec<u8>, ErrorKind> {
        let len = match self.read_u32() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        self.read_bytes(len as usize)
    }
}

/// Appends `value` to `out` in big-endian order.
pub fn write_u16(out: &mut Vec<u8>, value: u16) {
    out.push((value >> 8) as u8);
    out.push(value as u8);
}

/// Appends the low 24 bits of `value`, refusing a value that needs more.
pub fn write_u24(out: &mut Vec<u8>, value: u32) -> Result<(), TooLarge> {
    if value > 0x00FF_FFFF {
        return Err(TooLarge);
    }
    out.push((value >> 16) as u8);
    out.push((value >> 8) as u8);
    out.push(value as u8);
    Ok(())
}

/// Appends `value` to `out` in big-endian order.
pub fn write_u32(out: &mut Vec<u8>, value: u32) {
    out.push((value >> 24) as u8);
    out.push((value >> 16) as u8);
    out.push((value >> 8) as u8);
    out.push(value as u8);
}

/// Appends `value` to `out` in big-endian order.
pub fn write_u64(out: &mut Vec<u8>, value: u64) {
    write_u32(out, (value >> 32) as u32);
    write_u32(out, value as u32);
}

/// Appends every byte of `bytes`.
pub fn write_bytes(out: &mut Vec<u8>, bytes: &[u8]) {
    let mut index = 0;
    while index < bytes.len() {
        out.push(bytes[index]);
        index += 1;
    }
}

/// Appends `len` as a u8 count, refusing a count over 255.
pub fn write_count_u8(out: &mut Vec<u8>, len: usize) -> Result<(), TooLarge> {
    if len > 0xFF {
        return Err(TooLarge);
    }
    out.push(len as u8);
    Ok(())
}

/// Appends `len` as a u16 count, refusing a count over 65,535.
pub fn write_count_u16(out: &mut Vec<u8>, len: usize) -> Result<(), TooLarge> {
    if len > 0xFFFF {
        return Err(TooLarge);
    }
    write_u16(out, len as u16);
    Ok(())
}

/// Appends `len` as a u32 count, refusing a count over 4,294,967,295.
pub fn write_count_u32(out: &mut Vec<u8>, len: usize) -> Result<(), TooLarge> {
    if len > 0xFFFF_FFFF {
        return Err(TooLarge);
    }
    write_u32(out, len as u32);
    Ok(())
}

/// A string with a u8 byte length.
pub fn write_string8(out: &mut Vec<u8>, bytes: &[u8]) -> Result<(), TooLarge> {
    match write_count_u8(out, bytes.len()) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    write_bytes(out, bytes);
    Ok(())
}

/// A string with a u16 byte length.
pub fn write_string16(out: &mut Vec<u8>, bytes: &[u8]) -> Result<(), TooLarge> {
    match write_count_u16(out, bytes.len()) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    write_bytes(out, bytes);
    Ok(())
}

/// A string with a u32 byte length.
pub fn write_string32(out: &mut Vec<u8>, bytes: &[u8]) -> Result<(), TooLarge> {
    match write_count_u32(out, bytes.len()) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    write_bytes(out, bytes);
    Ok(())
}

/// Writes the length of everything after the two bytes at `at` into those bytes, as a u16.
///
/// Fewer than two bytes from `at` to the end of `out` is refused too, so no input can make the length negative or index past `out`.
pub fn patch_len16(out: &mut [u8], at: usize) -> Result<(), TooLarge> {
    if out.len() < 2 || at > out.len() - 2 {
        return Err(TooLarge);
    }
    let len = out.len() - 2 - at;
    if len > 0xFFFF {
        return Err(TooLarge);
    }
    out[at] = (len >> 8) as u8;
    out[at + 1] = len as u8;
    Ok(())
}

/// Writes the length of everything after the four bytes at `at` into those bytes, as a u32.
///
/// Fewer than four bytes from `at` to the end of `out` is refused too, so no input can make the length negative or index past `out`.
pub fn patch_len32(out: &mut [u8], at: usize) -> Result<(), TooLarge> {
    if out.len() < 4 || at > out.len() - 4 {
        return Err(TooLarge);
    }
    let len = out.len() - 4 - at;
    if len > 0xFFFF_FFFF {
        return Err(TooLarge);
    }
    out[at] = (len >> 24) as u8;
    out[at + 1] = (len >> 16) as u8;
    out[at + 2] = (len >> 8) as u8;
    out[at + 3] = len as u8;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_what_it_writes_at_every_width() {
        let mut out = Vec::new();
        out.push(0xAB);
        write_u16(&mut out, 0x0102);
        assert_eq!(write_u24(&mut out, 0x0A0B0C), Ok(()));
        write_u32(&mut out, 0xDEAD_BEEF);
        write_u64(&mut out, 0x0102_0304_0506_0708);
        assert_eq!(write_string16(&mut out, "λx".as_bytes()), Ok(()));
        let mut cursor = Cursor::new(&out);
        assert_eq!(cursor.read_u8(), Ok(0xAB));
        assert_eq!(cursor.read_u16(), Ok(0x0102));
        assert_eq!(cursor.read_u24(), Ok(0x0A0B0C));
        assert_eq!(cursor.read_u32(), Ok(0xDEAD_BEEF));
        assert_eq!(cursor.read_u64(), Ok(0x0102_0304_0506_0708));
        assert_eq!(cursor.read_string16(), Ok("λx".as_bytes().to_vec()));
        assert!(cursor.is_at_end());
    }

    #[test]
    fn a_short_read_fails_without_reading_past_the_end() {
        let bytes = [1, 2, 3];
        let mut cursor = Cursor::new(&bytes);
        assert_eq!(cursor.read_u32(), Err(ErrorKind::UnexpectedEnd));
        assert_eq!(cursor.pos, 3);
        let mut cursor = Cursor::new(&bytes);
        assert_eq!(cursor.read_u64(), Err(ErrorKind::UnexpectedEnd));
    }

    #[test]
    fn a_string_longer_than_the_payload_fails_before_allocating() {
        let bytes = [0xFF, 0xFF, 0xFF, 0xFF, b'a'];
        let mut cursor = Cursor::new(&bytes);
        assert_eq!(cursor.read_string32(), Err(ErrorKind::UnexpectedEnd));
    }

    #[test]
    fn a_window_stops_reads_at_its_end_but_keeps_offsets() {
        let bytes = [9, 1, 2, 3, 4];
        let mut cursor = Cursor::new(&bytes);
        cursor.pos = 1;
        let mut window = match cursor.window(2) {
            Ok(w) => w,
            Err(e) => panic!("{e:?}"),
        };
        assert_eq!(window.read_u16(), Ok(0x0102));
        assert_eq!(window.pos, 3);
        assert_eq!(window.read_u8(), Err(ErrorKind::UnexpectedEnd));
        assert_eq!(cursor.window(5).err(), Some(ErrorKind::UnexpectedEnd));
    }

    #[test]
    fn encoders_refuse_values_that_do_not_fit() {
        let mut out = Vec::new();
        assert_eq!(write_u24(&mut out, 0x0100_0000), Err(TooLarge));
        assert_eq!(write_string8(&mut out, &[0; 256]), Err(TooLarge));
        assert_eq!(write_count_u16(&mut out, 0x1_0000), Err(TooLarge));
        let mut long = vec![0; 2];
        long.extend(std::iter::repeat_n(7, 0x1_0000));
        assert_eq!(patch_len16(&mut long, 0), Err(TooLarge));
    }

    #[test]
    fn a_length_patch_with_no_room_for_its_bytes_is_refused() {
        let mut out = vec![0; 3];
        assert_eq!(patch_len16(&mut out, 1), Ok(()));
        assert_eq!(out, [0, 0, 0]);
        assert_eq!(patch_len16(&mut out, 2), Err(TooLarge));
        assert_eq!(patch_len16(&mut [0], 0), Err(TooLarge));
        assert_eq!(patch_len16(&mut out, usize::MAX), Err(TooLarge));
        let mut out = vec![0; 5];
        assert_eq!(patch_len32(&mut out, 0), Ok(()));
        assert_eq!(out, [0, 0, 0, 1, 0]);
        assert_eq!(patch_len32(&mut out, 2), Err(TooLarge));
        assert_eq!(patch_len32(&mut [0; 3], 0), Err(TooLarge));
        assert_eq!(patch_len32(&mut out, usize::MAX), Err(TooLarge));
    }
}
