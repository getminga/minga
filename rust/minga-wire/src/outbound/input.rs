//! Input and handshake messages: keys, mouse, paste, resize, `ready`, capabilities, text events, logging and the terminal report.

use std::num::NonZeroU64;

use super::push_flag;
use crate::codec::{TooLarge, write_count_u8, write_string16, write_u16, write_u32, write_u64};

/// `key_press` (0x01): a key, with the offer it answers when one is outstanding.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct KeyPress {
    pub codepoint: char,
    pub modifiers: u8,
    pub seq: u32,
    /// The offer this key answers. It is written as a trailing u64; `None` writes the shorter message.
    pub offer: Option<NonZeroU64>,
}

impl KeyPress {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        write_u32(out, self.codepoint as u32);
        out.push(self.modifiers);
        write_u32(out, self.seq);
        if let Some(offer) = self.offer {
            write_u64(out, offer.get());
        }
        Ok(())
    }
}

/// `resize` (0x02): the window's size in cells.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Resize {
    pub width: u16,
    pub height: u16,
    /// The columns at the end of every editor pane's text area that the frontend's gutter margins cover. `None` writes the shorter message.
    pub text_inset: Option<u8>,
}

impl Resize {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        write_u16(out, self.width);
        write_u16(out, self.height);
        if let Some(text_inset) = self.text_inset {
            out.push(text_inset);
        }
        Ok(())
    }
}

/// The capabilities format 3 adds after format 2's twenty bytes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CapabilitiesV3 {
    pub platform: u8,
    pub presentation_boundary: u8,
    pub focus_evidence: u8,
}

/// What a frontend tells the BEAM it can do. Format 2 is the first twenty bytes; a `v3` extension makes it format 3.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Capabilities {
    pub frontend_type: u8,
    pub color_depth: u8,
    pub unicode_width: u8,
    pub image_support: u8,
    pub float_support: u8,
    pub text_rendering: u8,
    pub semantic_ui: u8,
    pub resource_policy_version: u8,
    pub max_frame_bytes: u32,
    pub max_frame_commands: u32,
    pub max_window_rows: u32,
    /// `Some` writes capabilities format 3 (23 bytes); `None` writes format 2 (20 bytes).
    pub v3: Option<CapabilitiesV3>,
}

impl Capabilities {
    /// The `caps_version` byte this value writes.
    pub fn caps_version(&self) -> u8 {
        match self.v3 {
            Some(_) => 3,
            None => 2,
        }
    }

    /// Writes `caps_version`, `caps_len` and the capability bytes.
    pub(crate) fn encode(&self, out: &mut Vec<u8>) {
        out.push(self.caps_version());
        match self.v3 {
            Some(_) => out.push(23),
            None => out.push(20),
        }
        out.push(self.frontend_type);
        out.push(self.color_depth);
        out.push(self.unicode_width);
        out.push(self.image_support);
        out.push(self.float_support);
        out.push(self.text_rendering);
        out.push(self.semantic_ui);
        out.push(self.resource_policy_version);
        write_u32(out, self.max_frame_bytes);
        write_u32(out, self.max_frame_commands);
        write_u32(out, self.max_window_rows);
        if let Some(v3) = &self.v3 {
            out.push(v3.platform);
            out.push(v3.presentation_boundary);
            out.push(v3.focus_evidence);
        }
    }
}

/// The shapes of `ready` the BEAM decodes. A running frontend sends `Versioned`; the others exist so the BEAM's rejection of them stays testable.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ReadyBody {
    /// Width and height only. The BEAM treats it as protocol version 0 and rejects it.
    Short,
    /// Capabilities without the protocol version tail. Also rejected as version 0.
    Unversioned(Capabilities),
    /// Capabilities followed by the protocol version the frontend was built against, and the text inset when the frontend reports one.
    Versioned {
        capabilities: Capabilities,
        protocol_version: u16,
        /// The columns the frontend's gutter margins cover, as in `Resize`. `None` writes the shorter message.
        text_inset: Option<u8>,
    },
    /// Capabilities followed by protocol version, text inset, and echoed connection epoch (`reset_probe`).
    VersionedWithEpoch {
        capabilities: Capabilities,
        protocol_version: u16,
        text_inset: u8,
        conn_epoch: u32,
    },
}

/// `ready` (0x03): the frontend is initialized.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Ready {
    pub width: u16,
    pub height: u16,
    pub body: ReadyBody,
}

