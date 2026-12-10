//! Holds the crate to the cross-language golden fixtures that `MIX_ENV=test mix protocol.golden` writes from the BEAM's own encoders and decoders.
//!
//! - `test/fixtures/protocol_golden/manifest.json` holds schema-generated payload units, which run through the generated decoders, as the Go test does.
//! - `test/fixtures/protocol_golden/beam_to_frontend.json` holds whole commands for every `beam_to_frontend` opcode the BEAM sends, hand-written or generated, as the BEAM's encoder wrote them, with the values a decoder must read.
//! - `test/fixtures/protocol_golden/frontend_to_beam.json` holds whole commands for every `frontend_to_beam` opcode and `gui_action` kind, with the values an encoder is given and the bytes it must write, which the BEAM's decoder reads.
//!
//! This file holds only what a decoder or encoder ticket changes: the lists of fixtures that do not pass yet and one dispatch arm per message. The matcher, the fixture loaders and the tests live in `golden_tests/spec.rs`, which "Spec and code stay apart" treats as part of the golden spec: it may change with the fixtures, never with a decoder or encoder.

use crate::generated::command::Command;
use crate::generated::golden::{self, GoldenValue};
use crate::test_support::Json;

mod spec;

/// Fixtures whose decoder is not written yet, or does not yet read the whole command, by fixture name, from `manifest.json` and `beam_to_frontend.json`. They must fail; the test fails when one starts passing, so the ticket that lands a decoder adds its arm to `hand_golden` and removes its fixtures from this list.
pub(crate) const NOT_DECODED_YET: &[&str] = &[
    // BEGIN NOT_DECODED_YET
    // The schema reads only the visible byte of these custom-framed panels, so a visible command decodes 2 of its bytes (#5508).
    "gui_which_key.typical",
    "gui_which_key.empty_lists",
    "gui_which_key.multibyte_and_invalid_utf8",
    "gui_which_key.max_counts",
    "gui_minibuffer.typical",
    "gui_minibuffer.empty_lists",
    "gui_minibuffer.no_cursor",
    "gui_minibuffer.multibyte_and_invalid_utf8",
    "gui_minibuffer.max_counts",
    "gui_minibuffer.mode_command",
    "gui_minibuffer.mode_search_forward",
    "gui_minibuffer.mode_search_backward",
    "gui_minibuffer.mode_search_prompt",
    "gui_minibuffer.mode_eval",
    "gui_minibuffer.mode_substitute_confirm",
    "gui_minibuffer.mode_extension_confirm",
    "gui_minibuffer.mode_describe_key",
    "gui_minibuffer.mode_delete_confirm",
    "gui_minibuffer.mode_text_prompt",
    "gui_minibuffer.mode_review_confirm",
    "gui_hover_popup.typical",
    "gui_hover_popup.empty_lists",
    "gui_hover_popup.every_line_type",
    "gui_hover_popup.every_segment_style",
    "gui_hover_popup.multibyte_and_invalid_utf8",
    "gui_hover_popup.max_counts",
    "gui_signature_help.typical",
    "gui_signature_help.empty_lists",
    "gui_signature_help.multibyte_and_invalid_utf8",
    "gui_signature_help.max_counts",
    "gui_float_popup.typical",
    "gui_float_popup.empty_lists",
    "gui_float_popup.multibyte_and_invalid_utf8",
    "gui_float_popup.max_counts",
    // The schema describes only the start of these len16 payloads: notifications names the version byte `visible` and stops at the count, the edit timeline omits the generation and entry ids a visible timeline appends, and the extension overlay and panel stop at their counts (#5508).
    "gui_notifications.empty",
    "gui_notifications.typical",
    "gui_notifications.every_level",
    "gui_notifications.multibyte_and_invalid_utf8",
    "gui_notifications.max_counts",
    "gui_edit_timeline.typical",
    "gui_edit_timeline.empty_lists",
    "gui_edit_timeline.multibyte_and_invalid_utf8",
    "gui_edit_timeline.max_counts",
    "gui_extension_overlay.empty",
    "gui_extension_overlay.typical",
    "gui_extension_overlay.every_shape",
    "gui_extension_overlay.multibyte_and_invalid_utf8",
    "gui_extension_overlay.max_counts",
    "gui_extension_panel.empty",
    "gui_extension_panel.typical",
    "gui_extension_panel.every_block_kind",
    "gui_extension_panel.every_position_and_size",
    "gui_extension_panel.multibyte_and_invalid_utf8",
    "gui_extension_panel.max_counts",
    // END NOT_DECODED_YET
];

