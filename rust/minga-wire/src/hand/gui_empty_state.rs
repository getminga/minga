//! `gui_empty_state` (0xA5, framing `len16`).
//!
//! The project home (docs/GUI_PROTOCOL.md, 0xA5). `version` is a tag: 0 is hidden and ends the payload, 2 is visible and carries the header strings, the focused id and the sections. Version 1 was the retired launchpad, so it and any other version are refused, and the command decodes to `GuiEmptyState::Hidden` or `GuiEmptyState::Visible`.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_empty_state` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum GuiEmptyState {
    /// Version 0: nothing follows.
    #[default]
    Hidden,
    /// Version 2: the home the window shows.
    Visible(EmptyStateHome),
}

/// The payload of a visible `gui_empty_state`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct EmptyStateHome {
    /// The project or folder name, "Minga" outside a project.
    pub title: Vec<u8>,
    /// The home-relative root, empty outside a project.
    pub path: Vec<u8>,
    /// The branch and change count, or why there is no project.
    pub status: Vec<u8>,
    /// An optional muted second line.
    pub note: Vec<u8>,
    /// The focused item's id, empty for no focus.
    pub focused_id: Vec<u8>,
    pub sections: Vec<EmptyStateSection>,
}

/// One section of the home.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct EmptyStateSection {
    pub section_id: SectionId,
    pub title: Vec<u8>,
    /// The muted line shown when the section has no rows.
    pub empty: Vec<u8>,
    pub items: Vec<EmptyStateItem>,
}

/// A section's `section_id`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum SectionId {
    /// 1.
    #[default]
    RecentFiles,
    /// 4.
    RecentProjects,
    /// 5: Minga's tasks.
    Tasks,
    /// 6.
    NextActions,
}

impl SectionId {
    /// The value a wire byte names, or `None` outside the vocabulary.
    pub fn from_wire(byte: u8) -> Option<SectionId> {
        match byte {
            1 => Some(SectionId::RecentFiles),
            4 => Some(SectionId::RecentProjects),
            5 => Some(SectionId::Tasks),
            6 => Some(SectionId::NextActions),
            _ => None,
        }
    }

    /// The byte the wire carries.
    pub fn to_wire(self) -> u8 {
        match self {
            SectionId::RecentFiles => 1,
            SectionId::RecentProjects => 4,
            SectionId::Tasks => 5,
            SectionId::NextActions => 6,
        }
    }
}

/// An item's `kind`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ItemKind {
    /// 1.
    #[default]
    RecentFile,
    /// 2.
    Action,
    /// 4.
    Project,
    /// 5.
    Task,
}

impl ItemKind {
    /// The value a wire byte names, or `None` outside the vocabulary.
    pub fn from_wire(byte: u8) -> Option<ItemKind> {
        match byte {
            1 => Some(ItemKind::RecentFile),
            2 => Some(ItemKind::Action),
            4 => Some(ItemKind::Project),
            5 => Some(ItemKind::Task),
            _ => None,
        }
    }

    /// The byte the wire carries.
    pub fn to_wire(self) -> u8 {
        match self {
            ItemKind::RecentFile => 1,
            ItemKind::Action => 2,
            ItemKind::Project => 4,
            ItemKind::Task => 5,
        }
    }
}

/// One row of a section.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct EmptyStateItem {
    pub kind: ItemKind,
    pub id: Vec<u8>,
    pub label: Vec<u8>,
    pub detail: Vec<u8>,
    pub meta: Vec<u8>,
    /// The number key that opens the row, empty for none.
    pub jump_key: Vec<u8>,
    /// The leader sequence an action runs.
    pub chord: Vec<u8>,
    pub icon: Vec<u8>,
    /// 0xRRGGBB, 0 for the theme default.
    pub icon_color: u32,
    /// The design-token state name of a task row, empty otherwise.
    pub state: Vec<u8>,
}

/// Decodes the body of one `gui_empty_state` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiEmptyState, ErrorKind> {
    let version = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match version {
        0 => Ok(GuiEmptyState::Hidden),
        2 => match decode_home(cursor) {
            Ok(home) => Ok(GuiEmptyState::Visible(home)),
            Err(e) => Err(e),
        },
        _ => {
            cursor.pos -= 1;
            Err(ErrorKind::UnknownEnumValue)
        }
    }
}

