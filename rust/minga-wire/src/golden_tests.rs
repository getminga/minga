//! Holds the crate to the cross-language golden fixtures that `MIX_ENV=test mix protocol.golden` writes from the BEAM's own encoders and decoders.
//!
//! - `test/fixtures/protocol_golden/manifest.json` holds schema-generated payload units, which run through the generated decoders, as the Go test does.
//! - `test/fixtures/protocol_golden/beam_to_frontend.json` holds whole commands for every hand-written `beam_to_frontend` opcode, as the BEAM's encoder wrote them, with the values a decoder must read.
//! - `test/fixtures/protocol_golden/frontend_to_beam.json` holds whole commands for every `frontend_to_beam` opcode and `gui_action` kind, with the values an encoder is given and the bytes it must write, which the BEAM's decoder reads.
//!
//! The expected values follow one format, described in `test/support/protocol_golden/wire.ex`: records are objects keyed by the protocol's field names in Go PascalCase, every integer (enums and flag bytes included) is a JSON number, a string is a JSON string or `{"base64": ...}` when its bytes are not UTF-8, a fixed byte array is `{"base64": ...}`, and a sectioned body is an object keyed by section name.

use crate::generated::command::{Command, decode_command};
use crate::generated::golden::{GoldenValue, golden_decode, golden_roundtrip};
use crate::generated::opcodes::HAND_WRITTEN;
use crate::split_commands;
use crate::test_support::{Json, base64_decode, parse_json, repo_root};

/// Fixtures whose decoder is not written yet, by fixture name, from `manifest.json` and `beam_to_frontend.json`. They must fail; the test fails when one starts passing, so the ticket that lands a decoder adds its arm to `hand_golden` and removes its fixtures from this list.
const NOT_DECODED_YET: &[&str] = &[
    // BEGIN NOT_DECODED_YET
    "begin_frame.keyframe",
    "begin_frame.delta",
    "begin_frame.max_and_masked",
    "commit_frame.no_input",
    "commit_frame.with_input",
    "commit_frame.max",
    "renderer_shutdown.basic",
    "set_cursor_shape.block",
    "set_cursor_shape.beam",
    "set_cursor_shape.underline",
    "set_title.empty",
    "set_title.ascii",
    "set_title.multibyte",
    "set_title.invalid_utf8",
    "set_window_bg.black",
    "set_window_bg.theme",
    "set_window_bg.white",
    "protocol_error.empty",
    "protocol_error.ascii",
    "protocol_error.multibyte",
    "protocol_error.invalid_utf8",
    "set_link_cursor.active",
    "set_link_cursor.inactive",
    "application_quit_response.needs_decision",
    "application_quit_response.proceeding",
    "application_quit_response.cancelled",
    "application_quit_response.save_failed",
    "application_quit_response.dirty_count_clamped",
    "application_quit_response.invalid_utf8_name",
    "application_quit_response.truncated_detail",
    "presentation_target.focus_required",
    "presentation_target.no_focus",
    "presentation_operation.editor_visible_focused",
    "presentation_operation.max",
    "set_font.weight_thin",
    "set_font.weight_light",
    "set_font.weight_regular",
    "set_font.weight_medium",
    "set_font.weight_semibold",
    "set_font.weight_bold",
    "set_font.weight_heavy",
    "set_font.weight_black",
    "set_font.multibyte_name_max_size",
    "set_font.unknown_weight",
    "set_font_fallback.empty",
    "set_font_fallback.typical",
    "set_font_fallback.max_count",
    "set_font_fallback.invalid_utf8",
    "register_font.primary",
    "register_font.secondary_max",
    "register_font.empty_name",
    "agent_desktop_notification.needs_you",
    "agent_desktop_notification.withdrawn",
    "agent_desktop_notification.bell",
    "agent_desktop_notification.desktop",
    "agent_desktop_notification.bell_and_desktop",
    "gui_theme.empty",
    "gui_theme.typical",
    "gui_theme.max_count",
    "gui_status_bar.minimal_buffer",
    "gui_status_bar.every_section_buffer",
    "gui_status_bar.review_without_conflict",
    "gui_status_bar.agent_variant_empty_modeline",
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
    "gui_request.open",
    "gui_request.save_as",
    "gui_request.save_as_invalid_utf8",
    "clipboard_write.general_empty",
    "clipboard_write.general",
    "clipboard_write.find_multibyte",
    "clipboard_write.general_invalid_utf8",
    "gui_indent_guides.no_guides",
    "gui_indent_guides.guides_and_levels",
    "gui_indent_guides.guides_no_levels",
    "gui_line_spacing.default",
    "gui_line_spacing.relaxed",
    "gui_line_spacing.tight",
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
    "gui_cursor_animation.enabled",
    "gui_cursor_animation.disabled",
    "gui_hover_action.no_offer",
    "gui_hover_action.every_flag",
    "gui_hover_action.inline_only",
    "gui_hover_action.key_without_label",
    "gui_config_state.empty",
    "gui_config_state.every_value_type",
    "gui_observatory.hidden",
    "gui_observatory.empty",
    "gui_observatory.typical",
    "gui_observatory.every_class",
    "gui_observatory.repeated_sections",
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
    "gui_extension_runtime.empty_payload",
    "gui_extension_runtime.binary_payload",
    "gui_extension_runtime.multibyte_names",
    "gui_empty_state.hidden",
    "gui_empty_state.every_section_and_kind",
    "gui_empty_state.empty_section_no_focus",
    "gui_completion_selection.multibyte_id_with_docs",
    "gui_completion_selection.empty_id",
    "gui_picker_selection.typical",
    "gui_picker_selection.max",
    "gui_text_presentation.buffer",
    "gui_text_presentation.agent_prompt_max",
    "gui_resident_semantics.keyframe_empty",
    "gui_resident_semantics.keyframe_every_layer",
    "gui_resident_semantics.delta_range_replacements",
    "gui_agent_help.hidden",
    "gui_agent_help.visible_no_groups",
    "gui_agent_help.visible_groups",
    "gui_menu_bar.empty",
    "gui_menu_bar.group_and_commands",
    "gui_subagent_peek_transcript.full_replace",
    "gui_subagent_peek_transcript.append",
    "gui_subagent_peek_transcript.empty",
    "gui_file_location_action.reveal",
    "gui_file_location_action.terminal",
    "gui_file_location_action.reveal_invalid_utf8",
    "gui_drop_result.attached",
    "gui_drop_result.refused",
    "gui_drop_result.opened",
    // END NOT_DECODED_YET
];

