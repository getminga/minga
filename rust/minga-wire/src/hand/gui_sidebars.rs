//! `gui_sidebars` (0x9F, framing `len32`).
//!
//! Sidebar identity and placement: `version(u8, 1) + sidebar_count(u16) + active_id(string16)`, then each sidebar's `id`, `display_name`, `semantic_kind` and `icon` (string16 each), `order(u16)`, `flags(u8: bit 0 visible, bit 1 focused)`, `preferred_width(u16)` and `badge_count(u16, 0xFFFF for none)` (docs/GUI_PROTOCOL.md, 0x9F).
//!
//! Its `command_fields` entry is marked `prefix = true` and names the first two fields `visible` and `sidebar_count`; `generated::decode::decode_gui_sidebars_prefix` reads them, and the first is the payload version, so an unsupported version is refused here.

use crate::codec::{Cursor, ErrorKind};
use crate::generated::decode::decode_gui_sidebars_prefix;

/// The only payload version the BEAM writes.
pub const VERSION: u8 = 1;

/// One decoded `gui_sidebars` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiSidebars {
    /// The active sidebar's id, empty for none.
    pub active_id: Vec<u8>,
    /// The sidebars in the order the BEAM sent them.
    pub sidebars: Vec<Sidebar>,
}

/// One sidebar the BEAM hosts.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Sidebar {
    pub id: Vec<u8>,
    pub display_name: Vec<u8>,
    /// Picks the frontend's compiled-in adapter; an unknown kind is not an error.
    pub semantic_kind: Vec<u8>,
    pub icon: Vec<u8>,
    pub order: u16,
    /// Bit 0 visible, bit 1 focused.
    pub flags: u8,
    pub preferred_width: u16,
    /// 0xFFFF means no badge.
    pub badge_count: u16,
}

/// Decodes the body of one `gui_sidebars` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiSidebars, ErrorKind> {
    let start = cursor.pos;
    let prefix = match decode_gui_sidebars_prefix(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if prefix.visible != VERSION {
        cursor.pos = start;
        return Err(ErrorKind::UnknownEnumValue);
    }
    let active_id = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let count = prefix.sidebar_count as usize;
    // A sidebar is at least four string16 lengths + order(2) + flags(1) + preferred_width(2) + badge_count(2).
    if count > cursor.remaining() / 15 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut sidebars = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match decode_sidebar(cursor) {
            Ok(v) => sidebars.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(GuiSidebars {
        active_id,
        sidebars,
    })
}

fn decode_sidebar(cursor: &mut Cursor<'_>) -> Result<Sidebar, ErrorKind> {
    let id = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let display_name = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let semantic_kind = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let icon = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let order = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let flags = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let preferred_width = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let badge_count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(Sidebar {
        id,
        display_name,
        semantic_kind,
        icon,
        order,
        flags,
        preferred_width,
        badge_count,
    })
}

/// The decoded command as the golden fixtures key it. The sidebar count is framing and stays out.
#[cfg(test)]
pub fn golden(value: &GuiSidebars) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    let sidebar = |s: &Sidebar| {
        GoldenValue::Map(vec![
            ("ID", GoldenValue::Bytes(s.id.clone())),
            ("DisplayName", GoldenValue::Bytes(s.display_name.clone())),
            ("SemanticKind", GoldenValue::Bytes(s.semantic_kind.clone())),
            ("Icon", GoldenValue::Bytes(s.icon.clone())),
            ("Order", GoldenValue::Int(u64::from(s.order))),
            ("Flags", GoldenValue::Int(u64::from(s.flags))),
            (
                "PreferredWidth",
                GoldenValue::Int(u64::from(s.preferred_width)),
            ),
            ("BadgeCount", GoldenValue::Int(u64::from(s.badge_count))),
        ])
    };
    GoldenValue::Map(vec![
        ("Version", GoldenValue::Int(u64::from(VERSION))),
        ("ActiveID", GoldenValue::Bytes(value.active_id.clone())),
        (
            "Sidebars",
            GoldenValue::List(value.sidebars.iter().map(sidebar).collect()),
        ),
    ])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_unsupported_version_is_refused() {
        assert_eq!(
            decode(&mut Cursor::new(&[2, 0, 0, 0, 0])),
            Err(ErrorKind::UnknownEnumValue)
        );
    }

    #[test]
    fn a_sidebar_count_past_the_payload_is_refused() {
        assert_eq!(
            decode(&mut Cursor::new(&[1, 0xFF, 0xFF, 0, 0, 1, 2, 3])),
            Err(ErrorKind::CountExceedsWindow)
        );
    }
}
