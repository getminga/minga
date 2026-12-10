//! `gui_file_tree` (0x93, framing `len32`).
//!
//! The file tree, payload v4 (docs/GUI_PROTOCOL.md, 0x93): `version(u8, 4) + tree_flags(u8) + tree_state(u8) + generation(u32) + selected_id(string16) + root(string16) + tree_width(u16) + row_count(u16) + error_reason(string16)`, the rows, then an optional `empty_list` and an optional `close_hint` (`empty_list_action`) that run to the end of the payload. The BEAM sends only v4, so any other version is refused.
//!
//! Its `command_fields` entry is marked `prefix = true` and names the first three fields `visible`, `flags` and `status`; `generated::decode::decode_gui_file_tree_prefix` reads them, and the first is the payload version.

use crate::codec::{Cursor, ErrorKind};
use crate::generated::decode::{
    decode_empty_list, decode_empty_list_action, decode_gui_file_tree_prefix,
};
use crate::generated::messages::{EmptyList, EmptyListAction};

/// The only payload version the BEAM writes.
pub const VERSION: u8 = 4;

/// One decoded `gui_file_tree` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiFileTree {
    /// Bit 0 visible, bit 1 focused, bit 4 empty, bit 5 frontend-local navigation eligible.
    pub tree_flags: u8,
    pub tree_state: TreeState,
    pub generation: u32,
    pub selected_id: Vec<u8>,
    pub root: Vec<u8>,
    pub tree_width: u16,
    /// A short reason when `tree_state` is 4, empty otherwise.
    pub error_reason: Vec<u8>,
    pub rows: Vec<FileTreeRow>,
    /// What an empty folder offers, present only when the payload carries it.
    pub empty_list: Option<EmptyList>,
    /// The close action drawn outside the rows, present only after an `empty_list`.
    pub close_hint: Option<EmptyListAction>,
}

/// One tree row.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct FileTreeRow {
    pub path_hash: u32,
    /// Bit 0 dir, 1 expanded, 2 selected, 3 focused, 4 active, 5 dirty, 6 editing, 7 last child.
    pub row_flags: u16,
    pub depth: u8,
    pub git_status: GitStatus,
    pub diagnostic_error_count: u16,
    pub diagnostic_warning_count: u16,
    pub diagnostic_info_count: u16,
    pub diagnostic_hint_count: u16,
    /// One byte per ancestor level, 1 where a guide line continues.
    pub guides: Vec<u8>,
    pub id: Vec<u8>,
    pub path: Vec<u8>,
    pub rel_path: Vec<u8>,
    pub name: Vec<u8>,
    pub icon: Vec<u8>,
    pub editing_type: EditingType,
    /// Zero when the row is not editing.
    pub editing_token: u32,
    pub editing_text: Vec<u8>,
    pub icon_color: u32,
    /// 0 to 4 cold to warm, 0xFF for none.
    pub heat_level: u8,
}

/// `tree_state`: the only source of truth for what the tree shows.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum TreeState {
    /// 0.
    #[default]
    Hidden,
    /// 1.
    Loading,
    /// 2: a visible, empty folder.
    Empty,
    /// 3.
    Ready,
    /// 4: `error_reason` says why.
    Error,
}

impl TreeState {
    /// The state a wire byte names, or `None` outside the vocabulary.
    pub fn from_wire(byte: u8) -> Option<TreeState> {
        match byte {
            0 => Some(TreeState::Hidden),
            1 => Some(TreeState::Loading),
            2 => Some(TreeState::Empty),
            3 => Some(TreeState::Ready),
            4 => Some(TreeState::Error),
            _ => None,
        }
    }

    /// The byte the wire carries.
    pub fn to_wire(self) -> u8 {
        match self {
            TreeState::Hidden => 0,
            TreeState::Loading => 1,
            TreeState::Empty => 2,
            TreeState::Ready => 3,
            TreeState::Error => 4,
        }
    }
}

/// A row's `git_status`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum GitStatus {
    /// 0.
    #[default]
    None,
    /// 1.
    Modified,
    /// 2.
    Staged,
    /// 3.
    Untracked,
    /// 4.
    Conflict,
    /// 5.
    Renamed,
    /// 6.
    Deleted,
}

impl GitStatus {
    /// The status a wire byte names, or `None` outside the vocabulary.
    pub fn from_wire(byte: u8) -> Option<GitStatus> {
        match byte {
            0 => Some(GitStatus::None),
            1 => Some(GitStatus::Modified),
            2 => Some(GitStatus::Staged),
            3 => Some(GitStatus::Untracked),
            4 => Some(GitStatus::Conflict),
            5 => Some(GitStatus::Renamed),
            6 => Some(GitStatus::Deleted),
            _ => None,
        }
    }

