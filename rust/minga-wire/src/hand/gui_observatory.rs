//! `gui_observatory` (0x9A, framing `len32`).
//!
//! The BEAM Observatory's process tree (docs/GUI_PROTOCOL.md, 0x9A). The payload is a run of sections with no count in front, each `id(u8) + len(u16) + body`, until the payload ends: `0x01` header `visible(u8) + node_count(u16)`, `0x02` node entries and `0x03` sparkline entries. The node and sparkline sections may repeat when one would pass the encoder's size cap, so their entries are concatenated in order. A section id this decoder does not know is skipped.

use crate::codec::{Cursor, ErrorKind};
use crate::framing::next_section;

/// One decoded `gui_observatory` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiObservatory {
    /// The header section, `None` when the payload has none.
    pub header: Option<ObservatoryHeader>,
    /// Every node entry, across repeated node sections.
    pub nodes: Vec<ObservatoryNode>,
    /// Every sparkline entry, across repeated sparkline sections. A later entry for the same pid replaces an earlier one; that is for the model to apply.
    pub sparklines: Vec<ObservatorySparkline>,
}

/// Section `0x01`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ObservatoryHeader {
    /// 0 hides the Observatory and clears its selection.
    pub visible: u8,
    pub node_count: u16,
}

/// One process.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ObservatoryNode {
    pub pid: Vec<u8>,
    /// Empty for a root.
    pub parent_pid: Vec<u8>,
    pub name: Vec<u8>,
    pub class: ProcessClass,
    pub depth: u8,
    pub memory: u32,
    pub message_queue_len: u16,
    pub reductions: u32,
}

/// A node's process `class`. The BEAM sends any class it does not name as a worker.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ProcessClass {
    /// 0.
    #[default]
    Supervisor,
    /// 1.
    Buffer,
    /// 2.
    AgentSession,
    /// 3.
    Lsp,
    /// 4.
    Service,
    /// 5.
    Worker,
}

impl ProcessClass {
    /// The value a wire byte names, or `None` outside the vocabulary.
    pub fn from_wire(byte: u8) -> Option<ProcessClass> {
        match byte {
            0 => Some(ProcessClass::Supervisor),
            1 => Some(ProcessClass::Buffer),
            2 => Some(ProcessClass::AgentSession),
            3 => Some(ProcessClass::Lsp),
            4 => Some(ProcessClass::Service),
            5 => Some(ProcessClass::Worker),
            _ => None,
        }
    }

    /// The byte the wire carries.
    pub fn to_wire(self) -> u8 {
        match self {
            ProcessClass::Supervisor => 0,
            ProcessClass::Buffer => 1,
            ProcessClass::AgentSession => 2,
            ProcessClass::Lsp => 3,
            ProcessClass::Service => 4,
            ProcessClass::Worker => 5,
        }
    }
}

/// One process's recent message-queue pressure.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ObservatorySparkline {
    pub pid: Vec<u8>,
    /// Normalized to `[0, 65535]`.
    pub samples: Vec<u16>,
}

const HEADER: u8 = 0x01;
const NODES: u8 = 0x02;
const SPARKLINES: u8 = 0x03;

/// Decodes the body of one `gui_observatory` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiObservatory, ErrorKind> {
    let mut message = GuiObservatory::default();
    while !cursor.is_at_end() {
        match decode_section(cursor, &mut message) {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
    }
    Ok(message)
}

// Reads one section into `message`. An unknown id is skipped. Each arm returns its own error rather than joining into one `Result`, because Aeneas cannot merge the arms' borrows of `message` (#5461).
fn decode_section(cursor: &mut Cursor<'_>, message: &mut GuiObservatory) -> Result<(), ErrorKind> {
    let (id, mut section) = match next_section(cursor, false) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match id {
        HEADER => match decode_header(&mut section) {
            Ok(v) => message.header = Some(v),
            Err(e) => {
                cursor.pos = section.pos;
                return Err(e);
            }
        },
        NODES => match decode_nodes(&mut section, &mut message.nodes) {
            Ok(()) => {}
            Err(e) => {
                cursor.pos = section.pos;
                return Err(e);
            }
        },
        SPARKLINES => match decode_sparklines(&mut section, &mut message.sparklines) {
            Ok(()) => {}
            Err(e) => {
                cursor.pos = section.pos;
                return Err(e);
            }
        },
        _ => section.pos = section.bytes.len(),
    }
    if !section.is_at_end() {
        cursor.pos = section.pos;
        return Err(ErrorKind::TrailingBytes);
    }
    Ok(())
}

fn decode_header(cursor: &mut Cursor<'_>) -> Result<ObservatoryHeader, ErrorKind> {
    let visible = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let node_count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ObservatoryHeader {
        visible,
        node_count,
    })
}