/// Fixtures in `frontend_to_beam.json` whose encoder is not written yet, by fixture name. The ticket that lands an encoder adds its arm to `encode_outbound` and removes its fixtures from this list.
const NOT_ENCODED_YET: &[&str] = &[
    // BEGIN NOT_ENCODED_YET
    "key_press.no_offer",
    "key_press.every_modifier",
    "key_press.with_offer",
    "resize.typical",
    "resize.max",
    "ready.caps_v2_versioned",
    "ready.caps_v3_versioned",
    "ready.caps_unversioned",
    "ready.short_unversioned",
    "mouse_event.left_press",
    "mouse_event.middle_release",
    "mouse_event.right_motion",
    "mouse_event.none_drag",
    "mouse_event.wheel_up_press",
    "mouse_event.wheel_down_release",
    "mouse_event.wheel_right_motion",
    "mouse_event.wheel_left_drag",
    "mouse_event.outside_window_hover_clear",
    "mouse_event.extremes_triple_click",
    "mouse_event.unknown_button_and_type",
    "capabilities_updated.caps_v2",
    "capabilities_updated.caps_v3",
    "paste_event.empty",
    "paste_event.multibyte",
    "paste_event.invalid_utf8",
    "paste_event.large",
    "gui_action.toggle_panel.typical",
    "gui_action.toggle_panel.max",
    "gui_action.open_file.typical",
    "gui_action.open_file.invalid_utf8",
    "gui_action.file_tree_collapse_all.empty",
    "gui_action.file_tree_refresh.empty",
    "gui_action.agent_tool_toggle.typical",
    "gui_action.execute_command.typical",
    "gui_action.execute_command.empty",
    "gui_action.execute_command.multibyte_target",
    "gui_action.git_stage_file.section_0",
    "gui_action.git_stage_file.section_1",
    "gui_action.git_stage_file.section_2",
    "gui_action.git_stage_file.section_3",
    "gui_action.git_unstage_file.section_0",
    "gui_action.git_unstage_file.section_1",
    "gui_action.git_unstage_file.section_2",
    "gui_action.git_unstage_file.section_3",
    "gui_action.git_discard_file.section_0",
    "gui_action.git_discard_file.section_1",
    "gui_action.git_discard_file.section_2",
    "gui_action.git_discard_file.section_3",
    "gui_action.git_stage_all.typical",
    "gui_action.git_unstage_all.typical",
    "gui_action.git_commit.commit",
    "gui_action.git_commit.amend",
    "gui_action.git_open_file.section_0",
    "gui_action.git_open_file.section_1",
    "gui_action.git_open_file.section_2",
    "gui_action.git_open_file.section_3",
    "gui_action.find_pasteboard_search.forward",
    "gui_action.find_pasteboard_search.backward",
    "gui_action.file_tree_edit_confirm.typical",
    "gui_action.file_tree_edit_confirm.empty_text",
    "gui_action.file_tree_edit_cancel.empty",
    "gui_action.scroll_to_line.typical",
    "gui_action.system_will_sleep.empty",
    "gui_action.system_did_wake.empty",
    "gui_action.cmd_copy.empty",
    "gui_action.cmd_cut.empty",
    "gui_action.git_push.typical",
    "gui_action.git_pull.typical",
    "gui_action.git_fetch.typical",
    "gui_action.git_commit_amend.typical",
    "gui_action.git_pull_and_retry.typical",
    "gui_action.hover_open_action.open",
    "gui_action.hover_open_action.actions",
    "gui_action.hover_open_action.link",
    "gui_action.hover_open_action.focus",
    "gui_action.hover_open_action.copy",
    "gui_action.hover_open_action.close",
    "gui_action.file_tree_drop.into_directory",
    "gui_action.file_tree_drop.onto_file_no_sources",
    "gui_action.fold_toggle_at_line.typical",
    "gui_action.git_open_diff.section_0",
    "gui_action.git_open_diff.section_1",
    "gui_action.git_open_diff.section_2",
    "gui_action.git_open_diff.section_3",
    "gui_action.config_update.wrap_1",
    "gui_action.config_update.cursorline_1",
    "gui_action.config_update.tab_width_2",
    "gui_action.config_update.font_family_3",
    "gui_action.config_update.line_numbers_4",
    "gui_action.config_update.font_size_5",
    "gui_action.config_query.empty",
    "gui_action.notification_dismiss.typical",
    "gui_action.notification_action.typical",
    "gui_action.power_thermal_state.nominal",
    "gui_action.power_thermal_state.fair",
    "gui_action.power_thermal_state.serious",
    "gui_action.power_thermal_state.critical",
    "gui_action.power_thermal_state.unknown",
    "gui_action.observatory_inspect.typical",
    "gui_action.font_size_adjust.decrease",
    "gui_action.font_size_adjust.increase",
    "gui_action.font_size_adjust.reset",
    "gui_action.extension_panel_action.index_context",
    "gui_action.extension_panel_action.node_context",
    "gui_action.extension_panel_action.no_context",
    "gui_action.search_query.typical",
    "gui_action.search_next.empty",
    "gui_action.search_prev.empty",
    "gui_action.search_replace.typical",
    "gui_action.search_replace_all.empty",
    "gui_action.search_dismiss.empty",
    "gui_action.extension_action.with_payload",
    "gui_action.extension_action.empty_payload",
    "gui_action.float_popup_dismiss.empty",
    "gui_action.system_will_unmount.typical",
    "gui_action.empty_state_activate.typical",
    "gui_action.empty_state_activate.empty",
    "gui_action.chat_scrolled_away_from_bottom.empty",
    "gui_action.chat_returned_to_bottom.empty",
    "gui_action.picker_query_changed.typical",
    "gui_action.picker_query_changed.empty_query",
    "gui_action.picker_item_activate.typical",
    "gui_action.search_focus.find",
    "gui_action.search_focus.replace",
    "gui_action.file_dialog_result.cancel",
    "gui_action.file_dialog_result.open",
    "gui_action.file_dialog_result.save_as",
    "gui_action.focus_window.typical",
    "gui_action.semantic_item_activate.completion_accept",
    "gui_action.semantic_item_activate.picker_activate_item",
    "gui_action.semantic_item_activate.picker_dismiss",
    "gui_action.semantic_item_activate.file_tree_primary",
    "gui_action.semantic_item_activate.file_tree_toggle",
    "gui_action.semantic_item_activate.file_tree_open_in_split",
    "gui_action.semantic_item_activate.file_tree_delete",
    "gui_action.semantic_item_activate.file_tree_rename",
    "gui_action.semantic_item_activate.file_tree_duplicate",
    "gui_action.semantic_item_activate.file_tree_new_file",
    "gui_action.semantic_item_activate.file_tree_new_folder",
    "gui_action.semantic_item_activate.command_completion_accept",
    "gui_action.semantic_item_activate.timeline_navigate",
    "gui_action.semantic_item_activate.timeline_review_file",
    "gui_action.semantic_item_activate.review_back_to_chat",
    "gui_action.semantic_item_activate.review_review_file",
    "gui_action.semantic_item_activate.review_keep_mine",
    "gui_action.semantic_item_activate.review_use_agent_version",
    "gui_action.semantic_item_activate.agent_prompt_completion_accept",
    "gui_action.agent_prompt_fit.typical",
    "gui_action.agent_prompt_scroll.down",
    "gui_action.agent_prompt_scroll.up_min",
    "gui_action.agent_tool_approval.approve",
    "gui_action.agent_tool_approval.approve_session",
    "gui_action.agent_tool_approval.approve_turn",
    "gui_action.agent_tool_approval.reject",
    "gui_action.agent_tool_approval.approve_rule_session",
    "gui_action.agent_tool_approval.approve_rule_project",
    "gui_action.scroll_to_visual_rank.typical",
    "gui_action.agent_read_retained_output.typical",
    "gui_action.agent_composer_submit.with_offer",
    "gui_action.agent_composer_submit.no_offer",
    "gui_action.agent_question_action.action_0",
    "gui_action.agent_question_action.action_1",
    "gui_action.agent_question_action.action_2",
    "gui_action.agent_question_action.action_3",
    "gui_action.agent_question_action.action_4",
    "gui_action.agent_question_action.action_5",
    "gui_action.agent_question_action.action_6",
    "gui_action.agent_question_action.action_7",
    "gui_action.agent_question_action.action_8",
    "gui_action.agent_stop_turn.typical",
    "gui_action.agent_composer_queue.steering",
    "gui_action.agent_composer_queue.follow_up",
    "gui_action.agent_start_remedy.retry",
    "gui_action.agent_start_remedy.set_up_provider",
    "gui_action.picker_fit.typical",
    "gui_action.tasks_drawer_action.click",
    "gui_action.tasks_drawer_action.click_visible_empty_row",
    "gui_action.tasks_drawer_action.key",
    "gui_action.tasks_drawer_action.key_visible",
    "gui_action.agent_notification_open.typical",
    "gui_action.which_key_press.typical",
    "gui_action.which_key_back.typical",
    "gui_action.which_key_back.root",
    "gui_action.agent_continue_turn.typical",
    "gui_action.agent_queue_action.select",
    "gui_action.agent_queue_action.remove",
    "gui_action.agent_queue_action.paste_after",
    "gui_action.agent_queue_action.paste_before",
    "gui_action.agent_queue_action.paste_after_nothing_waiting",
    "gui_action.agent_queue_action.edit",
    "gui_action.agent_queue_action.close",
    "gui_action.agent_queue_action.composer",
    "gui_action.subagent_peek_action.started",
    "gui_action.subagent_peek_action.sibling",
    "gui_action.subagent_peek_action.brief",
    "gui_action.subagent_peek_action.compose",
    "gui_action.subagent_peek_action.submit",
    "gui_action.subagent_peek_action.close",
    "gui_action.subagent_peek_action.inspect",
    "gui_action.subagent_peek_action.started_key",
    "gui_action.subagent_peek_action.insert_text",
    "gui_action.act_menu_action.pointer",
    "gui_action.act_menu_action.pointer_bound",
    "gui_action.act_menu_action.key",
    "gui_action.act_menu_action.filter_text",
    "gui_action.review_ribbon_act.text",
    "gui_action.review_ribbon_act.deletion",
    "gui_action.act_menu_target.picker",
    "gui_action.act_menu_target.fold",
    "gui_action.act_menu_target.file_tree",
    "gui_action.act_menu_target.approval",
    "gui_action.act_menu_target.tasks_row",
    "gui_action.diagnostics_drawer_action.close",
    "gui_action.diagnostics_drawer_action.visit",
    "gui_action.diagnostics_drawer_action.lsp_restart",
    "gui_action.diagnostics_drawer_action.tool_manage",
    "gui_action.diagnostics_drawer_action.lsp_info",
    "gui_action.output_drawer_action.close",
    "gui_action.output_drawer_action.visit",
    "gui_action.output_drawer_action.toggle_level",
    "gui_action.output_drawer_action.toggle_subsystem",
    "gui_action.output_drawer_action.set_query",
    "gui_action.output_drawer_action.reset_filters",
    "gui_action.output_drawer_action.scroll_away",
    "gui_action.output_drawer_action.follow_latest",
    "gui_action.output_drawer_action.resize",
    "gui_action.output_drawer_action.select",
    "gui_action.output_drawer_action.open_query",
    "gui_action.output_drawer_action.open_levels",
    "gui_action.output_drawer_action.open_subsystems",
    "gui_action.output_drawer_action.observe_viewport",
    "gui_action.quickfix_drawer_action.close",
    "gui_action.quickfix_drawer_action.visit",
    "gui_action.hover_focus.typical",
    "gui_action.agent_folder_recovery.typical",
    "gui_action.task_review_action.task_review_keep",
    "gui_action.task_review_action.task_review_reject",
    "gui_action.task_review_action.task_review_keep_all",
    "gui_action.task_review_action.task_review_diff",
    "gui_action.task_review_action.press_field",
    "gui_action.task_review_action.fit",
    "gui_action.agent_open_transcript_source.typical",
    "gui_action.space_leader_gesture.begin",
    "gui_action.space_leader_gesture.tap",
    "gui_action.space_leader_gesture.repeat_initial",
    "gui_action.space_leader_gesture.repeat_next",
    "gui_action.space_leader_gesture.cancel",
    "gui_action.space_leader_gesture.chord",
    "gui_action.text_commit.ordered",
    "gui_action.text_commit.ordered_empty",
    "gui_action.text_commit.document_composition",
    "gui_action.drop_files.text_position",
    "gui_action.drop_files.transcript",
    "gui_action.inline_object_action.open",
    "gui_action.inline_object_action.remove",
    "gui_action.inline_object_action.menu",
    "gui_action.inline_object_action.move",
    "request_keyframe.no_good_frame",
    "request_keyframe.max",
    "scroll_batch.down",
    "scroll_batch.up_negative_delta",
    "frame_applied.typical",
    "frame_rejected.unknown_disposition",
    "frame_rejected.truncation",
    "frame_rejected.commit_sequence_mismatch",
    "frame_rejected.frame_sequence_not_increasing",
    "frame_rejected.base_sequence_mismatch",
    "frame_rejected.missing_theme",
    "frame_rejected.incomplete_theme",
    "frame_rejected.missing_window_reference",
    "frame_rejected.window_epoch_mismatch",
    "frame_rejected.invalid_retained_rows",
    "frame_rejected.missing_font_resource",
    "frame_rejected.transcript_desync",
    "frame_rejected.decode_failure",
    "frame_rejected.out_of_transaction_command",
    "frame_rejected.invalid_row_splice",
    "frame_rejected.resource_policy",
    "frame_rejected.unknown",
    "window_ref_miss.typical",
    "application_quit_request.typical",
    "application_quit_decision.save",
    "application_quit_decision.discard",
    "application_quit_decision.cancel",
    "operation_native_result.ready",
    "operation_native_result.presentation_failed",
    "operation_native_result.hidden",
    "operation_native_result.unavailable",
    "operation_native_result.superseded",
    "horizontal_pan.left",
    "horizontal_pan.right_max",
    "frontend_foreground.foreground",
    "frontend_foreground.background",
    "native_presentation_observation.focus_ready",
    "native_presentation_observation.not_focused",
    "editor_text_event.left_press",
    "editor_text_event.drag_edge_scroll",
    "editor_text_event.motion_popover_anchor",
    "editor_text_event.motion_native_caret",
    "editor_text_event.targetless_release",
    "text_presentation_state.active",
    "text_presentation_state.discarded",
    "input_barrier.typical",
    "log_message.err",
    "log_message.warn",
    "log_message.info",
    "log_message.debug",
    "log_message.unknown",
    "terminal_report.empty",
    "terminal_report.every_feature",
    "terminal_report.unknown_values_skipped_or_defaulted",
    // END NOT_ENCODED_YET
];

