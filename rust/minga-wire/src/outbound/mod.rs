//! Every message a frontend sends to the BEAM: the 23 `frontend_to_beam` opcodes, each a typed value that encodes to the bytes the BEAM's `decode_event/1` reads.
//!
//! `Outbound` has one variant per opcode. `gui_action` (0x07) carries a `GuiAction`, an enum with one variant per action kind, each holding only that kind's fields, so a caller cannot build an action with another kind's payload. `encode_outbound` appends one whole message to a buffer the caller owns, so the writer thread can reuse one allocation.
//!
//! The schema describes only the framing of these opcodes, not their fields, so every message here is hand-written and checked against `test/fixtures/protocol_golden/frontend_to_beam.json`, whose bytes the BEAM's real decoder read when the fixtures were built.
//!
//! Text fields are bytes (`Vec<u8>`): the BEAM reads some as raw bytes and rejects invalid UTF-8 in others, and that choice is not the wire crate's. A vocabulary the BEAM closes (it drops anything else) is an enum, a bounded newtype or a `char`, so a caller cannot build a payload the BEAM would drop. Fields the BEAM reads as a flag are `bool`. These fields stay raw integers, because the fixtures pin values outside the vocabulary (the BEAM maps them to a default or "unknown"): a mouse button and event type, `toggle_panel`'s panel, `frame_rejected`'s reason and disposition, a thermal state, a log level and the terminal report's fields. Bit sets (modifiers, flags) and the capability bytes also stay raw.
//!
//! An encoder checks only what the wire format can hold: a string or list longer than its length field allows, or a count over its width, is an `EncodeErrorKind::TooLarge` error, never a truncated or wrapped length. It does not check what the BEAM would refuse for meaning (a zero generation, say).