// Node entries run to the end of their section.
fn decode_nodes(
    cursor: &mut Cursor<'_>,
    nodes: &mut Vec<ObservatoryNode>,
) -> Result<(), ErrorKind> {
    while !cursor.is_at_end() {
        match decode_node(cursor) {
            Ok(v) => nodes.push(v),
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

fn decode_node(cursor: &mut Cursor<'_>) -> Result<ObservatoryNode, ErrorKind> {
    let pid = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let parent_pid = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let name = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let class = match cursor.read_u8() {
        Ok(v) => match ProcessClass::from_wire(v) {
            Some(value) => value,
            None => {
                cursor.pos -= 1;
                return Err(ErrorKind::UnknownEnumValue);
            }
        },
        Err(e) => return Err(e),
    };
    let depth = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let memory = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let message_queue_len = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let reductions = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ObservatoryNode {
        pid,
        parent_pid,
        name,
        class,
        depth,
        memory,
        message_queue_len,
        reductions,
    })
}

// Sparkline entries run to the end of their section.
fn decode_sparklines(
    cursor: &mut Cursor<'_>,
    sparklines: &mut Vec<ObservatorySparkline>,
) -> Result<(), ErrorKind> {
    while !cursor.is_at_end() {
        match decode_sparkline(cursor) {
            Ok(v) => sparklines.push(v),
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

fn decode_sparkline(cursor: &mut Cursor<'_>) -> Result<ObservatorySparkline, ErrorKind> {
    let pid = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if count > cursor.remaining() / 2 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut samples = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match cursor.read_u16() {
            Ok(v) => samples.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(ObservatorySparkline { pid, samples })
}

/// The decoded command as the golden fixtures key it: the header, then the nodes and sparklines only when the header says the Observatory is visible, as the BEAM sends them.
#[cfg(test)]
pub fn golden(value: &GuiObservatory) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    let header = value.header.unwrap_or_default();
    let mut fields = vec![(
        "Header",
        GoldenValue::Map(vec![
            ("Visible", GoldenValue::Int(u64::from(header.visible))),
            ("NodeCount", GoldenValue::Int(u64::from(header.node_count))),
        ]),
    )];
    if header.visible != 0 {
        let node = |n: &ObservatoryNode| {
            GoldenValue::Map(vec![
                ("Pid", GoldenValue::Bytes(n.pid.clone())),
                ("ParentPid", GoldenValue::Bytes(n.parent_pid.clone())),
                ("Name", GoldenValue::Bytes(n.name.clone())),
                ("Class", GoldenValue::Int(u64::from(n.class.to_wire()))),
                ("Depth", GoldenValue::Int(u64::from(n.depth))),
                ("Memory", GoldenValue::Int(u64::from(n.memory))),
                (
                    "MessageQueueLen",
                    GoldenValue::Int(u64::from(n.message_queue_len)),
                ),
                ("Reductions", GoldenValue::Int(u64::from(n.reductions))),
            ])
        };
        let sparkline = |s: &ObservatorySparkline| {
            GoldenValue::Map(vec![
                ("Pid", GoldenValue::Bytes(s.pid.clone())),
                (
                    "Samples",
                    GoldenValue::List(
                        s.samples
                            .iter()
                            .map(|v| GoldenValue::Int(u64::from(*v)))
                            .collect(),
                    ),
                ),
            ])
        };
        fields.push((
            "Nodes",
            GoldenValue::List(value.nodes.iter().map(node).collect()),
        ));
        fields.push((
            "Sparklines",
            GoldenValue::List(value.sparklines.iter().map(sparkline).collect()),
        ));
    }
    GoldenValue::Map(fields)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_process_class_outside_its_vocabulary_is_refused_where_it_is() {
        // A header, then a nodes section of one node: empty pid and parent, a one-byte name, class 6.
        let mut bytes = vec![1, 0, 3, 1, 0, 1, 2, 0, 17, 0, 0, 0, 1, b'n', 6];
        bytes.extend_from_slice(&[0; 11]);
        let mut cursor = Cursor::new(&bytes);
        assert_eq!(decode(&mut cursor), Err(ErrorKind::UnknownEnumValue));
        assert_eq!(cursor.pos, 14);
        bytes[14] = 5;
        assert!(decode(&mut Cursor::new(&bytes)).is_ok());
    }

    #[test]
    fn an_unknown_section_is_skipped_and_a_short_header_is_trailing() {
        // An unknown section 0x09 of two bytes, then a header.
        let bytes = [9, 0, 2, 0xAA, 0xBB, 1, 0, 3, 1, 0, 0];
        let value = decode(&mut Cursor::new(&bytes)).expect("decodes");
        assert_eq!(
            value.header,
            Some(ObservatoryHeader {
                visible: 1,
                node_count: 0
            })
        );
        // A header section with a byte left over.
        let bytes = [1, 0, 4, 1, 0, 0, 7];
        assert_eq!(
            decode(&mut Cursor::new(&bytes)),
            Err(ErrorKind::TrailingBytes)
        );
    }
}
