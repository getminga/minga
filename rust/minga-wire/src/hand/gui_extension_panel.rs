//! `gui_extension_panel` (0x9D, framing `len16`).
//!
//! The panels extensions show (`Minga.Frontend.Adapter.GUI.ExtensionPanelEncoder` writes it): `panel_count(u8)` panels, each `extension(string8) + panel_id(string8) + title(string8) + position(u8) + size_type(u8) + size_value(u8) + visible(u8) + block_count(u8)` blocks. A block is `kind(u8)` and a body that depends on it:
//!
//! - 0 text: `text(string16)`.
//! - 1 styled text: `run_count(u8)` runs of `text(string16) + fg(rgb) + bold(u8) + italic(u8)`.
//! - 2 table: `column_count(u8) + row_count(u16) + selected(u16, 0xFFFF for none)`, the column titles (string16 each), then `row_count` rows of `column_count` cells (string16 each).
//! - 3 key-value: `pair_count(u8)` pairs of `key(string16) + value(string16)`.
//! - 4 separator: nothing.
//! - 5 progress: `label(string16) + percent(u16)`, hundredths of the fraction done.
//! - 6 tree: `tree_len(u16)` and that many bytes: `node_count(u8)` nodes, each `label(string16) + expanded(u8) + child_count(u8)` followed by its children as a node list of their own, which repeats the count.
//! - 255 unknown: nothing; the extension sent content the BEAM could not map.
//!
//! Its `command_fields` entry is marked `prefix = true` and describes `panel_count`, which `generated::decode::decode_gui_extension_panel_prefix` reads. The blocks are a tagged union and a tree nests, so the rest is read here.

use crate::codec::{Cursor, ErrorKind};
use crate::generated::decode::decode_gui_extension_panel_prefix;

/// One decoded `gui_extension_panel` command: every panel, so an empty list closes them all.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiExtensionPanel {
    pub panels: Vec<ExtensionPanel>,
}

/// One extension's panel.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ExtensionPanel {
    pub extension: Vec<u8>,
    pub panel_id: Vec<u8>,
    pub title: Vec<u8>,
    pub position: PanelPosition,
    pub size: PanelSize,
    /// 1 when the panel shows.
    pub visible: u8,
    pub blocks: Vec<Block>,
}

/// Where a panel docks.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum PanelPosition {
    /// 0.
    #[default]
    Bottom,
    /// 1.
    Right,
    /// 2: a floating panel.
    Floating,
}

impl PanelPosition {
    /// The position a wire byte names, or `None` for a byte the protocol does not define.
    pub fn from_wire(byte: u8) -> Option<PanelPosition> {
        match byte {
            0 => Some(PanelPosition::Bottom),
            1 => Some(PanelPosition::Right),
            2 => Some(PanelPosition::Floating),
            _ => None,
        }
    }

    /// The wire byte for this position.
    pub fn to_wire(self) -> u8 {
        match self {
            PanelPosition::Bottom => 0,
            PanelPosition::Right => 1,
            PanelPosition::Floating => 2,
        }
    }
}

/// How large a panel is: `size_type` names the unit and `size_value` the amount.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PanelSize {
    /// `size_type` 0: a percentage of the window.
    Percent(u8),
    /// `size_type` 1: a number of lines.
    Lines(u8),
}

impl Default for PanelSize {
    fn default() -> PanelSize {
        PanelSize::Percent(0)
    }
}

/// One block of panel content.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum Block {
    /// Kind 0.
    Text(Vec<u8>),
    /// Kind 1.
    StyledText(Vec<StyledRun>),
    /// Kind 2.
    Table(Table),
    /// Kind 3.
    KeyValue(Vec<KeyValuePair>),
    /// Kind 4.
    #[default]
    Separator,
    /// Kind 5.
    Progress {
        label: Vec<u8>,
        /// Hundredths of the fraction done, so 42 is 0.42.
        percent: u16,
    },
    /// Kind 6: the nodes in pre-order. Each node is followed by its `child_count` children, each of which is followed by its own children, so a frontend rebuilds the tree from the order and the counts.
    Tree(Vec<TreeNode>),
    /// Kind 255: content the BEAM could not map.
    Unknown,
}

/// A styled run of text.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct StyledRun {
    pub text: Vec<u8>,
    /// 0xRRGGBB.
    pub fg: u32,
    /// 1 for bold.
    pub bold: u8,
    /// 1 for italic.
    pub italic: u8,
}