    /// The byte the wire carries.
    pub fn to_wire(self) -> u8 {
        match self {
            GitStatus::None => 0,
            GitStatus::Modified => 1,
            GitStatus::Staged => 2,
            GitStatus::Untracked => 3,
            GitStatus::Conflict => 4,
            GitStatus::Renamed => 5,
            GitStatus::Deleted => 6,
        }
    }
}

/// A row's `editing_type`: which inline edit the row holds, if any.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum EditingType {
    /// 0.
    NewFile,
    /// 1.
    NewFolder,
    /// 2.
    Rename,
    /// 255: the row is not editing.
    #[default]
    None,
}

impl EditingType {
    /// The edit a wire byte names, or `None` outside the vocabulary.
    pub fn from_wire(byte: u8) -> Option<EditingType> {
        match byte {
            0 => Some(EditingType::NewFile),
            1 => Some(EditingType::NewFolder),
            2 => Some(EditingType::Rename),
            255 => Some(EditingType::None),
            _ => None,
        }
    }

    /// The byte the wire carries.
    pub fn to_wire(self) -> u8 {
        match self {
            EditingType::NewFile => 0,
            EditingType::NewFolder => 1,
            EditingType::Rename => 2,
            EditingType::None => 255,
        }
    }
}

/// The fewest bytes a row can take: every fixed field and every length prefix.
const MIN_ROW_BYTES: usize = 4 + 2 + 1 + 1 + 8 + 1 + 2 + 2 + 2 + 2 + 1 + 1 + 4 + 2 + 3 + 1;

