//! `gui_edit_timeline` (0x9B, framing `len16`).
//!
//! The agent's changed-file timeline (docs/GUI_PROTOCOL.md, 0x9B): `visible(u8) + viewing_index(u16)`, `entry_count(u8)` entries of `index(u8) + tool_name(string8) + timestamp_delta(u32)`, `file_count(u8)` files of `path(string16) + entry_count(u8) + lines_added(u32) + lines_removed(u32) + review_status(u8)`, and, only when `visible` is 1, `generation(u32)` and one `entry_id(string16)` per entry, in the same order. A hidden timeline keeps its entries and files and omits the identity trailer, so `visible` decodes to `TimelineVisibility`.
//!
//! Prefix fields and entry/file lists are read directly here so the decoder does not depend on generated prefix decoders.

use crate::codec::{Cursor, ErrorKind};

/// One entry in the edit timeline.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct EditTimelineEntry {
    pub index: u8,
    pub tool_name: Vec<u8>,
    pub timestamp_delta: u32,
}

/// One file summarized in the edit timeline.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct EditTimelineFile {
    pub path: Vec<u8>,
    pub entry_count: u8,
    pub lines_added: u32,
    pub lines_removed: u32,
    pub review_status: u8,
}

/// One decoded `gui_edit_timeline` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiEditTimeline {
    /// The entry being viewed; 0xFFFF means live at the latest state.
    pub viewing_index: u16,
    pub entries: Vec<EditTimelineEntry>,
    pub files: Vec<EditTimelineFile>,
    pub visibility: TimelineVisibility,
}

/// Whether the timeline shows, and when it does, the identity an activation echoes.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum TimelineVisibility {
    /// `visible` 0: no trailer follows the files.
    #[default]
    Hidden,
    /// `visible` 1.
    Visible {
        /// The timeline owner's generation, which advances when entries change or the timeline resets.
        generation: u32,
        /// One opaque id per entry, in the same order as `entries`.
        entry_ids: Vec<Vec<u8>>,
    },
}