/// Compares a decoded value with the manifest's expected JSON. A JSON null and an empty list are the same, as in the Go test: an absent counted array is written either way. A negative number matches a signed field converted with `i64::from(v) as u64`, a number with a fraction or exponent matches a float field held as its IEEE 754 bits (`f64::to_bits`, or `f32::to_bits` widened), and `{"base64": ...}` holds bytes that are not UTF-8 text.
fn matches(got: &GoldenValue, want: &Json) -> bool {
    match (got, want) {
        (GoldenValue::Int(n), Json::Number(text)) => match want.as_u64() {
            Some(expected) => expected == *n,
            None if text.contains(['.', 'e', 'E']) => text
                .parse::<f64>()
                .is_ok_and(|v| v.to_bits() == *n || u64::from((v as f32).to_bits()) == *n),
            None => text.parse::<i64>().is_ok_and(|v| v as u64 == *n),
        },
        (GoldenValue::Bytes(bytes), Json::String(text)) => bytes.as_slice() == text.as_bytes(),
        (GoldenValue::Bytes(bytes), Json::Object(_)) => want
            .get("base64")
            .and_then(Json::as_str)
            .is_some_and(|encoded| base64_decode(encoded).as_deref() == Ok(bytes.as_slice())),
        (GoldenValue::List(items), Json::Null) => items.is_empty(),
        (GoldenValue::List(items), Json::Array(wants)) => {
            items.len() == wants.len() && items.iter().zip(wants).all(|(g, w)| matches(g, w))
        }
        (GoldenValue::Map(fields), Json::Object(wants)) => {
            fields.len() == wants.len()
                && fields
                    .iter()
                    .all(|(key, value)| want.get(key).is_some_and(|w| matches(value, w)))
        }
        _ => false,
    }
}

