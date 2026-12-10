//! `set_font` (0x50, framing `custom`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// The `set_font` weight vocabulary (docs/PROTOCOL.md), sent as a u8. The BEAM maps a weight it does not know to `Regular` before it encodes, so the wire never carries another value.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FontWeight {
    /// Thin.
    Thin,
    /// Light.
    Light,
    /// Regular, the default.
    Regular,
    /// Medium.
    Medium,
    /// Semibold.
    Semibold,
    /// Bold.
    Bold,
    /// Heavy.
    Heavy,
    /// Black.
    Black,
}

impl FontWeight {
    /// The value for a wire byte, or `None` for a byte the vocabulary does not have.
    pub fn from_wire(raw: u8) -> Option<FontWeight> {
        match raw {
            0 => Some(FontWeight::Thin),
            1 => Some(FontWeight::Light),
            2 => Some(FontWeight::Regular),
            3 => Some(FontWeight::Medium),
            4 => Some(FontWeight::Semibold),
            5 => Some(FontWeight::Bold),
            6 => Some(FontWeight::Heavy),
            7 => Some(FontWeight::Black),
            _ => None,
        }
    }

    /// The value's wire byte.
    pub fn to_wire(self) -> u8 {
        match self {
            FontWeight::Thin => 0,
            FontWeight::Light => 1,
            FontWeight::Regular => 2,
            FontWeight::Medium => 3,
            FontWeight::Semibold => 4,
            FontWeight::Bold => 5,
            FontWeight::Heavy => 6,
            FontWeight::Black => 7,
        }
    }
}

/// One decoded `set_font` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SetFont {
    /// The font size in points.
    pub size: u16,
    /// The font weight.
    pub weight: FontWeight,
    /// Whether programming ligatures are on.
    pub ligatures: bool,
    /// The font family, as sent.
    pub name: Vec<u8>,
}

/// Decodes the body of one `set_font` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends, which is where `size` stops.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<SetFont, ErrorKind> {
    let f_size = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_weight = match cursor.read_u8() {
        Ok(raw) => match FontWeight::from_wire(raw) {
            Some(v) => v,
            None => return Err(ErrorKind::UnknownEnumValue),
        },
        Err(e) => return Err(e),
    };
    let f_ligatures = match cursor.read_u8() {
        Ok(0) => false,
        Ok(1) => true,
        Ok(_) => return Err(ErrorKind::UnknownEnumValue),
        Err(e) => return Err(e),
    };
    let f_name = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(SetFont {
        size: f_size,
        weight: f_weight,
        ligatures: f_ligatures,
        name: f_name,
    })
}

#[cfg(test)]
impl SetFont {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![
            ("Size", GoldenValue::Int(u64::from(self.size))),
            ("Weight", GoldenValue::Int(u64::from(self.weight.to_wire()))),
            ("Ligatures", GoldenValue::Int(u64::from(self.ligatures))),
            ("Name", GoldenValue::Bytes(self.name.clone())),
        ])
    }
}

/// Moves `cursor` from just after the opcode to the end of one `set_font` command, so a packet can be split without decoding it.
pub fn size(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    // docs/PROTOCOL.md: size:u16, weight:u8, ligatures:u8, name_len:u16, name.
    match cursor.skip(4) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    match cursor.read_u16() {
        Ok(len) => cursor.skip(len as usize),
        Err(e) => Err(e),
    }
}