impl Ready {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        write_u16(out, self.width);
        write_u16(out, self.height);
        match &self.body {
            ReadyBody::Short => {}
            ReadyBody::Unversioned(capabilities) => capabilities.encode(out),
            ReadyBody::Versioned {
                capabilities,
                protocol_version,
                text_inset,
            } => {
                capabilities.encode(out);
                write_u16(out, *protocol_version);
                if let Some(text_inset) = text_inset {
                    out.push(*text_inset);
                }
            }
            ReadyBody::VersionedWithEpoch {
                capabilities,
                protocol_version,
                text_inset,
                conn_epoch,
            } => {
                capabilities.encode(out);
                write_u16(out, *protocol_version);
                out.push(*text_inset);
                write_u32(out, *conn_epoch);
            }
        }
        Ok(())
    }
}

/// `mouse_event` (0x04). `row` and `col` are signed so a pointer outside the window can be reported.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MouseEvent {
    pub row: i16,
    pub col: i16,
    pub button: u8,
    pub modifiers: u8,
    pub event_type: u8,
    pub click_count: u8,
}

impl MouseEvent {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        write_u16(out, self.row as u16);
        write_u16(out, self.col as u16);
        out.push(self.button);
        out.push(self.modifiers);
        out.push(self.event_type);
        out.push(self.click_count);
        Ok(())
    }
}

/// `capabilities_updated` (0x05): capabilities detected after `ready`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CapabilitiesUpdated {
    pub capabilities: Capabilities,
}

impl CapabilitiesUpdated {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        self.capabilities.encode(out);
        Ok(())
    }
}

/// `paste_event` (0x06): pasted text, at most 65,535 bytes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PasteEvent {
    pub text: Vec<u8>,
}

impl PasteEvent {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        write_string16(out, &self.text)
    }
}

/// `editor_text_event` (0x1E): pointer input on the editor text, naming the presentation and row the frontend drew.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EditorTextEvent {
    pub window_id: u16,
    pub presentation_id: u64,
    pub row_index: u32,
    pub row_id: u64,
    pub utf16_offset: u32,
    pub button: u8,
    pub modifiers: u8,
    pub event_type: u8,
    pub click_count: u8,
    pub scroll_x: i8,
    pub scroll_y: i8,
    pub anchor_row: u16,
    pub anchor_col: u16,
    /// 65,535 when the frontend has no terminal caret row to report.
    pub terminal_caret_row: u16,
}

impl EditorTextEvent {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        write_u16(out, self.window_id);
        write_u64(out, self.presentation_id);
        write_u32(out, self.row_index);
        write_u64(out, self.row_id);
        write_u32(out, self.utf16_offset);
        out.push(self.button);
        out.push(self.modifiers);
        out.push(self.event_type);
        out.push(self.click_count);
        out.push(self.scroll_x as u8);
        out.push(self.scroll_y as u8);
        write_u16(out, self.anchor_row);
        write_u16(out, self.anchor_col);
        write_u16(out, self.terminal_caret_row);
        Ok(())
    }
}

/// What a text presentation's lifetime signal says.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PresentationLifetime {
    /// Discards an unused candidate.
    Discarded,
    /// Activates the presentation used by later editor text input.
    Active,
}

/// `text_presentation_state` (0x1F): a durable, ordered lifetime signal for a presentation.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TextPresentationState {
    pub window_id: u16,
    pub presentation_id: u64,
    pub state: PresentationLifetime,
}

impl TextPresentationState {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        write_u16(out, self.window_id);
        write_u64(out, self.presentation_id);
        match self.state {
            PresentationLifetime::Discarded => out.push(0),
            PresentationLifetime::Active => out.push(1),
        }
        Ok(())
    }
}

/// The direction of a scroll batch.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ScrollDirection {
    Down,
    Up,
}

/// `scroll_batch` (0x09): versioned, anchored vertical displacement in display rows.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ScrollBatch {
    pub window_id: u16,
    pub flags: u8,
    pub delta_rows: i16,
    pub direction: ScrollDirection,
    pub seq: u32,
    pub anchor_line: u32,
    pub anchor_offset: u16,
    pub buffer_sequence: u64,
    /// An opaque ordered token the frontend echoes from the last committed scroll presentation, compared and never computed on.
    pub authoritative_scroll_seq: u64,
    pub fold_generation: u32,
    /// The content epoch of the window content the frontend scrolled, 0 when it has none.
    pub content_epoch: u32,
}