/// Decodes one fixture and checks its values, that it consumed every byte, and that its decoded value survives an encode and a second decode.
fn check(fixture: &Json) -> Result<(), String> {
    let unit = fixture
        .get("decoder")
        .and_then(Json::as_str)
        .ok_or("fixture has no decoder")?;
    let payload = base64_decode(
        fixture
            .get("payload")
            .and_then(Json::as_str)
            .ok_or("fixture has no payload")?,
    )?;
    let expected = fixture
        .get("expected")
        .ok_or("fixture has no expected values")?;
    let (value, consumed) = match golden_decode(unit, &payload) {
        None => return Err(format!("no generated decoder named {unit}")),
        Some(Err(kind)) => return Err(format!("{unit} failed with {kind:?}")),
        Some(Ok(decoded)) => decoded,
    };
    if consumed != payload.len() {
        return Err(format!(
            "{unit} consumed {consumed} of {} bytes",
            payload.len()
        ));
    }
    if !matches(&value, expected) {
        return Err(format!("{unit} decoded {value:?}, expected {expected:?}"));
    }
    if golden_roundtrip(unit, &payload) != Some(true) {
        return Err(format!(
            "{unit} does not decode to the same value after encoding"
        ));
    }
    Ok(())
}

/// Turns each fixture's outcome into failures, given the names expected to fail and the name of the list that holds them.
fn failures(
    outcomes: &[(String, Result<(), String>)],
    expected_to_fail: &[&str],
    list: &str,
) -> Vec<String> {
    let mut failures = Vec::new();
    for (name, outcome) in outcomes {
        let listed = expected_to_fail.contains(&name.as_str());
        match (outcome, listed) {
            (Ok(()), true) => failures.push(format!("{name} now passes: remove it from {list}")),
            (Err(reason), false) => failures.push(format!("{name}: {reason}")),
            _ => {}
        }
    }
    for listed in expected_to_fail {
        if !outcomes.iter().any(|(name, _)| name == listed) {
            failures.push(format!("{listed} is in {list} but has no fixture"));
        }
    }
    failures
}