/// Fixtures in `frontend_to_beam.json` whose encoder is not written yet, by fixture name. The ticket that lands an encoder adds its arm to `encode_outbound` and removes its fixtures from this list.
const NOT_ENCODED_YET: &[&str] = &[
    // BEGIN NOT_ENCODED_YET
    "resize.text_inset",
    "ready.caps_v2_text_inset",
    // END NOT_ENCODED_YET
];

/// The golden value of a decoded command. A generated command's conversion is the generated `golden_gui_*` function beside its decoder. The ticket that writes a decoder adds an arm here that calls a conversion it writes beside the decoder, turning its struct into a `GoldenValue` keyed as its fixtures are. The conversion stays out of this file because "Spec and code stay apart" lets this file change together with the fixtures, and a conversion that changed with them could hide a decoder bug. The match has no wildcard, so a new `Command` variant does not compile until it has a conversion.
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
        Command::GuiWhichKey(m) => Some(golden::golden_gui_which_key(m)),
        Command::GuiCompletion(m) => Some(golden::golden_gui_completion(m)),
        Command::GuiGutterSep(m) => Some(golden::golden_gui_gutter_sep(m)),
        Command::GuiCursorline(m) => Some(golden::golden_gui_cursorline(m)),
        Command::GuiMinibuffer(m) => Some(golden::golden_gui_minibuffer(m)),
        Command::GuiHoverPopup(m) => Some(golden::golden_gui_hover_popup(m)),
        Command::GuiSignatureHelp(m) => Some(golden::golden_gui_signature_help(m)),
        Command::GuiFloatPopup(m) => Some(golden::golden_gui_float_popup(m)),
        Command::GuiGitStatus(m) => Some(golden::golden_gui_git_status(m)),
        Command::GuiNotifications(m) => Some(golden::golden_gui_notifications(m)),
        Command::GuiEditTimeline(m) => Some(golden::golden_gui_edit_timeline(m)),
        Command::GuiExtensionOverlay(m) => Some(golden::golden_gui_extension_overlay(m)),
        Command::GuiExtensionPanel(m) => Some(golden::golden_gui_extension_panel(m)),
        Command::GuiSearchState(m) => Some(golden::golden_gui_search_state(m)),
        Command::GuiFocusOwner(m) => Some(golden::golden_gui_focus_owner(m)),
        Command::GuiTasksDrawer(m) => Some(golden::golden_gui_tasks_drawer(m)),
        Command::GuiAgentQueue(m) => Some(golden::golden_gui_agent_queue(m)),
        Command::GuiSubagentPeek(m) => Some(golden::golden_gui_subagent_peek(m)),
        Command::GuiActMenu(m) => Some(golden::golden_gui_act_menu(m)),
        Command::GuiDiagnosticsDrawer(m) => Some(golden::golden_gui_diagnostics_drawer(m)),
        Command::GuiOutputDrawer(m) => Some(golden::golden_gui_output_drawer(m)),
        Command::GuiQuickfixDrawer(m) => Some(golden::golden_gui_quickfix_drawer(m)),
        Command::GuiTaskReview(m) => Some(golden::golden_gui_task_review(m)),
        Command::GuiPicker(m) => Some(golden::golden_gui_picker(m)),
        Command::GuiGutter(m) => Some(golden::golden_gui_gutter(m)),
        Command::GuiSurfaceLayout(m) => Some(golden::golden_gui_surface_layout(m)),
    }
}

/// The bytes the crate's encoder writes for one `frontend_to_beam.json` fixture's expected values, or `None` while that encoder is not written. The ticket that writes an encoder adds an arm here, keyed by the fixture's `message` (and `action` for a `gui_action`), that calls a conversion it writes beside the encoder to build its value from `expected`, then encodes it.
fn encode_outbound(fixture: &Json) -> Option<Vec<u8>> {
    crate::outbound::golden::encode_fixture(fixture)
}

/// Every fixture in `beam_to_frontend.json` except the ones `NOT_DECODED_YET` lists. The decoders' own tests (cut, corrupted and hand-built input) read the fixtures through this, so a PR that changes a BEAM encoder, regenerates the fixtures and lists the ones the Rust decoder cannot read yet does not fail those tests while the decoder catches up in a later PR.
pub(crate) fn decoded_inbound_fixtures() -> Vec<Json> {
    without_listed(inbound_fixtures(), NOT_DECODED_YET)
}