/// Decodes the body of one `gui_edit_timeline` command. `cursor` starts after the opcode and its length, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiEditTimeline, ErrorKind> {
    let start = cursor.pos;
    let visible = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let viewing_index = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let entries = match read_entries(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let files = match read_files(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if visible > 1 {
        cursor.pos = start;
        return Err(ErrorKind::UnknownEnumValue);
    }
    let visibility = match read_visibility(cursor, visible == 1, entries.len()) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(GuiEditTimeline {
        viewing_index,
        entries,
        files,
        visibility,
    })
}

fn read_entries(cursor: &mut Cursor<'_>) -> Result<Vec<EditTimelineEntry>, ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // An entry is at least index(1) + tool_name len(1) + timestamp_delta(4).
    if count > cursor.remaining() / 6 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut entries = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match decode_entry(cursor) {
            Ok(v) => entries.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(entries)
}

fn decode_entry(cursor: &mut Cursor<'_>) -> Result<EditTimelineEntry, ErrorKind> {
    let index = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let tool_name = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let timestamp_delta = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(EditTimelineEntry {
        index,
        tool_name,
        timestamp_delta,
    })
}

fn read_files(cursor: &mut Cursor<'_>) -> Result<Vec<EditTimelineFile>, ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A file is at least path len(2) + entry_count(1) + lines_added(4) + lines_removed(4) + review_status(1).
    if count > cursor.remaining() / 12 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut files = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match decode_file(cursor) {
            Ok(v) => files.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(files)
}

fn decode_file(cursor: &mut Cursor<'_>) -> Result<EditTimelineFile, ErrorKind> {
    let path = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let entry_count = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let lines_added = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let lines_removed = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let review_status = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(EditTimelineFile {
        path,
        entry_count,
        lines_added,
        lines_removed,
        review_status,
    })
}

fn read_visibility(
    cursor: &mut Cursor<'_>,
    visible: bool,
    entry_count: usize,
) -> Result<TimelineVisibility, ErrorKind> {
    if !visible {
        return Ok(TimelineVisibility::Hidden);
    }
    let generation = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let entry_ids = match read_entry_ids(cursor, entry_count) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(TimelineVisibility::Visible {
        generation,
        entry_ids,
    })
}

fn read_entry_ids(cursor: &mut Cursor<'_>, count: usize) -> Result<Vec<Vec<u8>>, ErrorKind> {
    // An id is at least its length(2).
    if count > cursor.remaining() / 2 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut ids = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match cursor.read_string16() {
            Ok(v) => ids.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(ids)
}

/// The decoded command as the golden fixtures key it: `Generation` and `EntryIds` appear only when visible. The counts are framing and stay out.
#[cfg(test)]
pub fn golden(value: &GuiEditTimeline) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    let entry = |e: &EditTimelineEntry| {
        GoldenValue::Map(vec![
            ("Index", GoldenValue::Int(u64::from(e.index))),
            ("ToolName", GoldenValue::Bytes(e.tool_name.clone())),
            (
                "TimestampDelta",
                GoldenValue::Int(u64::from(e.timestamp_delta)),
            ),
        ])
    };
    let file = |f: &EditTimelineFile| {
        GoldenValue::Map(vec![
            ("Path", GoldenValue::Bytes(f.path.clone())),
            ("EntryCount", GoldenValue::Int(u64::from(f.entry_count))),
            ("LinesAdded", GoldenValue::Int(u64::from(f.lines_added))),
            ("LinesRemoved", GoldenValue::Int(u64::from(f.lines_removed))),
            ("ReviewStatus", GoldenValue::Int(u64::from(f.review_status))),
        ])
    };
    let mut fields = vec![
        (
            "Visible",
            GoldenValue::Int(match value.visibility {
                TimelineVisibility::Hidden => 0,
                TimelineVisibility::Visible { .. } => 1,
            }),
        ),
        (
            "ViewingIndex",
            GoldenValue::Int(u64::from(value.viewing_index)),
        ),
        (
            "Entries",
            GoldenValue::List(value.entries.iter().map(entry).collect()),
        ),
        (
            "Files",
            GoldenValue::List(value.files.iter().map(file).collect()),
        ),
    ];
    if let TimelineVisibility::Visible {
        generation,
        entry_ids,
    } = &value.visibility
    {
        fields.push(("Generation", GoldenValue::Int(u64::from(*generation))));
        fields.push((
            "EntryIds",
            GoldenValue::List(
                entry_ids
                    .iter()
                    .map(|id| GoldenValue::Bytes(id.clone()))
                    .collect(),
            ),
        ));
    }
    GoldenValue::Map(fields)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// visible, live, one entry `e` and no files, then (when visible) generation 7 and the id `x`.
    fn one_entry(visible: u8) -> Vec<u8> {
        let mut b = vec![visible, 0xFF, 0xFF, 1, 0, 1, b'e', 0, 0, 0, 5, 0];
        if visible == 1 {
            b.extend_from_slice(&[0, 0, 0, 7, 0, 1, b'x']);
        }
        b
    }

    #[test]
    fn a_visible_timeline_reads_its_identity_and_a_hidden_one_has_none() {
        let bytes = one_entry(1);
        let mut cursor = Cursor::new(&bytes);
        let value = decode(&mut cursor).expect("decodes");
        assert!(cursor.is_at_end());
        assert_eq!(value.entries.len(), 1);
        assert_eq!(
            value.visibility,
            TimelineVisibility::Visible {
                generation: 7,
                entry_ids: vec![b"x".to_vec()],
            }
        );

        let bytes = one_entry(0);
        let mut cursor = Cursor::new(&bytes);
        let value = decode(&mut cursor).expect("decodes");
        assert!(cursor.is_at_end());
        assert_eq!(value.entries.len(), 1);
        assert_eq!(value.visibility, TimelineVisibility::Hidden);
    }

    #[test]
    fn a_visible_byte_outside_the_vocabulary_is_refused() {
        let mut bytes = one_entry(0);
        bytes[0] = 2;
        let mut cursor = Cursor::new(&bytes);
        assert_eq!(decode(&mut cursor), Err(ErrorKind::UnknownEnumValue));
        assert_eq!(cursor.pos, 0);
    }

    #[test]
    fn a_visible_timeline_without_room_for_its_ids_is_refused() {
        let mut bytes = one_entry(1);
        // Generation, but no id.
        bytes.truncate(bytes.len() - 3);
        assert_eq!(
            decode(&mut Cursor::new(&bytes)),
            Err(ErrorKind::CountExceedsWindow)
        );
    }
}
