//! `gui_theme` (0x74, framing `custom`).
//!
//! The schema describes only the count that opens this command, so its decoder is hand-written: `generated::decode::decode_gui_theme_prefix` reads the count and this module reads the slots after it.

use crate::codec::{Cursor, ErrorKind};
use crate::generated::decode::decode_gui_theme_prefix;
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// One theme colour: a slot id and its RGB value.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ThemeSlot {
    /// The colour role's slot id (docs/GUI_PROTOCOL.md, "Theme Color Slots").
    pub slot_id: u8,
    pub r: u8,
    pub g: u8,
    pub b: u8,
}

/// One decoded `gui_theme` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GuiTheme {
    /// The slots in the order sent. A slot id can repeat; the model decides which wins.
    pub slots: Vec<ThemeSlot>,
}

/// Decodes the body of one `gui_theme` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends, which is where `size` stops.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiTheme, ErrorKind> {
    let prefix = match decode_gui_theme_prefix(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let count = prefix.color_count as usize;
    if count * 4 > cursor.remaining() {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut slots: Vec<ThemeSlot> = Vec::new();
    let mut index = 0;
    while index < count {
        match decode_slot(cursor) {
            Ok(v) => slots.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(GuiTheme { slots })
}

fn decode_slot(cursor: &mut Cursor<'_>) -> Result<ThemeSlot, ErrorKind> {
    let slot_id = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let r = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let g = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let b = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ThemeSlot { slot_id, r, g, b })
}

#[cfg(test)]
impl GuiTheme {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        let mut slots = Vec::new();
        let mut index = 0;
        while index < self.slots.len() {
            let slot = &self.slots[index];
            slots.push(GoldenValue::Map(vec![
                ("SlotID", GoldenValue::Int(u64::from(slot.slot_id))),
                ("R", GoldenValue::Int(u64::from(slot.r))),
                ("G", GoldenValue::Int(u64::from(slot.g))),
                ("B", GoldenValue::Int(u64::from(slot.b))),
            ]));
            index += 1;
        }
        GoldenValue::Map(vec![("Slots", GoldenValue::List(slots))])
    }
}

/// Moves `cursor` from just after the opcode to the end of one `gui_theme` command, so a packet can be split without decoding it.
pub fn size(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    // GUI_PROTOCOL.md: count:u8, then count slots of slot_id:u8 + rgb.
    let count = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    cursor.skip(count as usize * 4)
}