/// Every fixture in `beam_to_frontend.json`.
fn inbound_fixtures() -> Vec<Json> {
    let path = crate::test_support::repo_root()
        .join("test/fixtures/protocol_golden/beam_to_frontend.json");
    let text = std::fs::read_to_string(&path).expect("read beam_to_frontend.json");
    crate::test_support::parse_json(&text)
        .expect("parse beam_to_frontend.json")
        .as_array()
        .expect("a list of fixtures")
        .to_vec()
}

/// `fixtures` without the ones whose name is in `listed`.
fn without_listed(fixtures: Vec<Json>, listed: &[&str]) -> Vec<Json> {
    fixtures
        .into_iter()
        .filter(|f| {
            f.get("name")
                .and_then(Json::as_str)
                .is_none_or(|name| !listed.contains(&name))
        })
        .collect()
}

/// `beam_to_frontend` opcodes the BEAM never sends, so they have no fixture by design: `gui_cursorline` (0x7A), as in `@never_sent` in `test/minga/protocol/golden_messages_test.exs`.
const NEVER_SENT: &[u8] = &[crate::generated::opcodes::GUI_CURSORLINE];

/// Opcodes whose every fixture is still in `NOT_DECODED_YET`: `gui_notifications`, `gui_extension_overlay` and `gui_extension_panel`. The ticket that decodes them (#5509) empties the list, and the test below fails if an opcode listed here already has a compared fixture, so that ticket cannot leave this list behind.
const NO_COMPARED_FIXTURE_YET: &[u8] = &[
    crate::generated::opcodes::GUI_NOTIFICATIONS,
    crate::generated::opcodes::GUI_EXTENSION_OVERLAY,
    crate::generated::opcodes::GUI_EXTENSION_PANEL,
];

/// The opcodes with at least one fixture that is compared, from the generated `BEAM_TO_FRONTEND` table, which lists every opcode the crate decodes. A fixture listed in `NOT_DECODED_YET` is not compared.
fn opcodes_without_a_compared_fixture(fixtures: &[Json], not_decoded_yet: &[&str]) -> Vec<u8> {
    crate::generated::opcodes::BEAM_TO_FRONTEND
        .iter()
        .copied()
        .filter(|op| !NEVER_SENT.contains(op))
        .filter(|op| {
            !fixtures.iter().any(|f| {
                f.get("opcode").and_then(Json::as_u64) == Some(u64::from(*op))
                    && f.get("name")
                        .and_then(Json::as_str)
                        .is_some_and(|name| !not_decoded_yet.contains(&name))
            })
        })
        .collect()
}

/// Every `beam_to_frontend` opcode the crate decodes, except the ones the BEAM never sends, has a fixture that is compared with its decoded value.
#[test]
fn every_beam_to_frontend_opcode_has_a_compared_fixture() {
    let fixtures = inbound_fixtures();
    let missing = opcodes_without_a_compared_fixture(&fixtures, NOT_DECODED_YET);
    let unexpected: Vec<u8> = missing
        .iter()
        .copied()
        .filter(|op| !NO_COMPARED_FIXTURE_YET.contains(op))
        .collect();
    let stale: Vec<u8> = NO_COMPARED_FIXTURE_YET
        .iter()
        .copied()
        .filter(|op| !missing.contains(op))
        .collect();
    assert!(
        unexpected.is_empty(),
        "opcodes with no compared fixture: {unexpected:#04x?}"
    );
    assert!(
        stale.is_empty(),
        "opcodes now compared, remove them from NO_COMPARED_FIXTURE_YET: {stale:#04x?}"
    );
}

/// A fixture the list names is left out and one it does not name is kept, so a decoder test never sees a fixture listed as not decoded yet.
#[test]
fn listed_fixtures_are_left_out_of_the_decoded_fixtures() {
    let fixture = |name: &str| Json::Object(vec![("name".into(), Json::String(name.into()))]);
    let kept = without_listed(
        vec![
            fixture("gui_agent_chat.listed"),
            fixture("gui_agent_chat.kept"),
        ],
        &["gui_agent_chat.listed"],
    );
    assert_eq!(kept, vec![fixture("gui_agent_chat.kept")]);
}
