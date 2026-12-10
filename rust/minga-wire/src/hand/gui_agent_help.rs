//! `gui_agent_help` (0xAB, framing `len32`).
//!
//! Agent Help, independent of Chat: `version(u8, 1) + visible(u8)`, and when visible `group_count(u8)` groups of `title(string16) + binding_count(u8)` bindings of `key(string8) + description(string16)` (docs/GUI_PROTOCOL.md, 0xAB). `visible` is a tag, so the command decodes to `GuiAgentHelp::Hidden` or `GuiAgentHelp::Visible`. An unsupported version or visibility is refused.

use crate::codec::{Cursor, ErrorKind};

/// The only payload version the BEAM writes.
pub const VERSION: u8 = 1;

/// One decoded `gui_agent_help` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum GuiAgentHelp {
    /// `visible` 0: the payload ends after the visibility byte.
    #[default]
    Hidden,
    /// `visible` 1: the groups Help shows, which may be none.
    Visible(Vec<HelpGroup>),
}

/// One titled group of key bindings.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct HelpGroup {
    pub title: Vec<u8>,
    pub bindings: Vec<HelpBinding>,
}

/// One key and what it does.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct HelpBinding {
    pub key: Vec<u8>,
    pub description: Vec<u8>,
}

/// Decodes the body of one `gui_agent_help` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiAgentHelp, ErrorKind> {
    let version = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if version != VERSION {
        cursor.pos -= 1;
        return Err(ErrorKind::UnknownEnumValue);
    }
    let visible = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match visible {
        0 => Ok(GuiAgentHelp::Hidden),
        1 => match decode_groups(cursor) {
            Ok(groups) => Ok(GuiAgentHelp::Visible(groups)),
            Err(e) => Err(e),
        },
        _ => {
            cursor.pos -= 1;
            Err(ErrorKind::UnknownEnumValue)
        }
    }
}

fn decode_groups(cursor: &mut Cursor<'_>) -> Result<Vec<HelpGroup>, ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A group is at least title_len(2) + binding_count(1).
    if count > cursor.remaining() / 3 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut groups = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match decode_group(cursor) {
            Ok(v) => groups.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(groups)
}

fn decode_group(cursor: &mut Cursor<'_>) -> Result<HelpGroup, ErrorKind> {
    let title = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A binding is at least key_len(1) + description_len(2).
    if count > cursor.remaining() / 3 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut bindings = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match decode_binding(cursor) {
            Ok(v) => bindings.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(HelpGroup { title, bindings })
}

fn decode_binding(cursor: &mut Cursor<'_>) -> Result<HelpBinding, ErrorKind> {
    let key = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let description = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(HelpBinding { key, description })
}

/// The decoded command as the golden fixtures key it: `Version` and `Visible`, then `Groups` only when visible.
#[cfg(test)]
pub fn golden(value: &GuiAgentHelp) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    let version = ("Version", GoldenValue::Int(u64::from(VERSION)));
    match value {
        GuiAgentHelp::Hidden => GoldenValue::Map(vec![version, ("Visible", GoldenValue::Int(0))]),
        GuiAgentHelp::Visible(groups) => GoldenValue::Map(vec![
            version,
            ("Visible", GoldenValue::Int(1)),
            (
                "Groups",
                GoldenValue::List(
                    groups
                        .iter()
                        .map(|g| {
                            GoldenValue::Map(vec![
                                ("Title", GoldenValue::Bytes(g.title.clone())),
                                (
                                    "Bindings",
                                    GoldenValue::List(
                                        g.bindings
                                            .iter()
                                            .map(|b| {
                                                GoldenValue::Map(vec![
                                                    ("Key", GoldenValue::Bytes(b.key.clone())),
                                                    (
                                                        "Description",
                                                        GoldenValue::Bytes(b.description.clone()),
                                                    ),
                                                ])
                                            })
                                            .collect(),
                                    ),
                                ),
                            ])
                        })
                        .collect(),
                ),
            ),
        ]),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_unsupported_version_or_visibility_is_refused() {
        assert_eq!(
            decode(&mut Cursor::new(&[2, 0])),
            Err(ErrorKind::UnknownEnumValue)
        );
        let bytes = [1, 2];
        let mut cursor = Cursor::new(&bytes);
        assert_eq!(decode(&mut cursor), Err(ErrorKind::UnknownEnumValue));
        assert_eq!(cursor.pos, 1);
    }

    #[test]
    fn a_group_count_past_the_payload_is_refused() {
        assert_eq!(
            decode(&mut Cursor::new(&[1, 1, 9, 0, 0, 0])),
            Err(ErrorKind::CountExceedsWindow)
        );
    }
}
