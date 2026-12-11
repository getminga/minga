//! `gui_which_key` (0x72, framing `custom`).
//!
//! The which-key panel (docs/GUI_PROTOCOL.md, 0x72): `visible(u8)`, and when it is 1, `path(string16)`, `crumb_count(u8)` crumbs of `key(string8) + label(string16) + path(string16)`, the open group's `count(string16) + count_tone(u8)`, `hint_count(u8)` hints of `key(string8) + label(string16)`, and `entry_count(u16)` entries of `kind(u8) + key(string8) + codepoint(u32) + modifiers(u8) + label(string16) + section(string16) + count(string16) + count_tone(u8) + platform_key(string8)`. `visible` is a tag, so the command decodes to `GuiWhichKey::Hidden` or `GuiWhichKey::Visible`.
//!
//! Its `command_fields` entry is marked `prefix = true` and describes `visible`, which `generated::decode::decode_gui_which_key_prefix` reads.

use crate::codec::{Cursor, ErrorKind};
use crate::generated::decode::decode_gui_which_key_prefix;
use crate::hand::skip;

/// One decoded `gui_which_key` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum GuiWhichKey {
    /// `visible` 0: nothing follows.
    #[default]
    Hidden,
    /// `visible` 1: the open panel.
    Visible(WhichKeyPanel),
}

/// The open which-key panel. Every string is final display text, as UTF-8 bytes.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct WhichKeyPanel {
    /// The formatted prefix (`SPC a`), which is also the panel's identity.
    pub path: Vec<u8>,
    pub crumbs: Vec<Crumb>,
    /// The open group's live count, empty for none.
    pub count: Vec<u8>,
    /// 0 muted, 1 needs you, 2 error. The protocol tells a frontend to read any other byte as muted, so it is kept as sent.
    pub count_tone: u8,
    pub hints: Vec<Hint>,
    /// In display order; consecutive entries with the same `section` form one section.
    pub entries: Vec<Entry>,
}

/// One breadcrumb: the key, the group label it opened (empty for `SPC`) and the path a click returns to.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Crumb {
    pub key: Vec<u8>,
    pub label: Vec<u8>,
    pub path: Vec<u8>,
}

/// One of the panel's own keys, such as `esc close`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Hint {
    pub key: Vec<u8>,
    pub label: Vec<u8>,
}

/// Whether an entry runs a command or opens a group of more keys.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum EntryKind {
    /// Wire value 0.
    #[default]
    Command,
    /// Wire value 1.
    Group,
}

impl EntryKind {
    /// The kind a wire byte names, or `None` for a byte the protocol does not define.
    pub fn from_wire(byte: u8) -> Option<EntryKind> {
        match byte {
            0 => Some(EntryKind::Command),
            1 => Some(EntryKind::Group),
            _ => None,
        }
    }

    /// The wire byte for this kind.
    pub fn to_wire(self) -> u8 {
        match self {
            EntryKind::Command => 0,
            EntryKind::Group => 1,
        }
    }
}

/// One row of the panel.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Entry {
    pub kind: EntryKind,
    pub key: Vec<u8>,
    /// The raw key the row stands for, in the `key_press` encoding.
    pub codepoint: u32,
    pub modifiers: u8,
    pub label: Vec<u8>,
    /// The section heading, empty for none.
    pub section: Vec<u8>,
    /// The entry's live count, empty for none.
    pub count: Vec<u8>,
    /// As `WhichKeyPanel::count_tone`.
    pub count_tone: u8,
    /// The macOS ⌘ equivalent, empty for none.
    pub platform_key: Vec<u8>,
}

/// Decodes the body of one `gui_which_key` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiWhichKey, ErrorKind> {
    let start = cursor.pos;
    let prefix = match decode_gui_which_key_prefix(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match prefix.visible {
        0 => return Ok(GuiWhichKey::Hidden),
        1 => {}
        _ => {
            cursor.pos = start;
            return Err(ErrorKind::UnknownEnumValue);
        }
    }
    match decode_panel(cursor) {
        Ok(panel) => Ok(GuiWhichKey::Visible(panel)),
        Err(e) => Err(e),
    }
}

