//! Holds the crate to the cross-language golden fixtures that `MIX_ENV=test mix protocol.golden` writes from the BEAM's own encoders and decoders.
//!
//! - `test/fixtures/protocol_golden/manifest.json` holds schema-generated payload units, which run through the generated decoders, as the Go test does.
//! - `test/fixtures/protocol_golden/beam_to_frontend.json` holds whole commands for every hand-written `beam_to_frontend` opcode, as the BEAM's encoder wrote them, with the values a decoder must read.
//! - `test/fixtures/protocol_golden/frontend_to_beam.json` holds whole commands for every `frontend_to_beam` opcode and `gui_action` kind, with the values an encoder is given and the bytes it must write, which the BEAM's decoder reads.
//!
//! This file holds only what a decoder or encoder ticket changes: the lists of fixtures that do not pass yet and one dispatch arm per message. The matcher, the fixture loaders and the tests live in `golden_tests/spec.rs`, which "Spec and code stay apart" treats as part of the golden spec: it may change with the fixtures, never with a decoder or encoder.

use crate::generated::command::Command;
use crate::generated::golden::GoldenValue;
use crate::test_support::Json;

mod spec;

/// Fixtures whose decoder is not written yet, by fixture name, from `manifest.json` and `beam_to_frontend.json`. They must fail; the test fails when one starts passing, so the ticket that lands a decoder adds its arm to `hand_golden` and removes its fixtures from this list.
const NOT_DECODED_YET: &[&str] = &[
    // BEGIN NOT_DECODED_YET
    // END NOT_DECODED_YET
];

/// Fixtures in `frontend_to_beam.json` whose encoder is not written yet, by fixture name. The ticket that lands an encoder adds its arm to `encode_outbound` and removes its fixtures from this list.
const NOT_ENCODED_YET: &[&str] = &[
    // BEGIN NOT_ENCODED_YET
    "resize.text_inset",
    "ready.caps_v2_text_inset",
    // END NOT_ENCODED_YET
];

/// The golden value of a decoded hand-written command, or `None` while its decoder is not written. The ticket that writes a decoder adds an arm here that calls a conversion it writes beside the decoder, turning its struct into a `GoldenValue` keyed as its fixtures are. The conversion stays out of this file because "Spec and code stay apart" lets this file change together with the fixtures, and a conversion that changed with them could hide a decoder bug.
fn hand_golden(command: &Command) -> Option<GoldenValue> {
    match command {
        Command::BeginFrame(m) => Some(m.golden()),
        Command::CommitFrame(m) => Some(m.golden()),
        Command::RendererShutdown(m) => Some(m.golden()),
        Command::SetCursorShape(m) => Some(m.golden()),
        Command::SetTitle(m) => Some(m.golden()),
        Command::SetWindowBg(m) => Some(m.golden()),
        Command::ProtocolError(m) => Some(m.golden()),
        Command::SetLinkCursor(m) => Some(m.golden()),
        Command::ApplicationQuitResponse(m) => Some(m.golden()),
        Command::PresentationTarget(m) => Some(m.golden()),
        Command::PresentationOperation(m) => Some(m.golden()),
        Command::SetFont(m) => Some(m.golden()),
        Command::SetFontFallback(m) => Some(m.golden()),
        Command::RegisterFont(m) => Some(m.golden()),
        Command::AgentDesktopNotification(m) => Some(m.golden()),
        Command::GuiTheme(m) => Some(m.golden()),
        Command::GuiRequest(m) => Some(m.golden()),
        Command::ClipboardWrite(m) => Some(m.golden()),
        Command::GuiLineSpacing(m) => Some(m.golden()),
        Command::GuiCursorAnimation(m) => Some(m.golden()),
        Command::GuiConfigState(m) => Some(m.golden()),
        Command::GuiExtensionRuntime(m) => Some(m.golden()),
        Command::GuiTextPresentation(m) => Some(m.golden()),
        Command::GuiMenuBar(m) => Some(m.golden()),
        Command::GuiFileLocationAction(m) => Some(m.golden()),
        Command::GuiDropResult(m) => Some(m.golden()),
        Command::GuiWindowContent(message) => Some(message.golden_value()),
        Command::GuiWindowViewportDelta(message) => Some(message.golden_value()),
        Command::GuiWindowRowsDelta(message) => Some(message.golden_value()),
        Command::GuiAgentChat(chat) => Some(crate::hand::gui_agent_chat::golden(chat)),
        Command::GuiAgentTranscript(transcript) => {
            Some(crate::hand::gui_agent_transcript::golden(transcript))
        }
        Command::GuiSubagentPeekTranscript(transcript) => Some(
            crate::hand::gui_subagent_peek_transcript::golden(transcript),
        ),
        Command::GuiAgentHelp(v) => Some(crate::hand::gui_agent_help::golden(v)),
        Command::GuiCompletionSelection(v) => {
            Some(crate::hand::gui_completion_selection::golden(v))
        }
        Command::GuiEmptyState(v) => Some(crate::hand::gui_empty_state::golden(v)),
        Command::GuiFileTree(v) => Some(crate::hand::gui_file_tree::golden(v)),
        Command::GuiFileTreeSelection(v) => Some(crate::hand::gui_file_tree_selection::golden(v)),
        Command::GuiHoverAction(v) => Some(crate::hand::gui_hover_action::golden(v)),
        Command::GuiIndentGuides(v) => Some(crate::hand::gui_indent_guides::golden(v)),
        Command::GuiObservatory(v) => Some(crate::hand::gui_observatory::golden(v)),
        Command::GuiPickerPreview(v) => Some(crate::hand::gui_picker_preview::golden(v)),
        Command::GuiPickerSelection(v) => Some(crate::hand::gui_picker_selection::golden(v)),
        Command::GuiResidentSemantics(v) => Some(crate::hand::gui_resident_semantics::golden(v)),
        Command::GuiSidebars(v) => Some(crate::hand::gui_sidebars::golden(v)),
        Command::GuiSplitSeparators(v) => Some(crate::hand::gui_split_separators::golden(v)),
        Command::GuiStatusBar(v) => Some(crate::hand::gui_status_bar::golden(v)),
        Command::GuiWindowOverlayDelta(v) => Some(crate::hand::gui_window_overlay_delta::golden(v)),
        _ => None,
    }
}

/// The bytes the crate's encoder writes for one `frontend_to_beam.json` fixture's expected values, or `None` while that encoder is not written. The ticket that writes an encoder adds an arm here, keyed by the fixture's `message` (and `action` for a `gui_action`), that calls a conversion it writes beside the encoder to build its value from `expected`, then encodes it.
fn encode_outbound(fixture: &Json) -> Option<Vec<u8>> {
    crate::outbound::golden::encode_fixture(fixture)
}