fn decode_home(cursor: &mut Cursor<'_>) -> Result<EmptyStateHome, ErrorKind> {
    let title = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let path = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let status = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let note = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let focused_id = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A section is at least section_id(1) + title_len(1) + empty_len(2) + item_count(1).
    if count > cursor.remaining() / 5 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut sections = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match decode_section(cursor) {
            Ok(v) => sections.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(EmptyStateHome {
        title,
        path,
        status,
        note,
        focused_id,
        sections,
    })
}

fn decode_section(cursor: &mut Cursor<'_>) -> Result<EmptyStateSection, ErrorKind> {
    let section_id = match cursor.read_u8() {
        Ok(v) => match SectionId::from_wire(v) {
            Some(value) => value,
            None => {
                cursor.pos -= 1;
                return Err(ErrorKind::UnknownEnumValue);
            }
        },
        Err(e) => return Err(e),
    };
    let title = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let empty = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // An item is at least kind(1), five string8 lengths, three string16 lengths and icon_color(4): 16 bytes.
    if count > cursor.remaining() / 16 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut items = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match decode_item(cursor) {
            Ok(v) => items.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(EmptyStateSection {
        section_id,
        title,
        empty,
        items,
    })
}

fn decode_item(cursor: &mut Cursor<'_>) -> Result<EmptyStateItem, ErrorKind> {
    let kind = match cursor.read_u8() {
        Ok(v) => match ItemKind::from_wire(v) {
            Some(value) => value,
            None => {
                cursor.pos -= 1;
                return Err(ErrorKind::UnknownEnumValue);
            }
        },
        Err(e) => return Err(e),
    };
    let id = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let detail = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let meta = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let jump_key = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let chord = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let icon = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let icon_color = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let state = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(EmptyStateItem {
        kind,
        id,
        label,
        detail,
        meta,
        jump_key,
        chord,
        icon,
        icon_color,
        state,
    })
}

/// The decoded command as the golden fixtures key it: `Version`, then the home's fields only when visible.
#[cfg(test)]
pub fn golden(value: &GuiEmptyState) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    let home = match value {
        GuiEmptyState::Hidden => return GoldenValue::Map(vec![("Version", GoldenValue::Int(0))]),
        GuiEmptyState::Visible(home) => home,
    };
    let bytes = |b: &Vec<u8>| GoldenValue::Bytes(b.clone());
    let item = |i: &EmptyStateItem| {
        GoldenValue::Map(vec![
            ("Kind", GoldenValue::Int(u64::from(i.kind.to_wire()))),
            ("ID", bytes(&i.id)),
            ("Label", bytes(&i.label)),
            ("Detail", bytes(&i.detail)),
            ("Meta", bytes(&i.meta)),
            ("JumpKey", bytes(&i.jump_key)),
            ("Chord", bytes(&i.chord)),
            ("Icon", bytes(&i.icon)),
            ("IconColor", GoldenValue::Int(u64::from(i.icon_color))),
            ("State", bytes(&i.state)),
        ])
    };
    let section = |s: &EmptyStateSection| {
        GoldenValue::Map(vec![
            (
                "SectionID",
                GoldenValue::Int(u64::from(s.section_id.to_wire())),
            ),
            ("Title", bytes(&s.title)),
            ("Empty", bytes(&s.empty)),
            (
                "Items",
                GoldenValue::List(s.items.iter().map(item).collect()),
            ),
        ])
    };
    GoldenValue::Map(vec![
        ("Version", GoldenValue::Int(2)),
        ("Title", bytes(&home.title)),
        ("Path", bytes(&home.path)),
        ("Status", bytes(&home.status)),
        ("Note", bytes(&home.note)),
        ("FocusedID", bytes(&home.focused_id)),
        (
            "Sections",
            GoldenValue::List(home.sections.iter().map(section).collect()),
        ),
    ])
}

#[cfg(test)]
mod tests {
    use super::*;

    // Visible, empty header strings, no focus, one section (id 1, empty title and line) holding one item of kind 1 whose strings are empty.
    fn one_item() -> Vec<u8> {
        let mut bytes = vec![2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 1, 1];
        bytes.extend_from_slice(&[0; 15]);
        bytes
    }

    #[test]
    fn section_ids_and_item_kinds_outside_their_vocabularies_are_refused_where_they_are() {
        assert!(decode(&mut Cursor::new(&one_item())).is_ok());
        // Section id 2 and item kind 3, which no section or item has.
        for (at, byte) in [(11, 2), (16, 3)] {
            let mut bytes = one_item();
            bytes[at] = byte;
            let mut cursor = Cursor::new(&bytes);
            assert_eq!(decode(&mut cursor), Err(ErrorKind::UnknownEnumValue));
            assert_eq!(cursor.pos, at);
        }
    }

    #[test]
    fn the_retired_launchpad_version_is_refused() {
        let bytes = [1];
        let mut cursor = Cursor::new(&bytes);
        assert_eq!(decode(&mut cursor), Err(ErrorKind::UnknownEnumValue));
        assert_eq!(cursor.pos, 0);
    }
}