fn decode_panel(cursor: &mut Cursor<'_>) -> Result<WhichKeyPanel, ErrorKind> {
    let path = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let crumbs = match read_crumbs(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let count = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let count_tone = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let hints = match read_hints(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let entries = match read_entries(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(WhichKeyPanel {
        path,
        crumbs,
        count,
        count_tone,
        hints,
        entries,
    })
}

fn read_crumbs(cursor: &mut Cursor<'_>) -> Result<Vec<Crumb>, ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A crumb is at least key_len(1) + label_len(2) + path_len(2).
    if count > cursor.remaining() / 5 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut crumbs = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match read_crumb(cursor) {
            Ok(v) => crumbs.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(crumbs)
}

fn read_crumb(cursor: &mut Cursor<'_>) -> Result<Crumb, ErrorKind> {
    let key = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let path = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(Crumb { key, label, path })
}

fn read_hints(cursor: &mut Cursor<'_>) -> Result<Vec<Hint>, ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A hint is at least key_len(1) + label_len(2).
    if count > cursor.remaining() / 3 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut hints = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match read_hint(cursor) {
            Ok(v) => hints.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(hints)
}

fn read_hint(cursor: &mut Cursor<'_>) -> Result<Hint, ErrorKind> {
    let key = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(Hint { key, label })
}

fn read_entries(cursor: &mut Cursor<'_>) -> Result<Vec<Entry>, ErrorKind> {
    let count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // An entry is at least kind(1) + key_len(1) + codepoint(4) + modifiers(1) + three string16 lengths(6) + count_tone(1) + platform_key_len(1).
    if count > cursor.remaining() / 15 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut entries = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match read_entry(cursor) {
            Ok(v) => entries.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(entries)
}

fn read_kind(cursor: &mut Cursor<'_>) -> Result<EntryKind, ErrorKind> {
    let start = cursor.pos;
    let byte = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match EntryKind::from_wire(byte) {
        Some(kind) => Ok(kind),
        None => {
            cursor.pos = start;
            Err(ErrorKind::UnknownEnumValue)
        }
    }
}

fn read_entry(cursor: &mut Cursor<'_>) -> Result<Entry, ErrorKind> {
    let kind = match read_kind(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let key = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let codepoint = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let modifiers = match cursor.read_u8() {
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
    let count = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let count_tone = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let platform_key = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(Entry {
        kind,
        key,
        codepoint,
        modifiers,
        label,
        section,
        count,
        count_tone,
        platform_key,
    })
}

/// Moves `cursor` from just after the opcode to the end of one `gui_which_key` command, so a packet can be split without decoding it.
pub fn size(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    let visible = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if visible == 0 {
        return Ok(());
    }
    match skip::string16(cursor) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    match skip_crumbs(cursor) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    // The open group's count and its tone.
    match skip::string16(cursor) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    match cursor.skip(1) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    match skip_hints(cursor) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    skip_entries(cursor)
}

fn skip_crumbs(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let mut index = 0;
    while index < count {
        match skip_crumb(cursor) {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(())
}

fn skip_crumb(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    match skip::string8(cursor) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    match skip::string16(cursor) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    skip::string16(cursor)
}

fn skip_hints(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let mut index = 0;
    while index < count {
        match skip_hint(cursor) {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(())
}

fn skip_hint(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    match skip::string8(cursor) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    skip::string16(cursor)
}

fn skip_entries(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    let count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let mut index = 0;
    while index < count {
        match skip_entry(cursor) {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(())
}

fn skip_entry(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    // kind(1), then the key.
    match cursor.skip(1) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    match skip::string8(cursor) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    // codepoint(4) + modifiers(1).
    match cursor.skip(5) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    // label, section and count.
    match skip::string16(cursor) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    match skip::string16(cursor) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    match skip::string16(cursor) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    // count_tone(1), then the platform key.
    match cursor.skip(1) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    skip::string8(cursor)
}

/// The decoded command as the golden fixtures key it: `Visible`, then the panel only when visible.
#[cfg(test)]
pub fn golden(value: &GuiWhichKey) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    let panel = match value {
        GuiWhichKey::Hidden => return GoldenValue::Map(vec![("Visible", GoldenValue::Int(0))]),
        GuiWhichKey::Visible(panel) => panel,
    };
    let crumb = |c: &Crumb| {
        GoldenValue::Map(vec![
            ("Key", GoldenValue::Bytes(c.key.clone())),
            ("Label", GoldenValue::Bytes(c.label.clone())),
            ("Path", GoldenValue::Bytes(c.path.clone())),
        ])
    };
    let hint = |h: &Hint| {
        GoldenValue::Map(vec![
            ("Key", GoldenValue::Bytes(h.key.clone())),
            ("Label", GoldenValue::Bytes(h.label.clone())),
        ])
    };
    let entry = |e: &Entry| {
        GoldenValue::Map(vec![
            ("Kind", GoldenValue::Int(u64::from(e.kind.to_wire()))),
            ("Key", GoldenValue::Bytes(e.key.clone())),
            ("Codepoint", GoldenValue::Int(u64::from(e.codepoint))),
            ("Modifiers", GoldenValue::Int(u64::from(e.modifiers))),
            ("Label", GoldenValue::Bytes(e.label.clone())),
            ("Section", GoldenValue::Bytes(e.section.clone())),
            ("Count", GoldenValue::Bytes(e.count.clone())),
            ("CountTone", GoldenValue::Int(u64::from(e.count_tone))),
            ("PlatformKey", GoldenValue::Bytes(e.platform_key.clone())),
        ])
    };
    GoldenValue::Map(vec![
        ("Visible", GoldenValue::Int(1)),
        ("Path", GoldenValue::Bytes(panel.path.clone())),
        (
            "Crumbs",
            GoldenValue::List(panel.crumbs.iter().map(crumb).collect()),
        ),
        ("Count", GoldenValue::Bytes(panel.count.clone())),
        ("CountTone", GoldenValue::Int(u64::from(panel.count_tone))),
        (
            "Hints",
            GoldenValue::List(panel.hints.iter().map(hint).collect()),
        ),
        (
            "Entries",
            GoldenValue::List(panel.entries.iter().map(entry).collect()),
        ),
    ])
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A visible panel with path `SPC`, no crumbs, no count, no hints and one group entry `a`, then the next command's opcode.
    fn one_entry() -> Vec<u8> {
        let mut b = vec![1, 0, 3, b'S', b'P', b'C', 0, 0, 0, 0, 0, 0, 1];
        b.extend_from_slice(&[1, 1, b'a', 0, 0, 0, 0x61, 0]);
        b.extend_from_slice(&[0, 0, 0, 0, 0, 0, 0, 0]);
        b.push(0x72);
        b
    }

    #[test]
    fn decode_stops_where_size_does() {
        let bytes = one_entry();
        let mut decoded = Cursor::new(&bytes);
        let value = decode(&mut decoded).expect("decodes");
        let mut sized = Cursor::new(&bytes);
        assert_eq!(size(&mut sized), Ok(()));
        assert_eq!(decoded.pos, sized.pos);
        assert_eq!(decoded.pos, bytes.len() - 1);
        let GuiWhichKey::Visible(panel) = value else {
            panic!("visible");
        };
        assert_eq!(panel.path, b"SPC");
        assert_eq!(panel.entries.len(), 1);
        assert_eq!(panel.entries[0].kind, EntryKind::Group);
        assert_eq!(panel.entries[0].codepoint, 0x61);
    }

    #[test]
    fn a_hidden_panel_is_one_byte() {
        let mut cursor = Cursor::new(&[0, 0x72]);
        assert_eq!(decode(&mut cursor), Ok(GuiWhichKey::Hidden));
        assert_eq!(cursor.pos, 1);
    }

    #[test]
    fn a_visible_byte_or_entry_kind_outside_the_vocabulary_is_refused() {
        assert_eq!(
            decode(&mut Cursor::new(&[2])),
            Err(ErrorKind::UnknownEnumValue)
        );
        let mut bytes = one_entry();
        // The entry's kind byte.
        bytes[13] = 2;
        let mut cursor = Cursor::new(&bytes);
        assert_eq!(decode(&mut cursor), Err(ErrorKind::UnknownEnumValue));
        assert_eq!(cursor.pos, 13);
    }

    #[test]
    fn an_entry_count_past_the_bytes_left_is_refused() {
        // Visible, empty path, no crumbs, empty count, tone, no hints, then 0xFFFF entries.
        let bytes = [1, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0, 0];
        assert_eq!(
            decode(&mut Cursor::new(&bytes)),
            Err(ErrorKind::CountExceedsWindow)
        );
    }
}