/// The fixtures in one file under `test/fixtures/protocol_golden/`.
fn load_fixtures(file: &str) -> Vec<Json> {
    let path = repo_root().join("test/fixtures/protocol_golden").join(file);
    let text =
        std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("read {}: {e}", path.display()));
    let fixtures = parse_json(&text)
        .unwrap_or_else(|e| panic!("parse {}: {e}", path.display()))
        .as_array()
        .unwrap_or_else(|| panic!("{} is not a list of fixtures", path.display()))
        .to_vec();
    assert!(!fixtures.is_empty(), "{} is empty", path.display());
    fixtures
}

fn name_of(fixture: &Json) -> String {
    fixture
        .get("name")
        .and_then(Json::as_str)
        .unwrap_or("?")
        .to_string()
}

fn payload_of(fixture: &Json) -> Result<Vec<u8>, String> {
    base64_decode(
        fixture
            .get("payload")
            .and_then(Json::as_str)
            .ok_or("fixture has no payload")?,
    )
}

fn opcode_of(fixture: &Json) -> Result<u8, String> {
    fixture
        .get("opcode")
        .and_then(Json::as_u64)
        .and_then(|op| u8::try_from(op).ok())
        .ok_or_else(|| "fixture has no opcode".to_string())
}

/// The golden value of a decoded hand-written command, or `None` while its decoder is not written. The ticket that writes a decoder adds an arm here that calls a conversion it writes beside the decoder, turning its struct into a `GoldenValue` keyed as its fixtures are. The conversion stays out of this file because "Spec and code stay apart" lets this harness change together with the fixtures, and a conversion that changed with them could hide a decoder bug.
fn hand_golden(_command: &Command) -> Option<GoldenValue> {
    None
}