/// A table. `cells` holds the rows one after another, each `columns.len()` cells long, so a table with no columns has `row_count` empty rows and no cells.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Table {
    pub columns: Vec<Vec<u8>>,
    pub row_count: u16,
    pub cells: Vec<Vec<u8>>,
    /// The selected row; 0xFFFF means none.
    pub selected: u16,
}

/// One key-value pair.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct KeyValuePair {
    pub key: Vec<u8>,
    pub value: Vec<u8>,
}

/// One tree node, as `Block::Tree` orders them.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct TreeNode {
    pub label: Vec<u8>,
    /// 1 when the node is expanded.
    pub expanded: u8,
    pub child_count: u8,
}

/// Decodes the body of one `gui_extension_panel` command. `cursor` starts after the opcode and its length, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiExtensionPanel, ErrorKind> {
    let prefix = match decode_gui_extension_panel_prefix(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let count = prefix.panel_count as usize;
    // A panel is at least three string8 lengths(3) + position, size type, size value, visible and block count(5).
    if count > cursor.remaining() / 8 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut panels = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match read_panel(cursor) {
            Ok(v) => panels.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(GuiExtensionPanel { panels })
}

fn read_position(cursor: &mut Cursor<'_>) -> Result<PanelPosition, ErrorKind> {
    let start = cursor.pos;
    let byte = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match PanelPosition::from_wire(byte) {
        Some(position) => Ok(position),
        None => {
            cursor.pos = start;
            Err(ErrorKind::UnknownEnumValue)
        }
    }
}

fn read_size(cursor: &mut Cursor<'_>) -> Result<PanelSize, ErrorKind> {
    let start = cursor.pos;
    let size_type = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let value = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match size_type {
        0 => Ok(PanelSize::Percent(value)),
        1 => Ok(PanelSize::Lines(value)),
        _ => {
            cursor.pos = start;
            Err(ErrorKind::UnknownEnumValue)
        }
    }
}

fn read_panel(cursor: &mut Cursor<'_>) -> Result<ExtensionPanel, ErrorKind> {
    let extension = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let panel_id = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let title = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let position = match read_position(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let size = match read_size(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let visible = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let blocks = match read_blocks(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ExtensionPanel {
        extension,
        panel_id,
        title,
        position,
        size,
        visible,
        blocks,
    })
}

fn read_blocks(cursor: &mut Cursor<'_>) -> Result<Vec<Block>, ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A block is at least its kind.
    if count > cursor.remaining() {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut blocks = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match read_block(cursor) {
            Ok(v) => blocks.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(blocks)
}

fn read_block(cursor: &mut Cursor<'_>) -> Result<Block, ErrorKind> {
    let start = cursor.pos;
    let kind = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match kind {
        0 => match cursor.read_string16() {
            Ok(v) => Ok(Block::Text(v)),
            Err(e) => Err(e),
        },
        1 => match read_styled_runs(cursor) {
            Ok(v) => Ok(Block::StyledText(v)),
            Err(e) => Err(e),
        },
        2 => match read_table(cursor) {
            Ok(v) => Ok(Block::Table(v)),
            Err(e) => Err(e),
        },
        3 => match read_pairs(cursor) {
            Ok(v) => Ok(Block::KeyValue(v)),
            Err(e) => Err(e),
        },
        4 => Ok(Block::Separator),
        5 => read_progress(cursor),
        6 => match read_tree(cursor) {
            Ok(v) => Ok(Block::Tree(v)),
            Err(e) => Err(e),
        },
        255 => Ok(Block::Unknown),
        _ => {
            cursor.pos = start;
            Err(ErrorKind::UnknownEnumValue)
        }
    }
}

fn read_styled_runs(cursor: &mut Cursor<'_>) -> Result<Vec<StyledRun>, ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A run is at least text_len(2) + fg(3) + bold(1) + italic(1).
    if count > cursor.remaining() / 7 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut runs = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match read_styled_run(cursor) {
            Ok(v) => runs.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(runs)
}

fn read_styled_run(cursor: &mut Cursor<'_>) -> Result<StyledRun, ErrorKind> {
    let text = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let fg = match cursor.read_u24() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let bold = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let italic = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(StyledRun {
        text,
        fg,
        bold,
        italic,
    })
}

fn read_table(cursor: &mut Cursor<'_>) -> Result<Table, ErrorKind> {
    let column_count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    let row_count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let selected = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let columns = match read_columns(cursor, column_count) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    // A cell is at least its length(2), so the rows of a table with columns must fit in the bytes left. A table with no columns has rows of no bytes.
    let rows_fit = match column_count {
        0 => true,
        columns => row_count as usize <= cursor.remaining() / 2 / columns,
    };
    if !rows_fit {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut cells = Vec::new();
    match read_rows(cursor, row_count as usize, column_count, &mut cells) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    Ok(Table {
        columns,
        row_count,
        cells,
        selected,
    })
}

fn read_columns(cursor: &mut Cursor<'_>, count: usize) -> Result<Vec<Vec<u8>>, ErrorKind> {
    // A column title is at least its length(2).
    if count > cursor.remaining() / 2 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut columns = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match cursor.read_string16() {
            Ok(v) => columns.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(columns)
}

// The cells grow one string at a time, so no capacity is taken from the row and column counts, whose product is never computed; `read_table` has checked that the rows fit in the bytes left.
fn read_rows(
    cursor: &mut Cursor<'_>,
    row_count: usize,
    column_count: usize,
    cells: &mut Vec<Vec<u8>>,
) -> Result<(), ErrorKind> {
    let mut index = 0;
    while index < row_count {
        match read_row(cursor, column_count, cells) {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(())
}

fn read_row(
    cursor: &mut Cursor<'_>,
    column_count: usize,
    cells: &mut Vec<Vec<u8>>,
) -> Result<(), ErrorKind> {
    let mut index = 0;
    while index < column_count {
        match cursor.read_string16() {
            Ok(v) => cells.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(())
}

fn read_pairs(cursor: &mut Cursor<'_>) -> Result<Vec<KeyValuePair>, ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A pair is at least two string16 lengths.
    if count > cursor.remaining() / 4 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut pairs = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match read_pair(cursor) {
            Ok(v) => pairs.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(pairs)
}

fn read_pair(cursor: &mut Cursor<'_>) -> Result<KeyValuePair, ErrorKind> {
    let key = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let value = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(KeyValuePair { key, value })
}

fn read_progress(cursor: &mut Cursor<'_>) -> Result<Block, ErrorKind> {
    let label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let percent = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(Block::Progress { label, percent })
}

/// How many nodes the tree still owes: the top-level count, plus each node's children, less the nodes read so far. It is a struct rather than a bare integer so the node loop is measured by how far its cursor has gone, which is what bounds it, and not by this count, which rises and falls.
#[derive(Clone, Copy)]
struct Pending {
    nodes: usize,
}

// The tree's bytes are length-prefixed, so its nodes are read from a window that ends where the tree does, and the window's end stops the node loop.
fn read_tree(cursor: &mut Cursor<'_>) -> Result<Vec<TreeNode>, ErrorKind> {
    let len = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    let mut window = match cursor.window(len) {
        Ok(w) => w,
        Err(e) => return Err(e),
    };
    let decoded = read_tree_window(&mut window);
    // The window keeps the packet's offsets, so moving to where it stopped makes an error point at the failing byte.
    cursor.pos = window.pos;
    decoded
}

// A tree whose counts ask for fewer nodes than its bytes hold fails with `TrailingBytes`, and one that asks for more fails with `UnexpectedEnd`.
fn read_tree_window(cursor: &mut Cursor<'_>) -> Result<Vec<TreeNode>, ErrorKind> {
    let top = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    let mut nodes = Vec::new();
    let left = match read_tree_nodes(cursor, &mut nodes, Pending { nodes: top }) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if left.nodes != 0 {
        return Err(ErrorKind::UnexpectedEnd);
    }
    Ok(nodes)
}

fn read_tree_nodes(
    cursor: &mut Cursor<'_>,
    nodes: &mut Vec<TreeNode>,
    pending: Pending,
) -> Result<Pending, ErrorKind> {
    let mut pending = pending;
    while !cursor.is_at_end() {
        match read_tree_node(cursor, pending) {
            Ok((node, next)) => {
                nodes.push(node);
                pending = next;
            }
            Err(e) => return Err(e),
        }
    }
    Ok(pending)
}

// One node and the count that opens its own child list, which must match its child_count.
fn read_tree_node(
    cursor: &mut Cursor<'_>,
    pending: Pending,
) -> Result<(TreeNode, Pending), ErrorKind> {
    if pending.nodes == 0 {
        return Err(ErrorKind::TrailingBytes);
    }
    let left = pending.nodes - 1;
    // A node is at least label_len(2) + expanded(1) + child_count(1) + its child list's count(1), so no more can be owed than that fits in the bytes left.
    if left > cursor.remaining() / 5 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let expanded = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let child_count = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let start = cursor.pos;
    let listed = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if listed != child_count {
        cursor.pos = start;
        return Err(ErrorKind::CountExceedsWindow);
    }
    Ok((
        TreeNode {
            label,
            expanded,
            child_count,
        },
        Pending {
            nodes: left + child_count as usize,
        },
    ))
}

/// The decoded command as the golden fixtures key it. The counts are framing and stay out, and a tree is nested again from its pre-order.
#[cfg(test)]
pub fn golden(value: &GuiExtensionPanel) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    fn bytes(b: &[u8]) -> GoldenValue {
        GoldenValue::Bytes(b.to_vec())
    }
    fn int(v: impl Into<u64>) -> GoldenValue {
        GoldenValue::Int(v.into())
    }
    // Returns the nodes of one sibling list starting at `at`, and where the list ends.
    fn tree(nodes: &[TreeNode], at: usize, count: usize) -> (Vec<GoldenValue>, usize) {
        let mut out = Vec::new();
        let mut at = at;
        for _ in 0..count {
            let node = &nodes[at];
            let (children, end) = tree(nodes, at + 1, node.child_count as usize);
            out.push(GoldenValue::Map(vec![
                ("Label", bytes(&node.label)),
                ("Expanded", int(node.expanded)),
                ("Children", GoldenValue::List(children)),
            ]));
            at = end;
        }
        (out, at)
    }
    fn block(b: &Block) -> GoldenValue {
        let kind = |k: u8| ("Kind", int(k));
        match b {
            Block::Text(text) => GoldenValue::Map(vec![kind(0), ("Text", bytes(text))]),
            Block::StyledText(runs) => GoldenValue::Map(vec![
                kind(1),
                (
                    "Runs",
                    GoldenValue::List(
                        runs.iter()
                            .map(|r| {
                                GoldenValue::Map(vec![
                                    ("Text", bytes(&r.text)),
                                    ("FG", int(r.fg)),
                                    ("Bold", int(r.bold)),
                                    ("Italic", int(r.italic)),
                                ])
                            })
                            .collect(),
                    ),
                ),
            ]),
            Block::Table(t) => {
                let width = t.columns.len();
                let rows = (0..t.row_count as usize)
                    .map(|r| {
                        GoldenValue::List(
                            t.cells[r * width..(r + 1) * width]
                                .iter()
                                .map(|c| bytes(c))
                                .collect(),
                        )
                    })
                    .collect();
                GoldenValue::Map(vec![
                    kind(2),
                    ("Selected", int(t.selected)),
                    (
                        "Columns",
                        GoldenValue::List(t.columns.iter().map(|c| bytes(c)).collect()),
                    ),
                    ("Rows", GoldenValue::List(rows)),
                ])
            }
            Block::KeyValue(pairs) => GoldenValue::Map(vec![
                kind(3),
                (
                    "Pairs",
                    GoldenValue::List(
                        pairs
                            .iter()
                            .map(|p| {
                                GoldenValue::Map(vec![
                                    ("Key", bytes(&p.key)),
                                    ("Value", bytes(&p.value)),
                                ])
                            })
                            .collect(),
                    ),
                ),
            ]),
            Block::Separator => GoldenValue::Map(vec![kind(4)]),
            Block::Progress { label, percent } => GoldenValue::Map(vec![
                kind(5),
                ("Label", bytes(label)),
                ("Percent", int(*percent)),
            ]),
            Block::Tree(nodes) => {
                let mut top = 0;
                let mut at = 0;
                // The top-level list holds every node that is not a child, so walk it until the nodes run out.
                while at < nodes.len() {
                    at = tree(nodes, at, 1).1;
                    top += 1;
                }
                GoldenValue::Map(vec![
                    kind(6),
                    ("Nodes", GoldenValue::List(tree(nodes, 0, top).0)),
                ])
            }
            Block::Unknown => GoldenValue::Map(vec![kind(255)]),
        }
    }
    let panel = |p: &ExtensionPanel| {
        let (size_type, size_value) = match p.size {
            PanelSize::Percent(v) => (0u8, v),
            PanelSize::Lines(v) => (1, v),
        };
        GoldenValue::Map(vec![
            ("Extension", bytes(&p.extension)),
            ("PanelID", bytes(&p.panel_id)),
            ("Title", bytes(&p.title)),
            ("Position", int(p.position.to_wire())),
            ("SizeType", int(size_type)),
            ("SizeValue", int(size_value)),
            ("Visible", int(p.visible)),
            (
                "Blocks",
                GoldenValue::List(p.blocks.iter().map(block).collect()),
            ),
        ])
    };
    GoldenValue::Map(vec![(
        "Panels",
        GoldenValue::List(value.panels.iter().map(panel).collect()),
    )])
}

#[cfg(test)]
mod tests {
    use super::*;

    /// One bottom panel of 30% with the given blocks.
    fn panel(blocks: &[u8], block_count: u8) -> Vec<u8> {
        let mut b = vec![1, b'x', 1, b'p', 1, b't', 0, 0, 30, 1, block_count];
        b.extend_from_slice(blocks);
        b
    }

    fn tree_block(tree: &[u8]) -> Vec<u8> {
        let mut b = vec![6, 0, tree.len() as u8];
        b.extend_from_slice(tree);
        b
    }

    fn only_block(bytes: &[u8]) -> Result<Block, ErrorKind> {
        let mut cursor = Cursor::new(bytes);
        let block = read_block(&mut cursor);
        if block.is_ok() {
            assert!(cursor.is_at_end());
        }
        block
    }

    fn node(label: &[u8], expanded: u8, child_count: u8) -> TreeNode {
        TreeNode {
            label: label.to_vec(),
            expanded,
            child_count,
        }
    }

    #[test]
    fn a_tree_decodes_to_its_nodes_in_pre_order() {
        // a(b(c), d): two top nodes; a has one child b, which has one child c.
        let tree = [
            2, 0, 1, b'a', 1, 1, 1, 0, 1, b'b', 0, 1, 1, 0, 1, b'c', 0, 0, 0, 0, 1, b'd', 0, 0, 0,
        ];
        assert_eq!(
            only_block(&tree_block(&tree)),
            Ok(Block::Tree(vec![
                node(b"a", 1, 1),
                node(b"b", 0, 1),
                node(b"c", 0, 0),
                node(b"d", 0, 0),
            ]))
        );
    }

    #[test]
    fn a_tree_whose_counts_disagree_with_its_bytes_is_refused() {
        // The top count asks for two nodes and the bytes hold one.
        assert_eq!(
            only_block(&tree_block(&[2, 0, 1, b'a', 0, 0, 0])),
            Err(ErrorKind::UnexpectedEnd)
        );
        // The top count asks for one node and the bytes hold two.
        assert_eq!(
            only_block(&tree_block(&[1, 0, 1, b'a', 0, 0, 0, 0, 1, b'b', 0, 0, 0])),
            Err(ErrorKind::TrailingBytes)
        );
        // A node's child_count and its child list's count differ.
        assert_eq!(
            only_block(&tree_block(&[1, 0, 1, b'a', 0, 1, 0])),
            Err(ErrorKind::CountExceedsWindow)
        );
    }

    #[test]
    fn a_table_with_no_columns_keeps_its_row_count_and_has_no_cells() {
        assert_eq!(
            only_block(&[2, 0, 0xFF, 0xFF, 0xFF, 0xFF]),
            Ok(Block::Table(Table {
                columns: Vec::new(),
                row_count: 0xFFFF,
                cells: Vec::new(),
                selected: 0xFFFF,
            }))
        );
    }

    #[test]
    fn a_row_count_past_the_bytes_left_is_refused() {
        // Two columns `a` and `b`, then 3 rows of 2 cells, which need at least 12 bytes; 10 are left.
        let mut bytes = vec![2, 2, 0, 3, 0xFF, 0xFF, 0, 1, b'a', 0, 1, b'b'];
        bytes.extend_from_slice(&[0; 10]);
        assert_eq!(only_block(&bytes), Err(ErrorKind::CountExceedsWindow));
        // With 12 bytes left the empty cells decode.
        bytes.extend_from_slice(&[0, 0]);
        assert!(matches!(only_block(&bytes), Ok(Block::Table(t)) if t.cells.len() == 6));
    }

    #[test]
    fn an_unknown_block_kind_position_or_size_type_is_refused() {
        assert_eq!(only_block(&[7]), Err(ErrorKind::UnknownEnumValue));
        let mut bytes = panel(&[], 0);
        bytes.insert(0, 1);
        assert!(decode(&mut Cursor::new(&bytes)).is_ok());
        // Position.
        let mut bad = bytes.clone();
        bad[7] = 3;
        assert_eq!(
            decode(&mut Cursor::new(&bad)),
            Err(ErrorKind::UnknownEnumValue)
        );
        // Size type.
        let mut bad = bytes.clone();
        bad[8] = 2;
        assert_eq!(
            decode(&mut Cursor::new(&bad)),
            Err(ErrorKind::UnknownEnumValue)
        );
    }

    #[test]
    fn a_panel_count_past_the_bytes_left_is_refused() {
        assert_eq!(
            decode(&mut Cursor::new(&[0xFF, 0, 0, 0])),
            Err(ErrorKind::CountExceedsWindow)
        );
    }
}