impl ScrollBatch {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        write_u16(out, self.window_id);
        out.push(self.flags);
        write_u16(out, self.delta_rows as u16);
        match self.direction {
            ScrollDirection::Down => out.push(0),
            ScrollDirection::Up => out.push(1),
        }
        write_u32(out, self.seq);
        write_u32(out, self.anchor_line);
        write_u16(out, self.anchor_offset);
        write_u64(out, self.buffer_sequence);
        write_authoritative_scroll_seq(out, self.authoritative_scroll_seq);
        write_u32(out, self.fold_generation);
        write_u32(out, self.content_epoch);
        Ok(())
    }
}

/// The first protocol version whose `scroll_batch` carries the token as a u64.
const WIDE_SCROLL_TOKEN_VERSION: u16 = 117;

/// Writes the token at the width the compiled protocol version uses: u64 from version 117, u32 before it. Before 117 the BEAM only issues values that fit u32, and a larger one is written as `u32::MAX` so it can never read as an older token. The generated version constant decides, so the schema change that moves to 117 changes these bytes with no edit here; the narrow branch goes away once 117 has landed.
fn write_authoritative_scroll_seq(out: &mut Vec<u8>, token: u64) {
    if crate::generated::opcodes::PROTOCOL_VERSION >= WIDE_SCROLL_TOKEN_VERSION {
        write_u64(out, token);
    } else {
        match u32::try_from(token) {
            Ok(narrow) => write_u32(out, narrow),
            Err(_) => write_u32(out, u32::MAX),
        }
    }
}

/// `horizontal_pan` (0x12): signed display columns for one pane, with the intent sequence it echoes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HorizontalPan {
    pub window_id: u16,
    pub delta_columns: i16,
    pub input_seq: u32,
}

impl HorizontalPan {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        write_u16(out, self.window_id);
        write_u16(out, self.delta_columns as u16);
        write_u32(out, self.input_seq);
        Ok(())
    }
}

/// `input_barrier` (0x5E): the BEAM answers after it has handled every event sent before this one.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InputBarrier {
    pub input_seq: u32,
}

impl InputBarrier {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        write_u32(out, self.input_seq);
        Ok(())
    }
}

/// `frontend_foreground` (0x13): whether the frontend is in the foreground.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FrontendForeground {
    pub foreground: bool,
}

impl FrontendForeground {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        push_flag(out, self.foreground);
        Ok(())
    }
}

/// `log_message` (0x60): a log line for the BEAM's log. `level` is 0 error, 1 warn, 2 info, 3 debug.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LogMessage {
    pub level: u8,
    pub message: Vec<u8>,
}

impl LogMessage {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        out.push(self.level);
        write_string16(out, &self.message)
    }
}

/// One entry of a terminal report: a feature, whether the terminal has it and how the frontend knows.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TerminalFeatureReport {
    pub feature: u8,
    pub status: u8,
    pub source: u8,
}

/// `terminal_report` (0x62): a complete snapshot of the host terminal's features, at most 255 entries.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TerminalReport {
    pub features: Vec<TerminalFeatureReport>,
}

impl TerminalReport {
    pub(crate) fn encode(&self, out: &mut Vec<u8>) -> Result<(), TooLarge> {
        // The body is length-prefixed with a u16; patch it once the entries are written.
        let length_at = out.len();
        write_u16(out, 0);
        check!(write_count_u8(out, self.features.len()));
        let mut index = 0;
        while index < self.features.len() {
            let entry = &self.features[index];
            out.push(entry.feature);
            out.push(entry.status);
            out.push(entry.source);
            index += 1;
        }
        crate::codec::patch_len16(out, length_at)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ready_versioned_with_epoch_appends_text_inset_and_conn_epoch() {
        let ready = Ready {
            width: 120,
            height: 40,
            body: ReadyBody::VersionedWithEpoch {
                capabilities: Capabilities {
                    frontend_type: 1,
                    color_depth: 2,
                    unicode_width: 1,
                    image_support: 0,
                    float_support: 1,
                    text_rendering: 1,
                    semantic_ui: 1,
                    resource_policy_version: 1,
                    max_frame_bytes: 64 * 1024 * 1024,
                    max_frame_commands: 131_072,
                    max_window_rows: 131_072,
                    v3: None,
                },
                protocol_version: crate::generated::opcodes::PROTOCOL_VERSION,
                text_inset: 3,
                conn_epoch: 0x0102_0304,
            },
        };
        let mut out = Vec::new();
        ready.encode(&mut out).unwrap();
        let [ver_hi, ver_lo] = crate::generated::opcodes::PROTOCOL_VERSION.to_be_bytes();
        assert_eq!(out.len(), 33);
        assert_eq!(&out[0..4], &[0, 120, 0, 40]);
        assert_eq!(&out[out.len() - 7..], &[ver_hi, ver_lo, 3, 1, 2, 3, 4]);
    }
}