/// Decodes one `beam_to_frontend.json` fixture as a whole command and checks its values.
fn check_message(fixture: &Json) -> Result<(), String> {
    let payload = payload_of(fixture)?;
    let expected = fixture
        .get("expected")
        .ok_or("fixture has no expected values")?;
    let (command, end) = match decode_command(&payload, 0) {
        Ok(decoded) => decoded,
        Err(e) => return Err(format!("decode failed with {e:?}")),
    };
    if end != payload.len() {
        return Err(format!("decoded {end} of {} bytes", payload.len()));
    }
    let value = hand_golden(&command)
        .ok_or_else(|| format!("no golden value for {} yet", command.name()))?;
    if !matches(&value, expected) {
        return Err(format!("decoded {value:?}, expected {expected:?}"));
    }
    Ok(())
}

/// The bytes the crate's encoder writes for one `frontend_to_beam.json` fixture's expected values, or `None` while that encoder is not written. The ticket that writes an encoder adds an arm here, keyed by the fixture's `message` (and `action` for a `gui_action`), that calls a conversion it writes beside the encoder to build its value from `expected`, then encodes it.
fn encode_outbound(_fixture: &Json) -> Option<Vec<u8>> {
    None
}

/// Encodes one `frontend_to_beam.json` fixture and checks the bytes against the ones the BEAM decodes.
fn check_outbound(fixture: &Json) -> Result<(), String> {
    let payload = payload_of(fixture)?;
    let encoded = encode_outbound(fixture).ok_or("no encoder yet")?;
    if encoded != payload {
        return Err(format!("encoded {encoded:?}, expected {payload:?}"));
    }
    Ok(())
}