/// Runs a fallible write and returns its error from the enclosing function. It expands to the `match` the crate writes by hand elsewhere, so the provable subset sees the same control flow.
macro_rules! check {
    ($write:expr) => {
        match $write {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
    };
}

mod action;
mod frame;
mod input;

#[cfg(test)]
pub(crate) mod golden;

pub use action::*;
pub use frame::*;
pub use input::*;

use crate::codec::{EncodeError, EncodeErrorKind, TooLarge};
use crate::generated::opcodes;

/// One message a frontend sends to the BEAM.
#[derive(Clone, Debug, PartialEq)]
pub enum Outbound {
    KeyPress(KeyPress),
    Resize(Resize),
    Ready(Ready),
    MouseEvent(MouseEvent),
    CapabilitiesUpdated(CapabilitiesUpdated),
    PasteEvent(PasteEvent),
    GuiAction(GuiAction),
    RequestKeyframe(RequestKeyframe),
    ScrollBatch(ScrollBatch),
    FrameApplied(FrameApplied),
    FrameRejected(FrameRejected),
    WindowRefMiss(WindowRefMiss),
    ApplicationQuitRequest(ApplicationQuitRequest),
    ApplicationQuitDecision(ApplicationQuitDecision),
    OperationNativeResult(OperationNativeResult),
    NativePresentationObservation(NativePresentationObservation),
    EditorTextEvent(EditorTextEvent),
    TextPresentationState(TextPresentationState),
    HorizontalPan(HorizontalPan),
    InputBarrier(InputBarrier),
    LogMessage(LogMessage),
    TerminalReport(TerminalReport),
    FrontendForeground(FrontendForeground),
}

impl Outbound {
    /// The opcode byte this message starts with.
    pub fn opcode(&self) -> u8 {
        match self {
            Outbound::KeyPress(_) => opcodes::KEY_PRESS,
            Outbound::Resize(_) => opcodes::RESIZE,
            Outbound::Ready(_) => opcodes::READY,
            Outbound::MouseEvent(_) => opcodes::MOUSE_EVENT,
            Outbound::CapabilitiesUpdated(_) => opcodes::CAPABILITIES_UPDATED,
            Outbound::PasteEvent(_) => opcodes::PASTE_EVENT,
            Outbound::GuiAction(_) => opcodes::GUI_ACTION,
            Outbound::RequestKeyframe(_) => opcodes::REQUEST_KEYFRAME,
            Outbound::ScrollBatch(_) => opcodes::SCROLL_BATCH,
            Outbound::FrameApplied(_) => opcodes::FRAME_APPLIED,
            Outbound::FrameRejected(_) => opcodes::FRAME_REJECTED,
            Outbound::WindowRefMiss(_) => opcodes::WINDOW_REF_MISS,
            Outbound::ApplicationQuitRequest(_) => opcodes::APPLICATION_QUIT_REQUEST,
            Outbound::ApplicationQuitDecision(_) => opcodes::APPLICATION_QUIT_DECISION,
            Outbound::OperationNativeResult(_) => opcodes::OPERATION_NATIVE_RESULT,
            Outbound::NativePresentationObservation(_) => opcodes::NATIVE_PRESENTATION_OBSERVATION,
            Outbound::EditorTextEvent(_) => opcodes::EDITOR_TEXT_EVENT,
            Outbound::TextPresentationState(_) => opcodes::TEXT_PRESENTATION_STATE,
            Outbound::HorizontalPan(_) => opcodes::HORIZONTAL_PAN,
            Outbound::InputBarrier(_) => opcodes::INPUT_BARRIER,
            Outbound::LogMessage(_) => opcodes::LOG_MESSAGE,
            Outbound::TerminalReport(_) => opcodes::TERMINAL_REPORT,
            Outbound::FrontendForeground(_) => opcodes::FRONTEND_FOREGROUND,
        }
    }
}

/// Appends one whole message, opcode included, to `out`.
///
/// `out` is the caller's buffer and keeps its allocation. When the message does not fit its wire format the call returns `EncodeErrorKind::TooLarge` and `out` is cut back to the length it had on entry, so a failed message never leaves half a frame behind. `EncodeError::offset` is the output length when the encoder stopped.
pub fn encode_outbound(message: &Outbound, out: &mut Vec<u8>) -> Result<(), EncodeError> {
    let start = out.len();
    let opcode = message.opcode();
    out.push(opcode);
    let written = match message {
        Outbound::KeyPress(m) => m.encode(out),
        Outbound::Resize(m) => m.encode(out),
        Outbound::Ready(m) => m.encode(out),
        Outbound::MouseEvent(m) => m.encode(out),
        Outbound::CapabilitiesUpdated(m) => m.encode(out),
        Outbound::PasteEvent(m) => m.encode(out),
        Outbound::GuiAction(m) => m.encode(out),
        Outbound::RequestKeyframe(m) => m.encode(out),
        Outbound::ScrollBatch(m) => m.encode(out),
        Outbound::FrameApplied(m) => m.encode(out),
        Outbound::FrameRejected(m) => m.encode(out),
        Outbound::WindowRefMiss(m) => m.encode(out),
        Outbound::ApplicationQuitRequest(m) => m.encode(out),
        Outbound::ApplicationQuitDecision(m) => m.encode(out),
        Outbound::OperationNativeResult(m) => m.encode(out),
        Outbound::NativePresentationObservation(m) => m.encode(out),
        Outbound::EditorTextEvent(m) => m.encode(out),
        Outbound::TextPresentationState(m) => m.encode(out),
        Outbound::HorizontalPan(m) => m.encode(out),
        Outbound::InputBarrier(m) => m.encode(out),
        Outbound::LogMessage(m) => m.encode(out),
        Outbound::TerminalReport(m) => m.encode(out),
        Outbound::FrontendForeground(m) => m.encode(out),
    };
    match written {
        Ok(()) => Ok(()),
        Err(TooLarge) => {
            let offset = out.len();
            out.truncate(start);
            Err(EncodeError {
                opcode,
                offset,
                kind: EncodeErrorKind::TooLarge,
            })
        }
    }
}

/// Writes a list of string16 values behind a u16 count.
pub(crate) fn write_string16_list(out: &mut Vec<u8>, items: &[Vec<u8>]) -> Result<(), TooLarge> {
    check!(crate::codec::write_count_u16(out, items.len()));
    let mut index = 0;
    while index < items.len() {
        check!(crate::codec::write_string16(out, &items[index]));
        index += 1;
    }
    Ok(())
}

/// Appends a flag as the byte 0 or 1.
pub(crate) fn push_flag(out: &mut Vec<u8>, flag: bool) {
    match flag {
        true => out.push(1),
        false => out.push(0),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn paste(len: usize) -> Outbound {
        Outbound::PasteEvent(PasteEvent {
            text: vec![b'p'; len],
        })
    }

    #[test]
    fn a_string_at_its_length_limit_encodes_and_one_byte_more_is_an_error() {
        let mut out = Vec::new();
        assert_eq!(encode_outbound(&paste(0xFFFF), &mut out), Ok(()));
        assert_eq!(out.len(), 1 + 2 + 0xFFFF);
        assert_eq!(&out[..3], &[0x06, 0xFF, 0xFF]);

        let mut out = Vec::new();
        let error = encode_outbound(&paste(0x1_0000), &mut out).unwrap_err();
        assert_eq!(error.kind, EncodeErrorKind::TooLarge);
        assert_eq!(error.opcode, opcodes::PASTE_EVENT);
    }

    /// The install_output_drawer_action bytes match the `gui_action.install_output_drawer_action.*` fixtures in
    /// `test/fixtures/protocol_golden/frontend_to_beam.json`. The golden test still lists those fixtures as not encoded
    /// until the spec moves them, so this test proves the bytes meanwhile.
    #[test]
    fn install_output_drawer_actions_encode_to_the_documented_bytes() {
        let cases = [
            (
                7,
                InstallOutputDrawerCommand::Close,
                "078700000000000000070000000000",
            ),
            (
                7,
                InstallOutputDrawerCommand::Retry,
                "078700000000000000070100000000",
            ),
            (
                7,
                InstallOutputDrawerCommand::Select { line: 4 },
                "078700000000000000070200000004",
            ),
            (
                u64::MAX,
                InstallOutputDrawerCommand::Select { line: u32::MAX },
                "0787ffffffffffffffff02ffffffff",
            ),
        ];
        for (offer, command, hex) in cases {
            let mut out = Vec::new();
            let action =
                Outbound::GuiAction(GuiAction::InstallOutputDrawerAction { offer, command });
            encode_outbound(&action, &mut out).unwrap();
            let encoded: String = out.iter().map(|byte| format!("{byte:02x}")).collect();
            assert_eq!(encoded, hex);
        }
    }

    #[test]
    fn a_failed_message_leaves_the_callers_buffer_as_it_was() {
        let mut out = vec![0xAA, 0xBB];
        let message = Outbound::GuiAction(GuiAction::GitCommit {
            panel_id: 7,
            amend: false,
            message: vec![b'm'; 0x1_0000],
        });
        assert!(encode_outbound(&message, &mut out).is_err());
        assert_eq!(out, vec![0xAA, 0xBB]);
    }

    #[test]
    fn a_list_or_count_over_its_width_is_an_error() {
        let mut out = Vec::new();
        let too_many_features = Outbound::TerminalReport(TerminalReport {
            features: vec![
                TerminalFeatureReport {
                    feature: 1,
                    status: 1,
                    source: 1,
                };
                256
            ],
        });
        assert!(encode_outbound(&too_many_features, &mut out).is_err());
        assert!(out.is_empty());

        let too_many_paths = Outbound::GuiAction(GuiAction::DropFiles {
            drop_id: 1,
            target: DropTarget::Transcript,
            paths: vec![vec![b'x']; 0x1_0000],
        });
        assert!(encode_outbound(&too_many_paths, &mut out).is_err());
        assert!(out.is_empty());

        let long_key = Outbound::GuiAction(GuiAction::ConfigUpdate {
            key: vec![b'k'; 256],
            value: ConfigValue::Boolean(true),
        });
        assert!(encode_outbound(&long_key, &mut out).is_err());
        assert!(out.is_empty());
    }

    #[test]
    fn messages_append_to_the_buffer_the_caller_owns() {
        let mut out = Vec::with_capacity(64);
        let first = Outbound::InputBarrier(InputBarrier { input_seq: 42 });
        let second = Outbound::FrontendForeground(FrontendForeground { foreground: true });
        assert_eq!(encode_outbound(&first, &mut out), Ok(()));
        assert_eq!(encode_outbound(&second, &mut out), Ok(()));
        assert_eq!(out, vec![0x5E, 0, 0, 0, 42, 0x13, 1]);
        let capacity = out.capacity();
        out.clear();
        assert_eq!(encode_outbound(&first, &mut out), Ok(()));
        assert_eq!(out.capacity(), capacity);
    }

    #[test]
    fn text_that_is_not_utf8_encodes_unchanged() {
        let text = vec![b'b', 0xFF, 0xFE, 0xC0];
        let mut out = Vec::new();
        let message = Outbound::LogMessage(LogMessage {
            level: 2,
            message: text.clone(),
        });
        assert_eq!(encode_outbound(&message, &mut out), Ok(()));
        assert_eq!(out, vec![0x60, 2, 0, 4, b'b', 0xFF, 0xFE, 0xC0]);
    }
}
