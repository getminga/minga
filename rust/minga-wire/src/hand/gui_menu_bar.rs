//! `gui_menu_bar` (0xAD, framing `len16`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// The `gui_menu_bar` item kind vocabulary, sent as a u8.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MenuItemKind {
    /// A command a click runs.
    Command,
    /// A group, whose contents become a submenu below the top level.
    Group,
}

impl MenuItemKind {
    /// The value for a wire byte, or `None` for a byte the vocabulary does not have.
    pub fn from_wire(raw: u8) -> Option<MenuItemKind> {
        match raw {
            0 => Some(MenuItemKind::Command),
            1 => Some(MenuItemKind::Group),
            _ => None,
        }
    }

    /// The value's wire byte.
    pub fn to_wire(self) -> u8 {
        match self {
            MenuItemKind::Command => 0,
            MenuItemKind::Group => 1,
        }
    }
}

/// One group or command of the leader keymap.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MenuBarItem {
    /// The key sequence after `SPC`, as sent; its key count is the item's depth.
    pub path: Vec<u8>,
    /// The label, as sent.
    pub label: Vec<u8>,
    /// The which-key section, as sent; a change of section starts a new menu section.
    pub section: Vec<u8>,
    pub kind: MenuItemKind,
    /// The command a click runs, as sent; empty for a group and for a command that takes arguments.
    pub command: Vec<u8>,
    /// The platform shortcut shown in the menu, as sent, or empty.
    pub platform_key: Vec<u8>,
}

/// One decoded `gui_menu_bar` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GuiMenuBar {
    /// The items in which-key order, a group before its contents.
    pub items: Vec<MenuBarItem>,
}

/// The fewest bytes one item takes: three empty `string16`s, the kind, an empty `string16` and an empty `string8`.
const MIN_ITEM_BYTES: usize = 10;

/// Decodes the body of one `gui_menu_bar` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiMenuBar, ErrorKind> {
    let count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if count * MIN_ITEM_BYTES > cursor.remaining() {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut items: Vec<MenuBarItem> = Vec::new();
    let mut index = 0;
    while index < count {
        match decode_item(cursor) {
            Ok(v) => items.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(GuiMenuBar { items })
}

fn decode_item(cursor: &mut Cursor<'_>) -> Result<MenuBarItem, ErrorKind> {
    let path = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let section = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let kind = match cursor.read_u8() {
        Ok(raw) => match MenuItemKind::from_wire(raw) {
            Some(v) => v,
            None => return Err(ErrorKind::UnknownEnumValue),
        },
        Err(e) => return Err(e),
    };
    let command = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let platform_key = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(MenuBarItem {
        path,
        label,
        section,
        kind,
        command,
        platform_key,
    })
}

#[cfg(test)]
impl GuiMenuBar {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        let mut items = Vec::new();
        let mut index = 0;
        while index < self.items.len() {
            let item = &self.items[index];
            items.push(GoldenValue::Map(vec![
                ("Path", GoldenValue::Bytes(item.path.clone())),
                ("Label", GoldenValue::Bytes(item.label.clone())),
                ("Section", GoldenValue::Bytes(item.section.clone())),
                ("Kind", GoldenValue::Int(u64::from(item.kind.to_wire()))),
                ("Command", GoldenValue::Bytes(item.command.clone())),
                ("PlatformKey", GoldenValue::Bytes(item.platform_key.clone())),
            ]));
            index += 1;
        }
        GoldenValue::Map(vec![("Items", GoldenValue::List(items))])
    }
}