#[test]
fn every_golden_fixture_decodes_to_its_expected_values() {
    let mut outcomes: Vec<(String, Result<(), String>)> = load_fixtures("manifest.json")
        .iter()
        .map(|fixture| (name_of(fixture), check(fixture)))
        .collect();
    outcomes.extend(
        load_fixtures("beam_to_frontend.json")
            .iter()
            .map(|fixture| (name_of(fixture), check_message(fixture))),
    );
    let failures = failures(&outcomes, NOT_DECODED_YET, "NOT_DECODED_YET");
    assert!(
        failures.is_empty(),
        "golden fixtures failed:\n{}",
        failures.join("\n")
    );
}

#[test]
fn every_outbound_fixture_encodes_to_the_bytes_the_beam_reads() {
    let outcomes: Vec<(String, Result<(), String>)> = load_fixtures("frontend_to_beam.json")
        .iter()
        .map(|fixture| (name_of(fixture), check_outbound(fixture)))
        .collect();
    let failures = failures(&outcomes, NOT_ENCODED_YET, "NOT_ENCODED_YET");
    assert!(
        failures.is_empty(),
        "outbound golden fixtures failed:\n{}",
        failures.join("\n")
    );
}

/// Each inbound fixture is one whole command of its opcode, which the crate already splits, so a fixture that the framing misreads fails now rather than in a decoder's ticket.
#[test]
fn every_inbound_fixture_is_one_command_of_its_opcode() {
    let mut problems = Vec::new();
    for fixture in load_fixtures("beam_to_frontend.json") {
        let name = name_of(&fixture);
        let (payload, opcode) = match (payload_of(&fixture), opcode_of(&fixture)) {
            (Ok(payload), Ok(opcode)) => (payload, opcode),
            (Err(e), _) | (_, Err(e)) => {
                problems.push(format!("{name}: {e}"));
                continue;
            }
        };
        match split_commands(&payload) {
            Ok(spans)
                if spans.len() == 1
                    && spans[0].opcode == opcode
                    && spans[0].end == payload.len() => {}
            other => problems.push(format!("{name}: split as {other:?}")),
        }
    }
    assert!(problems.is_empty(), "{}", problems.join("\n"));
}

