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
    "gui_status_bar.minimal_buffer",
    "gui_status_bar.every_section_buffer",
    "gui_status_bar.review_without_conflict",
    "gui_status_bar.agent_variant_empty_modeline",
    "gui_status_bar.max_message_actions",
    "gui_agent_chat.hidden",
    "gui_agent_chat.minimal_visible",
    "gui_agent_chat.every_section",
    "gui_agent_chat.empty_attachment_offer",
    "gui_agent_chat.lifecycle_starting",
    "gui_agent_chat.lifecycle_failed_retry",
    "gui_agent_chat.lifecycle_failed_no_remedy",
    "gui_agent_chat.lifecycle_unavailable",
    "gui_picker_preview.hidden",
    "gui_picker_preview.empty_lines",
    "gui_picker_preview.styled_lines",
    "gui_picker_preview.invalid_utf8",
    "gui_picker_preview.max_segments_per_line",
    "gui_window_content.windowed_empty",
    "gui_window_content.windowed_every_section",
    "gui_window_content.windowed_selection_line",
    "gui_window_content.windowed_selection_block",
    "gui_window_content.resident_unwrapped_hidden_rows",
    "gui_window_content.resident_wrapped",
    "gui_split_separators.no_splits",
    "gui_split_separators.vertical_and_horizontal",
    "gui_split_separators.max_values",
    "gui_agent_transcript.full_replace_empty",
    "gui_agent_transcript.full_replace_every_body",
    "gui_agent_transcript.full_replace_long_run_split",
    "gui_agent_transcript.full_replace_invalid_utf8",
    "gui_agent_transcript.append_streaming_patch",
    "gui_agent_transcript.append_new_message",
    "gui_agent_transcript.append_trim_front",
    "gui_agent_transcript.append_truncation_only",
    "gui_indent_guides.no_guides",
    "gui_indent_guides.guides_and_levels",
    "gui_indent_guides.guides_no_levels",
    "gui_indent_guides.max_guides",
    "gui_file_tree.hidden",
    "gui_file_tree.hidden_no_root",
    "gui_file_tree.loading",
    "gui_file_tree.empty_with_close_hint",
    "gui_file_tree.empty_without_actions",
    "gui_file_tree.error",
    "gui_file_tree.ready_rows",
    "gui_file_tree.ready_invalid_utf8",
    "gui_file_tree_selection.focused",
    "gui_file_tree_selection.unfocused_empty_id",
    "gui_hover_action.no_offer",
    "gui_hover_action.every_flag",
    "gui_hover_action.inline_only",
    "gui_hover_action.key_without_label",
    "gui_observatory.hidden",
    "gui_observatory.empty",
    "gui_observatory.typical",
    "gui_observatory.every_class",
    "gui_observatory.repeated_sections",
    "gui_observatory.max_sparkline_samples",
    "gui_sidebars.empty",
    "gui_sidebars.sorted_by_order",
    "gui_window_overlay_delta.cursor_only",
    "gui_window_overlay_delta.hidden_cursor_no_accessibility",
    "gui_window_overlay_delta.cursorline",
    "gui_window_overlay_delta.resident_hover_source",
    "gui_window_overlay_delta.resident_no_hover",
    "gui_window_viewport_delta.all_full_rows",
    "gui_window_viewport_delta.refs_and_full_rows",
    "gui_window_viewport_delta.identity_retained",
    "gui_window_viewport_delta.identity_cleared",
    "gui_window_viewport_delta.resident_hidden_rows",
    "gui_window_rows_delta.no_splices",
    "gui_window_rows_delta.insert_and_delete",
    "gui_window_rows_delta.ref_entries",
    "gui_window_rows_delta.resident_hidden_rows_only",
    "gui_empty_state.hidden",
    "gui_empty_state.every_section_and_kind",
    "gui_empty_state.empty_section_no_focus",
    "gui_completion_selection.multibyte_id_with_docs",
    "gui_completion_selection.empty_id",
    "gui_picker_selection.typical",
    "gui_picker_selection.max",
    "gui_resident_semantics.keyframe_empty",
    "gui_resident_semantics.keyframe_every_layer",
    "gui_resident_semantics.delta_range_replacements",
    "gui_agent_help.hidden",
    "gui_agent_help.visible_no_groups",
    "gui_agent_help.visible_groups",
    "gui_agent_help.max_groups_and_bindings",
    "gui_subagent_peek_transcript.full_replace",
    "gui_subagent_peek_transcript.append",
    "gui_subagent_peek_transcript.empty",
    // END NOT_DECODED_YET
];

/// Fixtures in `frontend_to_beam.json` whose encoder is not written yet, by fixture name. The ticket that lands an encoder adds its arm to `encode_outbound` and removes its fixtures from this list.
const NOT_ENCODED_YET: &[&str] = &[
    // BEGIN NOT_ENCODED_YET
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
        _ => None,
    }
}

/// The bytes the crate's encoder writes for one `frontend_to_beam.json` fixture's expected values, or `None` while that encoder is not written. The ticket that writes an encoder adds an arm here, keyed by the fixture's `message` (and `action` for a `gui_action`), that calls a conversion it writes beside the encoder to build its value from `expected`, then encodes it.
fn encode_outbound(fixture: &Json) -> Option<Vec<u8>> {
    crate::outbound::golden::encode_fixture(fixture)
}