/// Decodes the body of one `gui_file_tree` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiFileTree, ErrorKind> {
    let start = cursor.pos;
    let prefix = match decode_gui_file_tree_prefix(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if prefix.visible != VERSION {
        cursor.pos = start;
        return Err(ErrorKind::UnknownEnumValue);
    }
    let tree_state = match TreeState::from_wire(prefix.status) {
        Some(v) => v,
        None => {
            // The state is the third byte of the prefix.
            cursor.pos = start + 2;
            return Err(ErrorKind::UnknownEnumValue);
        }
    };
    let generation = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let selected_id = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let root = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let tree_width = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let row_count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    let error_reason = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let rows = match read_rows(cursor, row_count) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let empty_list = match read_empty_list(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let close_hint = match read_close_hint(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(GuiFileTree {
        tree_flags: prefix.flags,
        tree_state,
        generation,
        selected_id,
        root,
        tree_width,
        error_reason,
        rows,
        empty_list,
        close_hint,
    })
}

/// Reads `row_count` rows, after checking the bytes left could hold them.
fn read_rows(cursor: &mut Cursor<'_>, row_count: usize) -> Result<Vec<FileTreeRow>, ErrorKind> {
    if row_count > cursor.remaining() / MIN_ROW_BYTES {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut rows = Vec::with_capacity(row_count);
    let mut index = 0;
    while index < row_count {
        match decode_row(cursor) {
            Ok(v) => rows.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(rows)
}

/// The optional empty-list section after the rows, `None` when the payload ends first.
fn read_empty_list(cursor: &mut Cursor<'_>) -> Result<Option<EmptyList>, ErrorKind> {
    if cursor.is_at_end() {
        return Ok(None);
    }
    match decode_empty_list(cursor) {
        Ok(v) => Ok(Some(v)),
        Err(e) => Err(e),
    }
}

/// The optional close hint after the empty list, `None` when the payload ends first.
fn read_close_hint(cursor: &mut Cursor<'_>) -> Result<Option<EmptyListAction>, ErrorKind> {
    if cursor.is_at_end() {
        return Ok(None);
    }
    match decode_empty_list_action(cursor) {
        Ok(v) => Ok(Some(v)),
        Err(e) => Err(e),
    }
}

fn decode_row(cursor: &mut Cursor<'_>) -> Result<FileTreeRow, ErrorKind> {
    let path_hash = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let row_flags = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let depth = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let git_status = match cursor.read_u8() {
        Ok(v) => match GitStatus::from_wire(v) {
            Some(s) => s,
            None => {
                cursor.pos -= 1;
                return Err(ErrorKind::UnknownEnumValue);
            }
        },
        Err(e) => return Err(e),
    };
    let diagnostic_error_count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let diagnostic_warning_count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let diagnostic_info_count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let diagnostic_hint_count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    // guide_count(u8) then one byte per guide.
    let guides = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let id = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let path = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let rel_path = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let name = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let icon = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let editing_type = match cursor.read_u8() {
        Ok(v) => match EditingType::from_wire(v) {
            Some(t) => t,
            None => {
                cursor.pos -= 1;
                return Err(ErrorKind::UnknownEnumValue);
            }
        },
        Err(e) => return Err(e),
    };
    let editing_token = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let editing_text = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let icon_color = match cursor.read_u24() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let heat_level = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(FileTreeRow {
        path_hash,
        row_flags,
        depth,
        git_status,
        diagnostic_error_count,
        diagnostic_warning_count,
        diagnostic_info_count,
        diagnostic_hint_count,
        guides,
        id,
        path,
        rel_path,
        name,
        icon,
        editing_type,
        editing_token,
        editing_text,
        icon_color,
        heat_level,
    })
}

/// The decoded command as the golden fixtures key it, with `EmptyList` and `CloseHint` only when the payload carries them. The row count is framing and stays out.
#[cfg(test)]
pub fn golden(value: &GuiFileTree) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::{GoldenValue, golden_empty_list, golden_empty_list_action};
    let int = |v: u64| GoldenValue::Int(v);
    let bytes = |b: &Vec<u8>| GoldenValue::Bytes(b.clone());
    let row = |r: &FileTreeRow| {
        GoldenValue::Map(vec![
            ("PathHash", int(u64::from(r.path_hash))),
            ("RowFlags", int(u64::from(r.row_flags))),
            ("Depth", int(u64::from(r.depth))),
            ("GitStatus", int(u64::from(r.git_status.to_wire()))),
            (
                "DiagnosticErrorCount",
                int(u64::from(r.diagnostic_error_count)),
            ),
            (
                "DiagnosticWarningCount",
                int(u64::from(r.diagnostic_warning_count)),
            ),
            (
                "DiagnosticInfoCount",
                int(u64::from(r.diagnostic_info_count)),
            ),
            (
                "DiagnosticHintCount",
                int(u64::from(r.diagnostic_hint_count)),
            ),
            (
                "Guides",
                GoldenValue::List(r.guides.iter().map(|g| int(u64::from(*g))).collect()),
            ),
            ("ID", bytes(&r.id)),
            ("Path", bytes(&r.path)),
            ("RelPath", bytes(&r.rel_path)),
            ("Name", bytes(&r.name)),
            ("Icon", bytes(&r.icon)),
            ("EditingType", int(u64::from(r.editing_type.to_wire()))),
            ("EditingToken", int(u64::from(r.editing_token))),
            ("EditingText", bytes(&r.editing_text)),
            ("IconColor", int(u64::from(r.icon_color))),
            ("HeatLevel", int(u64::from(r.heat_level))),
        ])
    };
    let mut fields = vec![
        ("Version", int(u64::from(VERSION))),
        ("TreeFlags", int(u64::from(value.tree_flags))),
        ("TreeState", int(u64::from(value.tree_state.to_wire()))),
        ("Generation", int(u64::from(value.generation))),
        ("SelectedID", bytes(&value.selected_id)),
        ("Root", bytes(&value.root)),
        ("TreeWidth", int(u64::from(value.tree_width))),
        ("ErrorReason", bytes(&value.error_reason)),
        (
            "Rows",
            GoldenValue::List(value.rows.iter().map(row).collect()),
        ),
    ];
    if let Some(empty) = &value.empty_list {
        fields.push(("EmptyList", golden_empty_list(empty)));
    }
    if let Some(hint) = &value.close_hint {
        fields.push(("CloseHint", golden_empty_list_action(hint)));
    }
    GoldenValue::Map(fields)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_older_payload_version_is_refused() {
        assert_eq!(
            decode(&mut Cursor::new(&[3, 0, 0])),
            Err(ErrorKind::UnknownEnumValue)
        );
    }

    // v4, ready, generation 1, one row whose every field is zero but `editing_type`, which is 255 (none).
    fn one_row() -> Vec<u8> {
        let mut bytes = vec![4, 1, 3, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0];
        let mut row = vec![0; 37];
        row[26] = 255;
        bytes.extend(row);
        bytes
    }

    #[test]
    fn closed_vocabularies_refuse_other_bytes_where_they_are() {
        assert!(decode(&mut Cursor::new(&one_row())).is_ok());
        // tree_state 5, git_status 7, editing_type 3.
        for (at, byte) in [(2, 5), (17 + 7, 7), (17 + 26, 3)] {
            let mut bytes = one_row();
            bytes[at] = byte;
            let mut cursor = Cursor::new(&bytes);
            assert_eq!(decode(&mut cursor), Err(ErrorKind::UnknownEnumValue));
            assert_eq!(cursor.pos, at);
        }
    }

    #[test]
    fn a_row_count_past_the_payload_is_refused_before_reading_rows() {
        // v4, flags, ready, generation, empty selected and root, width, 2 rows, empty reason, then 10 bytes.
        let mut bytes = vec![4, 1, 3, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0];
        bytes.extend_from_slice(&[0; 10]);
        assert_eq!(
            decode(&mut Cursor::new(&bytes)),
            Err(ErrorKind::CountExceedsWindow)
        );
    }
}