/// Every hand-written opcode has at least one fixture, so no decoder lands without a check written before it.
#[test]
fn every_hand_written_opcode_has_a_fixture() {
    let fixtures = load_fixtures("beam_to_frontend.json");
    let covered: Vec<u8> = fixtures
        .iter()
        .filter_map(|fixture| opcode_of(fixture).ok())
        .collect();
    let missing: Vec<u8> = HAND_WRITTEN
        .iter()
        .copied()
        .filter(|op| !covered.contains(op))
        .collect();
    assert!(
        missing.is_empty(),
        "hand-written opcodes without a fixture: {missing:#04x?}"
    );
}

#[test]
fn a_listed_fixture_that_starts_passing_fails_the_test() {
    let outcomes = vec![
        ("now_works".to_string(), Ok(())),
        (
            "still_stubbed".to_string(),
            Err("NotDecodedYet".to_string()),
        ),
        ("broken".to_string(), Err("mismatch".to_string())),
    ];
    let failures = failures(
        &outcomes,
        &["now_works", "still_stubbed", "gone"],
        "NOT_DECODED_YET",
    );
    assert_eq!(
        failures,
        vec![
            "now_works now passes: remove it from NOT_DECODED_YET".to_string(),
            "broken: mismatch".to_string(),
            "gone is in NOT_DECODED_YET but has no fixture".to_string(),
        ]
    );
}

#[test]
fn matches_reads_signed_float_and_byte_values() {
    let json = |text: &str| parse_json(text).expect("valid JSON");
    assert!(matches(&GoldenValue::Int((-2_i64) as u64), &json("-2")));
    assert!(matches(
        &GoldenValue::Int(13.5_f64.to_bits()),
        &json("13.5")
    ));
    assert!(matches(
        &GoldenValue::Int(u64::from(0.25_f32.to_bits())),
        &json("0.25")
    ));
    assert!(!matches(&GoldenValue::Int(13), &json("13.5")));
    assert!(matches(
        &GoldenValue::Bytes(vec![0xFF, 0x00]),
        &json(r#"{"base64":"/wA="}"#)
    ));
    assert!(matches(
        &GoldenValue::Bytes("λ".as_bytes().to_vec()),
        &json(r#""λ""#)
    ));
}
