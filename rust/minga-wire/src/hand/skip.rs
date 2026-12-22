//! Moves a cursor past a length-prefixed string without copying it, for the `size` functions of custom-framed opcodes, which find a command's end without decoding it. This is not an opcode, so it has no `decode`.

use crate::codec::{Cursor, ErrorKind};

/// Moves past one `string8`: a u8 length and that many bytes.
pub fn string8(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    match cursor.read_u8() {
        Ok(len) => cursor.skip(len as usize),
        Err(e) => Err(e),
    }
}

/// Moves past one `string16`: a u16 length and that many bytes.
pub fn string16(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    match cursor.read_u16() {
        Ok(len) => cursor.skip(len as usize),
        Err(e) => Err(e),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_string_is_skipped_by_its_length_and_a_short_one_is_refused() {
        let mut cursor = Cursor::new(&[2, b'a', b'b', 0, 1, b'c']);
        assert_eq!(string8(&mut cursor), Ok(()));
        assert_eq!(string16(&mut cursor), Ok(()));
        assert!(cursor.is_at_end());
        assert_eq!(
            string16(&mut Cursor::new(&[0, 3, b'a'])),
            Err(ErrorKind::UnexpectedEnd)
        );
    }
}
