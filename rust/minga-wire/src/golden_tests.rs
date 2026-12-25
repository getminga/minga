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
    // END NOT_DECODED_YET
];

/// Fixtures whose wire bytes already decode whole (so decoder cut and corruption tests exercise every body), while their hand golden conversion does not yet produce every value their `expected` map holds. They must fail value comparison; the test fails when one starts passing, so the change that completes the conversion removes it from this list.
pub(crate) const NOT_VALUE_COMPARED_YET: &[&str] = &[];

/// Fixtures in `frontend_to_beam.json` whose encoder is not written yet, by fixture name. The ticket that lands an encoder adds its arm to `encode_outbound` and removes its fixtures from this list.
const NOT_ENCODED_YET: &[&str] = &[
    // BEGIN NOT_ENCODED_YET
    "gui_action.empty_state_composer_change.empty",
    "gui_action.empty_state_composer_change.typical",
    "gui_action.empty_state_composer_focus.blur",
    "gui_action.empty_state_composer_focus.focus",
    "gui_action.empty_state_composer_insert_newline.empty",
    "gui_action.empty_state_composer_submit.empty",
    "gui_action.empty_state_pick_model.empty",
    "gui_action.empty_state_review.empty",
    "gui_action.extension_panel_action.index_context",
    "gui_action.extension_panel_action.no_context",
    "gui_action.extension_panel_action.node_context",
    "gui_action.float_popup_dismiss.empty",
    "gui_action.hover_focus.typical",
    "gui_action.hover_open_action.actions",
    "gui_action.hover_open_action.close",
    "gui_action.hover_open_action.copy",
    "gui_action.hover_open_action.focus",
    "gui_action.hover_open_action.link",
    "gui_action.hover_open_action.open",
    "gui_action.install_output_drawer_action.close",
    "gui_action.install_output_drawer_action.retry",
    "gui_action.install_output_drawer_action.select",
    "gui_action.install_output_drawer_action.select_limits",
    "gui_action.new_project_modal_cancel.empty",
    "gui_action.new_project_modal_change.empty",
    "gui_action.new_project_modal_change.typical",
    "gui_action.new_project_modal_submit.empty",
    "gui_action.observatory_inspect.typical",
    "gui_action.onboarding_ai_input_focus.blur",
    "gui_action.onboarding_ai_input_focus.focus",
    "gui_action.onboarding_api_key_delete.typical",
    "gui_action.onboarding_api_key_save.typical",
    "gui_action.onboarding_back.empty",
    "gui_action.onboarding_cancel.empty",
    "gui_action.onboarding_copy_config_preview.empty",
    "gui_action.onboarding_custom_font_change.empty",
    "gui_action.onboarding_custom_font_change.typical",
    "gui_action.onboarding_custom_font_focus.blur",
    "gui_action.onboarding_custom_font_focus.focus",
    "gui_action.onboarding_finish.empty",
    "gui_action.onboarding_gateway_discard_draft.empty",
    "gui_action.onboarding_gateway_toggle.collapse",
    "gui_action.onboarding_gateway_toggle.expand",
    "gui_action.onboarding_gateway_update.clear_token",
    "gui_action.onboarding_gateway_update.remove_manual_model",
    "gui_action.onboarding_gateway_update.set_base_url",
    "gui_action.onboarding_gateway_update.set_name",
    "gui_action.onboarding_gateway_update.set_token",
    "gui_action.onboarding_gateway_update.toggle_model",
    "gui_action.onboarding_gateway_update.upsert_manual_model",
    "gui_action.onboarding_gateway_verify.empty",
    "gui_action.onboarding_next.empty",
    "gui_action.onboarding_oauth_cancel.empty",
    "gui_action.onboarding_oauth_sign_out.empty",
    "gui_action.onboarding_oauth_start.empty",
    "gui_action.onboarding_open_home.empty",
    "gui_action.onboarding_retry_failed.empty",
    "gui_action.onboarding_select_step.appearance",
    "gui_action.onboarding_select_step.keys",
    "gui_action.onboarding_set_apple_intelligence.off",
    "gui_action.onboarding_set_apple_intelligence.on",
    "gui_action.onboarding_set_available_fonts.empty",
    "gui_action.onboarding_set_available_fonts.typical",
    "gui_action.onboarding_set_editing_model.cua",
    "gui_action.onboarding_set_editing_model.vim",
    "gui_action.onboarding_set_font_family.custom",
    "gui_action.onboarding_set_font_family.typical",
    "gui_action.onboarding_set_font_ligatures.off",
    "gui_action.onboarding_set_font_ligatures.on",
    "gui_action.onboarding_set_font_size.max",
    "gui_action.onboarding_set_font_size.min",
    "gui_action.onboarding_set_font_size.typical",
    "gui_action.onboarding_set_theme.typical",
    "gui_action.onboarding_skip.empty",
    "gui_action.onboarding_toggle_ai_plugin.add",
    "gui_action.onboarding_toggle_ai_plugin.remove",
    "gui_action.output_drawer_action.close",
    "gui_action.output_drawer_action.follow_latest",
    "gui_action.output_drawer_action.observe_viewport",
    "gui_action.output_drawer_action.open_levels",
    "gui_action.output_drawer_action.open_query",
    "gui_action.output_drawer_action.open_subsystems",
    "gui_action.output_drawer_action.reset_filters",
    "gui_action.output_drawer_action.resize",
    "gui_action.output_drawer_action.scroll_away",
    "gui_action.output_drawer_action.select",
    "gui_action.output_drawer_action.set_query",
    "gui_action.output_drawer_action.toggle_level",
    "gui_action.output_drawer_action.toggle_subsystem",
    "gui_action.output_drawer_action.visit",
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
        Command::GuiWhichKeyPanel(m) => Some(golden::golden_gui_which_key_panel(m)),
        Command::GuiAgentTranscriptDetails(m) => {
            Some(golden::golden_gui_agent_transcript_details(m))
        }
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
        Command::GuiWhichKey(v) => Some(crate::hand::gui_which_key::golden(v)),
        Command::GuiCompletion(m) => Some(golden::golden_gui_completion(m)),
        Command::GuiGutterSep(m) => Some(golden::golden_gui_gutter_sep(m)),
        Command::GuiCursorline(m) => Some(golden::golden_gui_cursorline(m)),
        Command::GuiMinibuffer(v) => Some(crate::hand::gui_minibuffer::golden(v)),
        Command::GuiHoverPopup(v) => Some(crate::hand::gui_hover_popup::golden(v)),
        Command::GuiSignatureHelp(v) => Some(crate::hand::gui_signature_help::golden(v)),
        Command::GuiFloatPopup(v) => Some(crate::hand::gui_float_popup::golden(v)),
        Command::GuiGitStatus(m) => Some(golden::golden_gui_git_status(m)),
        Command::GuiNotifications(m) => Some(golden::golden_gui_notifications(m)),
        Command::GuiEditTimeline(v) => Some(crate::hand::gui_edit_timeline::golden(v)),
        Command::GuiExtensionOverlay(m) => Some(golden::golden_gui_extension_overlay(m)),
        Command::GuiExtensionPanel(v) => Some(crate::hand::gui_extension_panel::golden(v)),
        Command::GuiSearchState(m) => Some(golden::golden_gui_search_state(m)),
        Command::GuiFocusOwner(m) => Some(golden::golden_gui_focus_owner(m)),
        Command::GuiTasksDrawer(m) => Some(golden::golden_gui_tasks_drawer(m)),
        Command::GuiAgentQueue(m) => Some(golden::golden_gui_agent_queue(m)),
        Command::GuiSubagentPeek(m) => Some(golden::golden_gui_subagent_peek(m)),
        Command::GuiActMenu(m) => Some(golden::golden_gui_act_menu(m)),
        Command::GuiOutputDrawer(m) => Some(golden::golden_gui_output_drawer(m)),
        Command::GuiInstallOutputDrawer(m) => Some(golden::golden_gui_install_output_drawer(m)),
        Command::GuiStructuredList(m) => Some(golden::golden_gui_structured_list(m)),
        Command::GuiPopoverCard(m) => Some(golden::golden_gui_popover_card(m)),
        Command::GuiNewProjectModal(m) => Some(golden::golden_gui_new_project_modal(m)),
        Command::GuiOnboarding(m) => Some(golden::golden_gui_onboarding(m)),
        Command::GuiTaskReview(m) => Some(golden::golden_gui_task_review(m)),
        Command::GuiPicker(m) => Some(golden::golden_gui_picker(m)),
        Command::GuiGutter(m) => Some(golden::golden_gui_gutter(m)),
        Command::GuiSurfaceLayout(m) => Some(golden::golden_gui_surface_layout(m)),
        Command::ResetProbe(m) => Some(golden::golden_reset_probe(m)),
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

/// Opcodes whose every fixture is still in `NOT_DECODED_YET`, which is none now that #5509 decodes the last of them. The test below fails if an opcode listed here already has a compared fixture, so a ticket cannot leave this list behind.
const NO_COMPARED_FIXTURE_YET: &[u8] = &[];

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
    let skipped: Vec<&str> = NOT_DECODED_YET
        .iter()
        .chain(NOT_VALUE_COMPARED_YET.iter())
        .copied()
        .collect();
    let missing = opcodes_without_a_compared_fixture(&fixtures, &skipped);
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
