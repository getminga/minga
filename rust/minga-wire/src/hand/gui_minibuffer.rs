//! `gui_minibuffer` (0x7F, framing `custom`).
//!
//! The command line and its candidates (docs/GUI_PROTOCOL.md, 0x7F): `visible(u8)`, and when it is 1, `mode(u8) + cursor_pos(u16) + prompt(string8) + input(string16) + context(string16) + selected_index(u16) + candidate_count(u16) + total_candidates(u16)`, the candidates, each `match_score(u8) + label(string16) + description(string16) + annotation(string16) + match_position_count(u8)` positions of u16, then `generation(u32)` and one `id(string16)` per candidate, in the same order. `visible` is a tag, so the command decodes to `GuiMinibuffer::Hidden` or `GuiMinibuffer::Visible`.
//!
//! Its `command_fields` entry is marked `prefix = true` and describes `visible`, which `generated::decode::decode_gui_minibuffer_prefix` reads. The schema format cannot say that the ids are counted by `candidate_count`, so the rest is read here.

use crate::codec::{Cursor, ErrorKind};
use crate::generated::decode::decode_gui_minibuffer_prefix;
use crate::hand::skip;

/// One decoded `gui_minibuffer` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum GuiMinibuffer {
    /// `visible` 0: nothing follows.
    #[default]
    Hidden,
    /// `visible` 1: the input bar and its candidates.
    Visible(MinibufferPanel),
}

/// What the minibuffer is asking for. Wire value 9 is reserved and never sent, so it is refused.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum MinibufferMode {
    /// 0.
    #[default]
    Command,
    /// 1.
    SearchForward,
    /// 2.
    SearchBackward,
    /// 3.
    SearchPrompt,
    /// 4.
    Eval,
    /// 5.
    SubstituteConfirm,
    /// 6.
    ExtensionConfirm,
    /// 7.
    DescribeKey,
    /// 8.
    DeleteConfirm,
    /// 10.
    TextPrompt,
    /// 11.
    ReviewConfirm,
}

impl MinibufferMode {
    /// The mode a wire byte names, or `None` for a byte the protocol does not define.
    pub fn from_wire(byte: u8) -> Option<MinibufferMode> {
        match byte {
            0 => Some(MinibufferMode::Command),
            1 => Some(MinibufferMode::SearchForward),
            2 => Some(MinibufferMode::SearchBackward),
            3 => Some(MinibufferMode::SearchPrompt),
            4 => Some(MinibufferMode::Eval),
            5 => Some(MinibufferMode::SubstituteConfirm),
            6 => Some(MinibufferMode::ExtensionConfirm),
            7 => Some(MinibufferMode::DescribeKey),
            8 => Some(MinibufferMode::DeleteConfirm),
            10 => Some(MinibufferMode::TextPrompt),
            11 => Some(MinibufferMode::ReviewConfirm),
            _ => None,
        }
    }

    /// The wire byte for this mode.
    pub fn to_wire(self) -> u8 {
        match self {
            MinibufferMode::Command => 0,
            MinibufferMode::SearchForward => 1,
            MinibufferMode::SearchBackward => 2,
            MinibufferMode::SearchPrompt => 3,
            MinibufferMode::Eval => 4,
            MinibufferMode::SubstituteConfirm => 5,
            MinibufferMode::ExtensionConfirm => 6,
            MinibufferMode::DescribeKey => 7,
            MinibufferMode::DeleteConfirm => 8,
            MinibufferMode::TextPrompt => 10,
            MinibufferMode::ReviewConfirm => 11,
        }
    }
}

/// The visible minibuffer.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct MinibufferPanel {
    pub mode: MinibufferMode,
    /// The cursor's character position in `input`; 0xFFFF means no cursor.
    pub cursor_pos: u16,
    pub prompt: Vec<u8>,
    pub input: Vec<u8>,
    /// Right-aligned supplementary text, such as `3 of 42`.
    pub context: Vec<u8>,
    pub selected_index: u16,
    /// How many candidates match in all, which may be more than were sent.
    pub total_candidates: u16,
    pub candidates: Vec<Candidate>,
    /// The command-completion overlay's generation, which an activation echoes.
    pub generation: u32,
    /// One opaque id per candidate, in the same order as `candidates`.
    pub candidate_ids: Vec<Vec<u8>>,
}

