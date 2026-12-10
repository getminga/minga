//! `gui_hover_action` (0x96, framing `len16`).
//!
//! The footer of the visible hover: `valid(u8)`, and when it is 1, `offer_id(u64) + flags(u8) + open_label(string16) + open_key(string16) + actions_key(string16)` (docs/GUI_PROTOCOL.md, 0x96). `valid` is a tag, so the command decodes to `GuiHoverAction::NoOffer` or `GuiHoverAction::Offer`.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_hover_action` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum GuiHoverAction {
    /// `valid` 0: the frontend clears the footer.
    #[default]
    NoOffer,
    /// `valid` 1: the presented offer and what its footer shows.
    Offer(HoverOffer),
}

/// The offer a valid `gui_hover_action` carries.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct HoverOffer {
    /// The identity footer actions and links echo back.
    pub offer_id: u64,
    /// 0x01 Actions, 0x02 Focus, 0x04 Copy, 0x08 Close, 0x10 Tab and Return navigate links.
    pub flags: u8,
    /// The Open action's verb, empty when there is none.
    pub open_label: Vec<u8>,
    /// The Open action's key, empty when there is none.
    pub open_key: Vec<u8>,
    /// The key bound to Actions, empty when unbound or the caret is elsewhere.
    pub actions_key: Vec<u8>,
}

/// Decodes the body of one `gui_hover_action` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiHoverAction, ErrorKind> {
    let valid = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match valid {
        0 => Ok(GuiHoverAction::NoOffer),
        1 => match decode_offer(cursor) {
            Ok(offer) => Ok(GuiHoverAction::Offer(offer)),
            Err(e) => Err(e),
        },
        _ => {
            cursor.pos -= 1;
            Err(ErrorKind::UnknownEnumValue)
        }
    }
}

fn decode_offer(cursor: &mut Cursor<'_>) -> Result<HoverOffer, ErrorKind> {
    let offer_id = match cursor.read_u64() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let flags = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let open_label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let open_key = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let actions_key = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(HoverOffer {
        offer_id,
        flags,
        open_label,
        open_key,
        actions_key,
    })
}

/// The decoded command as the golden fixtures key it: `Valid`, and the offer's fields only when there is one.
#[cfg(test)]
pub fn golden(value: &GuiHoverAction) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    match value {
        GuiHoverAction::NoOffer => GoldenValue::Map(vec![("Valid", GoldenValue::Int(0))]),
        GuiHoverAction::Offer(offer) => GoldenValue::Map(vec![
            ("Valid", GoldenValue::Int(1)),
            ("OfferID", GoldenValue::Int(offer.offer_id)),
            ("Flags", GoldenValue::Int(u64::from(offer.flags))),
            ("OpenLabel", GoldenValue::Bytes(offer.open_label.clone())),
            ("OpenKey", GoldenValue::Bytes(offer.open_key.clone())),
            ("ActionsKey", GoldenValue::Bytes(offer.actions_key.clone())),
        ]),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_valid_byte_other_than_zero_or_one_is_refused() {
        let bytes = [2];
        let mut cursor = Cursor::new(&bytes);
        assert_eq!(decode(&mut cursor), Err(ErrorKind::UnknownEnumValue));
        assert_eq!(cursor.pos, 0);
    }
}