/// One completion candidate.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Candidate {
    /// Fuzzy match quality, 0 to 255.
    pub match_score: u8,
    pub label: Vec<u8>,
    pub description: Vec<u8>,
    pub annotation: Vec<u8>,
    /// The matched character positions in `label`.
    pub match_positions: Vec<u16>,
}

/// Decodes the body of one `gui_minibuffer` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiMinibuffer, ErrorKind> {
    let start = cursor.pos;
    let prefix = match decode_gui_minibuffer_prefix(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match prefix.visible {
        0 => return Ok(GuiMinibuffer::Hidden),
        1 => {}
        _ => {
            cursor.pos = start;
            return Err(ErrorKind::UnknownEnumValue);
        }
    }
    match decode_panel(cursor) {
        Ok(panel) => Ok(GuiMinibuffer::Visible(panel)),
        Err(e) => Err(e),
    }
}

fn read_mode(cursor: &mut Cursor<'_>) -> Result<MinibufferMode, ErrorKind> {
    let start = cursor.pos;
    let byte = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match MinibufferMode::from_wire(byte) {
        Some(mode) => Ok(mode),
        None => {
            cursor.pos = start;
            Err(ErrorKind::UnknownEnumValue)
        }
    }
}

fn decode_panel(cursor: &mut Cursor<'_>) -> Result<MinibufferPanel, ErrorKind> {
    let mode = match read_mode(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let cursor_pos = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let prompt = match cursor.read_string8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let input = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let context = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let selected_index = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let candidate_count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    let total_candidates = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let candidates = match read_candidates(cursor, candidate_count) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let generation = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let candidate_ids = match read_candidate_ids(cursor, candidate_count) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(MinibufferPanel {
        mode,
        cursor_pos,
        prompt,
        input,
        context,
        selected_index,
        total_candidates,
        candidates,
        generation,
        candidate_ids,
    })
}

fn read_candidates(cursor: &mut Cursor<'_>, count: usize) -> Result<Vec<Candidate>, ErrorKind> {
    // A candidate is at least match_score(1) + three string16 lengths(6) + match_position_count(1), and each also has an id length(2) after the generation.
    if count > cursor.remaining() / 10 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut candidates = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match read_candidate(cursor) {
            Ok(v) => candidates.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(candidates)
}

fn read_candidate(cursor: &mut Cursor<'_>) -> Result<Candidate, ErrorKind> {
    let match_score = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let label = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let description = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let annotation = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let match_positions = match read_match_positions(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(Candidate {
        match_score,
        label,
        description,
        annotation,
        match_positions,
    })
}

fn read_match_positions(cursor: &mut Cursor<'_>) -> Result<Vec<u16>, ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if count > cursor.remaining() / 2 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut positions = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match cursor.read_u16() {
            Ok(v) => positions.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(positions)
}

fn read_candidate_ids(cursor: &mut Cursor<'_>, count: usize) -> Result<Vec<Vec<u8>>, ErrorKind> {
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

/// Moves `cursor` from just after the opcode to the end of one `gui_minibuffer` command, so a packet can be split without decoding it.
pub fn size(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    let visible = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if visible == 0 {
        return Ok(());
    }
    // mode(1) + cursor_pos(2), then the prompt, input and context.
    match cursor.skip(3) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    match skip::string8(cursor) {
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
    // selected_index(2), then candidate_count(2), then total_candidates(2).
    match cursor.skip(2) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match cursor.skip(2) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    match skip_candidates(cursor, count) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    // The generation(4), then the ids.
    match cursor.skip(4) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    skip_candidate_ids(cursor, count)
}

fn skip_candidates(cursor: &mut Cursor<'_>, count: u16) -> Result<(), ErrorKind> {
    let mut index = 0;
    while index < count {
        match skip_candidate(cursor) {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(())
}

fn skip_candidate(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    match cursor.skip(1) {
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
    match skip::string16(cursor) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    match cursor.read_u8() {
        Ok(positions) => cursor.skip(positions as usize * 2),
        Err(e) => Err(e),
    }
}

fn skip_candidate_ids(cursor: &mut Cursor<'_>, count: u16) -> Result<(), ErrorKind> {
    let mut index = 0;
    while index < count {
        match skip::string16(cursor) {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(())
}

/// The decoded command as the golden fixtures key it: `Visible`, then the panel only when visible. The candidate count is framing and stays out.
#[cfg(test)]
pub fn golden(value: &GuiMinibuffer) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    let panel = match value {
        GuiMinibuffer::Hidden => return GoldenValue::Map(vec![("Visible", GoldenValue::Int(0))]),
        GuiMinibuffer::Visible(panel) => panel,
    };
    let candidate = |c: &Candidate| {
        GoldenValue::Map(vec![
            ("MatchScore", GoldenValue::Int(u64::from(c.match_score))),
            ("Label", GoldenValue::Bytes(c.label.clone())),
            ("Description", GoldenValue::Bytes(c.description.clone())),
            ("Annotation", GoldenValue::Bytes(c.annotation.clone())),
            (
                "MatchPositions",
                GoldenValue::List(
                    c.match_positions
                        .iter()
                        .map(|p| GoldenValue::Int(u64::from(*p)))
                        .collect(),
                ),
            ),
        ])
    };
    GoldenValue::Map(vec![
        ("Visible", GoldenValue::Int(1)),
        ("Mode", GoldenValue::Int(u64::from(panel.mode.to_wire()))),
        ("CursorPos", GoldenValue::Int(u64::from(panel.cursor_pos))),
        ("Prompt", GoldenValue::Bytes(panel.prompt.clone())),
        ("Input", GoldenValue::Bytes(panel.input.clone())),
        ("Context", GoldenValue::Bytes(panel.context.clone())),
        (
            "SelectedIndex",
            GoldenValue::Int(u64::from(panel.selected_index)),
        ),
        (
            "TotalCandidates",
            GoldenValue::Int(u64::from(panel.total_candidates)),
        ),
        (
            "Candidates",
            GoldenValue::List(panel.candidates.iter().map(candidate).collect()),
        ),
        ("Generation", GoldenValue::Int(u64::from(panel.generation))),
        (
            "CandidateIds",
            GoldenValue::List(
                panel
                    .candidate_ids
                    .iter()
                    .map(|id| GoldenValue::Bytes(id.clone()))
                    .collect(),
            ),
        ),
    ])
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A visible command line `:w` with one candidate `w` and its id, then the next command's opcode.
    fn one_candidate() -> Vec<u8> {
        let mut b = vec![1, 0, 0, 1, 1, b':', 0, 1, b'w', 0, 0, 0, 0, 0, 1, 0, 5];
        b.extend_from_slice(&[200, 0, 1, b'w', 0, 0, 0, 0, 1, 0, 0]);
        b.extend_from_slice(&[0, 0, 0, 9, 0, 1, b'w']);
        b.push(0x7F);
        b
    }

    #[test]
    fn decode_stops_where_size_does() {
        let bytes = one_candidate();
        let mut decoded = Cursor::new(&bytes);
        let value = decode(&mut decoded).expect("decodes");
        let mut sized = Cursor::new(&bytes);
        assert_eq!(size(&mut sized), Ok(()));
        assert_eq!(decoded.pos, sized.pos);
        assert_eq!(decoded.pos, bytes.len() - 1);
        let GuiMinibuffer::Visible(panel) = value else {
            panic!("visible");
        };
        assert_eq!(panel.mode, MinibufferMode::Command);
        assert_eq!(panel.cursor_pos, 1);
        assert_eq!(panel.total_candidates, 5);
        assert_eq!(panel.candidates[0].match_positions, vec![0]);
        assert_eq!(panel.generation, 9);
        assert_eq!(panel.candidate_ids, vec![b"w".to_vec()]);
    }

    #[test]
    fn the_reserved_mode_and_an_unknown_visible_byte_are_refused() {
        assert_eq!(
            decode(&mut Cursor::new(&[2])),
            Err(ErrorKind::UnknownEnumValue)
        );
        let mut bytes = one_candidate();
        bytes[1] = 9;
        let mut cursor = Cursor::new(&bytes);
        assert_eq!(decode(&mut cursor), Err(ErrorKind::UnknownEnumValue));
        assert_eq!(cursor.pos, 1);
    }

    #[test]
    fn a_candidate_count_past_the_bytes_left_is_refused() {
        let mut bytes = one_candidate();
        // candidate_count.
        bytes[13] = 0xFF;
        bytes[14] = 0xFF;
        assert_eq!(
            decode(&mut Cursor::new(&bytes)),
            Err(ErrorKind::CountExceedsWindow)
        );
    }
}
