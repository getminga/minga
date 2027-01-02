defmodule Minga.Protocol.Encode do
  @moduledoc """
  Generated pure protocol encoders.

  Generated from `docs/protocol_schema.toml` by `mix protocol.gen`. Do not edit by hand.

  Each `encode_*/1` validates schema-owned bounded fields immediately before
  emitting them and returns the on-wire iodata for one schema record.
  """

  alias Minga.Protocol.EncodingError

  @spec encode_task_review_node_kind(atom()) :: non_neg_integer()
  def encode_task_review_node_kind(:header), do: 0
  def encode_task_review_node_kind(:actions), do: 1
  def encode_task_review_node_kind(:task), do: 2
  def encode_task_review_node_kind(:summary), do: 3
  def encode_task_review_node_kind(:section), do: 4
  def encode_task_review_node_kind(:file), do: 5
  def encode_task_review_node_kind(:change), do: 6
  def encode_task_review_node_kind(:diff), do: 7
  def encode_task_review_node_kind(:outcome), do: 8
  def encode_task_review_node_kind(:empty_action), do: 9
  def encode_task_review_node_kind(:hint), do: 10
  def encode_task_review_node_kind(:space), do: 11
  def encode_task_review_node_kind(_), do: 0

  @spec encode_task_review_field_role(atom()) :: non_neg_integer()
  def encode_task_review_field_role(:plain), do: 0
  def encode_task_review_field_role(:title), do: 1
  def encode_task_review_field_role(:meta), do: 2
  def encode_task_review_field_role(:section), do: 3
  def encode_task_review_field_role(:file), do: 4
  def encode_task_review_field_role(:done), do: 5
  def encode_task_review_field_role(:blocked), do: 6
  def encode_task_review_field_role(:key), do: 7
  def encode_task_review_field_role(:primary_key), do: 8
  def encode_task_review_field_role(:keep_key), do: 9
  def encode_task_review_field_role(:reject_key), do: 10
  def encode_task_review_field_role(:action), do: 11
  def encode_task_review_field_role(:primary_action), do: 12
  def encode_task_review_field_role(:position), do: 13
  def encode_task_review_field_role(:current), do: 14
  def encode_task_review_field_role(:hunk), do: 15
  def encode_task_review_field_role(:added), do: 16
  def encode_task_review_field_role(:removed), do: 17
  def encode_task_review_field_role(:diff_code), do: 18
  def encode_task_review_field_role(:addition), do: 19
  def encode_task_review_field_role(:removal), do: 20
  def encode_task_review_field_role(:state), do: 21
  def encode_task_review_field_role(:connector), do: 22
  def encode_task_review_field_role(_), do: 0

  @spec encode_terminal_feature(atom()) :: non_neg_integer()
  def encode_terminal_feature(:unknown), do: 0
  def encode_terminal_feature(:true_color), do: 1
  def encode_terminal_feature(:styled_underlines), do: 2
  def encode_terminal_feature(:underline_color), do: 3
  def encode_terminal_feature(:hyperlinks), do: 4
  def encode_terminal_feature(:kitty_keyboard), do: 5
  def encode_terminal_feature(:desktop_notifications), do: 6
  def encode_terminal_feature(:tab_title), do: 7
  def encode_terminal_feature(:tab_progress), do: 8
  def encode_terminal_feature(:kitty_graphics), do: 9
  def encode_terminal_feature(:synchronized_output), do: 10
  def encode_terminal_feature(:focus_reporting), do: 11
  def encode_terminal_feature(:clipboard_osc52), do: 12
  def encode_terminal_feature(_), do: 0

  @spec encode_terminal_feature_status(atom()) :: non_neg_integer()
  def encode_terminal_feature_status(:unknown), do: 0
  def encode_terminal_feature_status(:pending), do: 1
  def encode_terminal_feature_status(:detected), do: 2
  def encode_terminal_feature_status(:missing), do: 3
  def encode_terminal_feature_status(:fallback), do: 4
  def encode_terminal_feature_status(_), do: 0

  @spec encode_terminal_feature_source(atom()) :: non_neg_integer()
  def encode_terminal_feature_source(:unsettled), do: 0
  def encode_terminal_feature_source(:answered), do: 1
  def encode_terminal_feature_source(:known_terminal), do: 2
  def encode_terminal_feature_source(:timeout), do: 3
  def encode_terminal_feature_source(:user), do: 4
  def encode_terminal_feature_source(_), do: 0

  @spec encode_agent_approval_decision(atom()) :: non_neg_integer()
  def encode_agent_approval_decision(:unknown), do: 0
  def encode_agent_approval_decision(:approve), do: 1
  def encode_agent_approval_decision(:approve_session), do: 2
  def encode_agent_approval_decision(:approve_turn), do: 3
  def encode_agent_approval_decision(:reject), do: 4
  def encode_agent_approval_decision(:approve_rule_session), do: 5
  def encode_agent_approval_decision(:approve_rule_project), do: 6
  def encode_agent_approval_decision(_), do: 0

  @spec encode_frame_rejection_reason(atom()) :: non_neg_integer()
  def encode_frame_rejection_reason(:truncation), do: 1
  def encode_frame_rejection_reason(:commit_sequence_mismatch), do: 2
  def encode_frame_rejection_reason(:frame_sequence_not_increasing), do: 3
  def encode_frame_rejection_reason(:base_sequence_mismatch), do: 4
  def encode_frame_rejection_reason(:missing_theme), do: 5
  def encode_frame_rejection_reason(:incomplete_theme), do: 6
  def encode_frame_rejection_reason(:missing_window_reference), do: 7
  def encode_frame_rejection_reason(:window_epoch_mismatch), do: 8
  def encode_frame_rejection_reason(:invalid_retained_rows), do: 9
  def encode_frame_rejection_reason(:missing_font_resource), do: 10
  def encode_frame_rejection_reason(:transcript_desync), do: 11
  def encode_frame_rejection_reason(:decode_failure), do: 12
  def encode_frame_rejection_reason(:out_of_transaction_command), do: 13
  def encode_frame_rejection_reason(:invalid_row_splice), do: 14
  def encode_frame_rejection_reason(:resource_policy), do: 15
  def encode_frame_rejection_reason(:unknown), do: 255
  def encode_frame_rejection_reason(_), do: 255

  @spec encode_application_quit_decision(atom()) :: non_neg_integer()
  def encode_application_quit_decision(:save), do: 0
  def encode_application_quit_decision(:discard), do: 1
  def encode_application_quit_decision(:cancel), do: 2
  def encode_application_quit_decision(_), do: 2

  @spec encode_application_quit_outcome(atom()) :: non_neg_integer()
  def encode_application_quit_outcome(:needs_decision), do: 0
  def encode_application_quit_outcome(:proceeding), do: 1
  def encode_application_quit_outcome(:cancelled), do: 2
  def encode_application_quit_outcome(:save_failed), do: 3
  def encode_application_quit_outcome(_), do: 2

  @spec encode_frame_rejection_disposition(atom()) :: non_neg_integer()
  def encode_frame_rejection_disposition(:retryable_recovery), do: 1
  def encode_frame_rejection_disposition(:targeted_replacement), do: 2
  def encode_frame_rejection_disposition(:adapted_retry), do: 3
  def encode_frame_rejection_disposition(:terminal_frontend_failure), do: 4
  def encode_frame_rejection_disposition(_), do: 4

  @spec encode_resource_policy_dimension(atom()) :: non_neg_integer()
  def encode_resource_policy_dimension(:unknown), do: 0
  def encode_resource_policy_dimension(:frame_bytes), do: 1
  def encode_resource_policy_dimension(:frame_commands), do: 2
  def encode_resource_policy_dimension(:window_rows), do: 3
  def encode_resource_policy_dimension(_), do: 0

  @spec encode_completion_kind(atom()) :: non_neg_integer()
  def encode_completion_kind(:unknown), do: 0
  def encode_completion_kind(:function), do: 1
  def encode_completion_kind(:method), do: 2
  def encode_completion_kind(:variable), do: 3
  def encode_completion_kind(:field), do: 4
  def encode_completion_kind(:module), do: 5
  def encode_completion_kind(:keyword), do: 7
  def encode_completion_kind(:snippet), do: 8
  def encode_completion_kind(:constant), do: 9
  def encode_completion_kind(:struct), do: 11
  def encode_completion_kind(:enum), do: 12
  def encode_completion_kind(_), do: 0

  @spec encode_picker_key_preview(atom()) :: non_neg_integer()
  def encode_picker_key_preview(:none), do: 0
  def encode_picker_key_preview(:next), do: 1
  def encode_picker_key_preview(:previous), do: 2
  def encode_picker_key_preview(:completion), do: 3
  def encode_picker_key_preview(_), do: 0

  @spec encode_picker_status_tone(atom()) :: non_neg_integer()
  def encode_picker_status_tone(:none), do: 0
  def encode_picker_status_tone(:ready), do: 1
  def encode_picker_status_tone(:warn), do: 2
  def encode_picker_status_tone(:error), do: 3
  def encode_picker_status_tone(:checking), do: 4
  def encode_picker_status_tone(:neutral), do: 5
  def encode_picker_status_tone(_), do: 0

  @spec encode_git_file_status(atom()) :: non_neg_integer()
  def encode_git_file_status(:unknown), do: 0
  def encode_git_file_status(:modified), do: 1
  def encode_git_file_status(:added), do: 2
  def encode_git_file_status(:deleted), do: 3
  def encode_git_file_status(:renamed), do: 4
  def encode_git_file_status(:copied), do: 5
  def encode_git_file_status(:untracked), do: 6
  def encode_git_file_status(:conflict), do: 7
  def encode_git_file_status(_), do: 0

  @spec encode_notification_level(atom()) :: non_neg_integer()
  def encode_notification_level(:info), do: 0
  def encode_notification_level(:warning), do: 1
  def encode_notification_level(:error), do: 2
  def encode_notification_level(:success), do: 3
  def encode_notification_level(:progress), do: 4
  def encode_notification_level(_), do: 0

  @spec encode_extension_overlay_shape(atom()) :: non_neg_integer()
  def encode_extension_overlay_shape(:cursor), do: 0
  def encode_extension_overlay_shape(:cursor_with_label), do: 1
  def encode_extension_overlay_shape(:label), do: 2
  def encode_extension_overlay_shape(:indicator), do: 3
  def encode_extension_overlay_shape(_), do: 3

  @spec encode_operation_kind(atom()) :: non_neg_integer()
  def encode_operation_kind(:unknown), do: 0
  def encode_operation_kind(:external_format), do: 1
  def encode_operation_kind(:git_stage), do: 2
  def encode_operation_kind(:git_unstage), do: 3
  def encode_operation_kind(:git_discard), do: 4
  def encode_operation_kind(:git_stage_all), do: 5
  def encode_operation_kind(:git_unstage_all), do: 6
  def encode_operation_kind(:git_commit), do: 7
  def encode_operation_kind(:lsp_references), do: 8
  def encode_operation_kind(:lsp_rename), do: 9
  def encode_operation_kind(_), do: 0

  @spec encode_operation_status(atom()) :: non_neg_integer()
  def encode_operation_status(:pending), do: 1
  def encode_operation_status(:queued), do: 2
  def encode_operation_status(:running), do: 3
  def encode_operation_status(:success), do: 4
  def encode_operation_status(:error), do: 5
  def encode_operation_status(:timeout), do: 6
  def encode_operation_status(:canceled), do: 7
  def encode_operation_status(:stale), do: 8
  def encode_operation_status(_), do: 1

  @spec encode_structured_list_surface(atom()) :: non_neg_integer()
  def encode_structured_list_surface(:diagnostics), do: 0
  def encode_structured_list_surface(:quickfix), do: 1
  def encode_structured_list_surface(:output), do: 2
  def encode_structured_list_surface(:install_output), do: 3
  def encode_structured_list_surface(:observatory), do: 4
  def encode_structured_list_surface(:edit_timeline), do: 5
  def encode_structured_list_surface(:extension_sidebar), do: 7
  def encode_structured_list_surface(:snapshot_drawer), do: 8
  def encode_structured_list_surface(:remote_nodes_popover), do: 9
  def encode_structured_list_surface(_), do: 0

  @spec encode_structured_list_placement(atom()) :: non_neg_integer()
  def encode_structured_list_placement(:drawer), do: 0
  def encode_structured_list_placement(:sidebar), do: 1
  def encode_structured_list_placement(:strip), do: 2
  def encode_structured_list_placement(:sidebar_right), do: 3
  def encode_structured_list_placement(:popover), do: 4
  def encode_structured_list_placement(_), do: 0

  @spec encode_chrome_anchor(atom()) :: non_neg_integer()
  def encode_chrome_anchor(:none), do: 0
  def encode_chrome_anchor(:modeline_mcp), do: 1
  def encode_chrome_anchor(:header_nodes), do: 2
  def encode_chrome_anchor(:modeline_nodes), do: 3
  def encode_chrome_anchor(_), do: 0

  @spec encode_structured_list_status(atom()) :: non_neg_integer()
  def encode_structured_list_status(:ready), do: 0
  def encode_structured_list_status(:loading), do: 1
  def encode_structured_list_status(:empty), do: 2
  def encode_structured_list_status(:error), do: 3
  def encode_structured_list_status(:waiting), do: 4
  def encode_structured_list_status(:working), do: 5
  def encode_structured_list_status(_), do: 0

  @spec encode_structured_list_control_kind(atom()) :: non_neg_integer()
  def encode_structured_list_control_kind(:toolbar), do: 0
  def encode_structured_list_control_kind(:filter), do: 1
  def encode_structured_list_control_kind(:footer), do: 2
  def encode_structured_list_control_kind(:row_action), do: 3
  def encode_structured_list_control_kind(_), do: 0

  @spec encode_structured_list_tone(atom()) :: non_neg_integer()
  def encode_structured_list_tone(:none), do: 0
  def encode_structured_list_tone(:accent), do: 1
  def encode_structured_list_tone(:error), do: 2
  def encode_structured_list_tone(:warning), do: 3
  def encode_structured_list_tone(:info), do: 4
  def encode_structured_list_tone(:hint), do: 5
  def encode_structured_list_tone(:success), do: 6
  def encode_structured_list_tone(:muted), do: 7
  def encode_structured_list_tone(_), do: 0

  @spec encode_structured_list_glyph(atom()) :: non_neg_integer()
  def encode_structured_list_glyph(:none), do: 0
  def encode_structured_list_glyph(:error), do: 1
  def encode_structured_list_glyph(:warning), do: 2
  def encode_structured_list_glyph(:info), do: 3
  def encode_structured_list_glyph(:hint), do: 4
  def encode_structured_list_glyph(:current_arrow), do: 5
  def encode_structured_list_glyph(:waiting), do: 6
  def encode_structured_list_glyph(:working), do: 7
  def encode_structured_list_glyph(:done), do: 8
  def encode_structured_list_glyph(:failed), do: 9
  def encode_structured_list_glyph(:supervisor), do: 10
  def encode_structured_list_glyph(:buffer), do: 11
  def encode_structured_list_glyph(:agent_session), do: 12
  def encode_structured_list_glyph(:lsp), do: 13
  def encode_structured_list_glyph(:service), do: 14
  def encode_structured_list_glyph(:worker), do: 15
  def encode_structured_list_glyph(:git_modified), do: 16
  def encode_structured_list_glyph(:git_added), do: 17
  def encode_structured_list_glyph(:git_deleted), do: 18
  def encode_structured_list_glyph(:git_renamed), do: 19
  def encode_structured_list_glyph(:git_copied), do: 20
  def encode_structured_list_glyph(:git_untracked), do: 21
  def encode_structured_list_glyph(:git_conflicted), do: 22
  def encode_structured_list_glyph(:debug), do: 23
  def encode_structured_list_glyph(_), do: 0

  @spec encode_gutter_blame_mode(atom()) :: non_neg_integer()
  def encode_gutter_blame_mode(:snapshot), do: 0
  def encode_gutter_blame_mode(:retain), do: 1
  def encode_gutter_blame_mode(:splice), do: 2
  def encode_gutter_blame_mode(_), do: 0

  @spec encode_gutter_blame_role(atom()) :: non_neg_integer()
  def encode_gutter_blame_role(:unavailable), do: 0
  def encode_gutter_blame_role(:commit), do: 1
  def encode_gutter_blame_role(:uncommitted), do: 2
  def encode_gutter_blame_role(:minga), do: 3
  def encode_gutter_blame_role(:stale), do: 4
  def encode_gutter_blame_role(:mixed), do: 5
  def encode_gutter_blame_role(_), do: 0

  @spec encode_popover_card_surface(atom()) :: non_neg_integer()
  def encode_popover_card_surface(:hover), do: 128
  def encode_popover_card_surface(:signature_help), do: 129
  def encode_popover_card_surface(:float_popup), do: 130
  def encode_popover_card_surface(:extension_panel), do: 131
  def encode_popover_card_surface(:mcp_status), do: 132
  def encode_popover_card_surface(_), do: 128

  @spec encode_popover_placement(atom()) :: non_neg_integer()
  def encode_popover_placement(:anchored_above), do: 0
  def encode_popover_placement(:anchored_below), do: 1
  def encode_popover_placement(:floating), do: 2
  def encode_popover_placement(:dock_bottom), do: 3
  def encode_popover_placement(:dock_right), do: 4
  def encode_popover_placement(:anchored_chrome), do: 5
  def encode_popover_placement(_), do: 0

  @spec encode_popover_size(atom()) :: non_neg_integer()
  def encode_popover_size(:compact), do: 0
  def encode_popover_size(:medium), do: 1
  def encode_popover_size(:large), do: 2
  def encode_popover_size(_), do: 1

  @spec encode_popover_extent_kind(atom()) :: non_neg_integer()
  def encode_popover_extent_kind(:auto), do: 0
  def encode_popover_extent_kind(:percent), do: 1
  def encode_popover_extent_kind(:lines), do: 2
  def encode_popover_extent_kind(_), do: 0

  @spec encode_popover_tone(atom()) :: non_neg_integer()
  def encode_popover_tone(:none), do: 0
  def encode_popover_tone(:accent), do: 1
  def encode_popover_tone(:muted), do: 2
  def encode_popover_tone(:error), do: 3
  def encode_popover_tone(:warning), do: 4
  def encode_popover_tone(:info), do: 5
  def encode_popover_tone(:hint), do: 6
  def encode_popover_tone(:done), do: 7
  def encode_popover_tone(:minga), do: 8
  def encode_popover_tone(:syntax_keyword), do: 16
  def encode_popover_tone(:syntax_function), do: 17
  def encode_popover_tone(:syntax_type), do: 18
  def encode_popover_tone(:syntax_string), do: 19
  def encode_popover_tone(:syntax_number), do: 20
  def encode_popover_tone(:syntax_comment), do: 21
  def encode_popover_tone(:syntax_operator), do: 22
  def encode_popover_tone(:syntax_constant), do: 23
  def encode_popover_tone(:syntax_variable), do: 24
  def encode_popover_tone(:syntax_punctuation), do: 25
  def encode_popover_tone(:syntax_attribute), do: 26
  def encode_popover_tone(:syntax_module), do: 27
  def encode_popover_tone(_), do: 0

  @spec encode_popover_block_kind(atom()) :: non_neg_integer()
  def encode_popover_block_kind(:paragraph), do: 0
  def encode_popover_block_kind(:heading), do: 1
  def encode_popover_block_kind(:code), do: 2
  def encode_popover_block_kind(:code_header), do: 3
  def encode_popover_block_kind(:blockquote), do: 4
  def encode_popover_block_kind(:list_item), do: 5
  def encode_popover_block_kind(:rule), do: 6
  def encode_popover_block_kind(:key_value), do: 7
  def encode_popover_block_kind(:table_header), do: 8
  def encode_popover_block_kind(:table_row), do: 9
  def encode_popover_block_kind(:progress), do: 10
  def encode_popover_block_kind(:tree_row), do: 11
  def encode_popover_block_kind(:empty), do: 12
  def encode_popover_block_kind(_), do: 0

  @spec encode_onboarding_editing_model(atom()) :: non_neg_integer()
  def encode_onboarding_editing_model(:vim), do: 0
  def encode_onboarding_editing_model(:cua), do: 1
  def encode_onboarding_editing_model(_), do: 0

  @spec encode_onboarding_custom_font_status(atom()) :: non_neg_integer()
  def encode_onboarding_custom_font_status(:empty), do: 0
  def encode_onboarding_custom_font_status(:found), do: 1
  def encode_onboarding_custom_font_status(:not_found), do: 2
  def encode_onboarding_custom_font_status(_), do: 0

  @spec encode_onboarding_twist_kind(atom()) :: non_neg_integer()
  def encode_onboarding_twist_kind(:none), do: 0
  def encode_onboarding_twist_kind(:single), do: 1
  def encode_onboarding_twist_kind(:head), do: 2
  def encode_onboarding_twist_kind(:body), do: 3
  def encode_onboarding_twist_kind(:last), do: 4
  def encode_onboarding_twist_kind(_), do: 0

  @spec encode_onboarding_tone(atom()) :: non_neg_integer()
  def encode_onboarding_tone(:none), do: 0
  def encode_onboarding_tone(:accent), do: 1
  def encode_onboarding_tone(:muted), do: 2
  def encode_onboarding_tone(:error), do: 3
  def encode_onboarding_tone(:warning), do: 4
  def encode_onboarding_tone(:info), do: 5
  def encode_onboarding_tone(:hint), do: 6
  def encode_onboarding_tone(:done), do: 7
  def encode_onboarding_tone(:minga), do: 8
  def encode_onboarding_tone(:syntax_keyword), do: 16
  def encode_onboarding_tone(:syntax_function), do: 17
  def encode_onboarding_tone(:syntax_type), do: 18
  def encode_onboarding_tone(:syntax_string), do: 19
  def encode_onboarding_tone(:syntax_number), do: 20
  def encode_onboarding_tone(:syntax_comment), do: 21
  def encode_onboarding_tone(:syntax_operator), do: 22
  def encode_onboarding_tone(:syntax_constant), do: 23
  def encode_onboarding_tone(:syntax_variable), do: 24
  def encode_onboarding_tone(:syntax_punctuation), do: 25
  def encode_onboarding_tone(:syntax_attribute), do: 26
  def encode_onboarding_tone(:syntax_module), do: 27
  def encode_onboarding_tone(_), do: 0

  @spec encode_onboarding_ai_cli_status(atom()) :: non_neg_integer()
  def encode_onboarding_ai_cli_status(:unknown), do: 0
  def encode_onboarding_ai_cli_status(:detected), do: 1
  def encode_onboarding_ai_cli_status(:missing), do: 2
  def encode_onboarding_ai_cli_status(_), do: 0

  @spec encode_onboarding_apple_intelligence_status(atom()) :: non_neg_integer()
  def encode_onboarding_apple_intelligence_status(:checking), do: 0
  def encode_onboarding_apple_intelligence_status(:available), do: 1
  def encode_onboarding_apple_intelligence_status(:unavailable), do: 2
  def encode_onboarding_apple_intelligence_status(_), do: 0

  @spec encode_onboarding_oauth_status(atom()) :: non_neg_integer()
  def encode_onboarding_oauth_status(:idle), do: 0
  def encode_onboarding_oauth_status(:waiting), do: 1
  def encode_onboarding_oauth_status(:signed_in), do: 2
  def encode_onboarding_oauth_status(:failed), do: 3
  def encode_onboarding_oauth_status(_), do: 0

  @spec encode_onboarding_gateway_verify_status(atom()) :: non_neg_integer()
  def encode_onboarding_gateway_verify_status(:idle), do: 0
  def encode_onboarding_gateway_verify_status(:verifying), do: 1
  def encode_onboarding_gateway_verify_status(:verified), do: 2
  def encode_onboarding_gateway_verify_status(:failed), do: 3
  def encode_onboarding_gateway_verify_status(_), do: 0

  @spec encode_onboarding_gateway_update_kind(atom()) :: non_neg_integer()
  def encode_onboarding_gateway_update_kind(:set_name), do: 0
  def encode_onboarding_gateway_update_kind(:set_base_url), do: 1
  def encode_onboarding_gateway_update_kind(:set_token), do: 2
  def encode_onboarding_gateway_update_kind(:toggle_model), do: 3
  def encode_onboarding_gateway_update_kind(:upsert_manual_model), do: 4
  def encode_onboarding_gateway_update_kind(:remove_manual_model), do: 5
  def encode_onboarding_gateway_update_kind(_), do: 0

  @spec encode_onboarding_finish_phase(atom()) :: non_neg_integer()
  def encode_onboarding_finish_phase(:idle), do: 0
  def encode_onboarding_finish_phase(:running), do: 1
  def encode_onboarding_finish_phase(:completed), do: 2
  def encode_onboarding_finish_phase(:failed), do: 3
  def encode_onboarding_finish_phase(_), do: 0

  @spec encode_onboarding_apply_outcome(atom()) :: non_neg_integer()
  def encode_onboarding_apply_outcome(:pending), do: 0
  def encode_onboarding_apply_outcome(:applied), do: 1
  def encode_onboarding_apply_outcome(:rejected), do: 2
  def encode_onboarding_apply_outcome(:partially_applied), do: 3
  def encode_onboarding_apply_outcome(:saved_for_next_launch), do: 4
  def encode_onboarding_apply_outcome(_), do: 0

  @spec encode_onboarding_mcp_mode(atom()) :: non_neg_integer()
  def encode_onboarding_mcp_mode(:off), do: 0
  def encode_onboarding_mcp_mode(:read_only), do: 1
  def encode_onboarding_mcp_mode(:sessions), do: 2
  def encode_onboarding_mcp_mode(_), do: 0

  @spec encode_onboarding_mcp_harness_result(atom()) :: non_neg_integer()
  def encode_onboarding_mcp_harness_result(:none), do: 0
  def encode_onboarding_mcp_harness_result(:configured), do: 1
  def encode_onboarding_mcp_harness_result(:failed), do: 2
  def encode_onboarding_mcp_harness_result(:skipped), do: 3
  def encode_onboarding_mcp_harness_result(_), do: 0

  @spec encode_onboarding_approval_mode(atom()) :: non_neg_integer()
  def encode_onboarding_approval_mode(:none), do: 0
  def encode_onboarding_approval_mode(:destructive), do: 1
  def encode_onboarding_approval_mode(:all_preserved), do: 2
  def encode_onboarding_approval_mode(_), do: 0

  @spec encode_onboarding_extension_source(atom()) :: non_neg_integer()
  def encode_onboarding_extension_source(:hex), do: 0
  def encode_onboarding_extension_source(:git), do: 1
  def encode_onboarding_extension_source(_), do: 0

  @spec encode_onboarding_finish_task_status(atom()) :: non_neg_integer()
  def encode_onboarding_finish_task_status(:pending), do: 0
  def encode_onboarding_finish_task_status(:running), do: 1
  def encode_onboarding_finish_task_status(:done), do: 2
  def encode_onboarding_finish_task_status(:background), do: 3
  def encode_onboarding_finish_task_status(:saved_for_next_launch), do: 4
  def encode_onboarding_finish_task_status(:blocked), do: 5
  def encode_onboarding_finish_task_status(:failed), do: 6
  def encode_onboarding_finish_task_status(_), do: 0

  @spec encode_agent_queue_action(atom()) :: non_neg_integer()
  def encode_agent_queue_action(:select), do: 0
  def encode_agent_queue_action(:remove), do: 1
  def encode_agent_queue_action(:paste_after), do: 2
  def encode_agent_queue_action(:paste_before), do: 3
  def encode_agent_queue_action(:edit), do: 4
  def encode_agent_queue_action(:close), do: 5
  def encode_agent_queue_action(:composer), do: 6
  def encode_agent_queue_action(:send_now), do: 7
  def encode_agent_queue_action(:unknown), do: 255
  def encode_agent_queue_action(_), do: 255

  @spec encode_gui_picker_row_layout(atom()) :: non_neg_integer()
  def encode_gui_picker_row_layout(:inline), do: 0
  def encode_gui_picker_row_layout(:aligned_rail), do: 1
  def encode_gui_picker_row_layout(:aligned_value_rail), do: 2
  def encode_gui_picker_row_layout(_), do: 0

  @spec encode_gui_picker_label_style(atom()) :: non_neg_integer()
  def encode_gui_picker_label_style(:proportional), do: 0
  def encode_gui_picker_label_style(:monospaced), do: 1
  def encode_gui_picker_label_style(_), do: 0

  @spec encode_agent_working_folder_kind(atom()) :: non_neg_integer()
  def encode_agent_working_folder_kind(:unavailable), do: 0
  def encode_agent_working_folder_kind(:scratch), do: 1
  def encode_agent_working_folder_kind(:project), do: 2
  def encode_agent_working_folder_kind(:folder), do: 3
  def encode_agent_working_folder_kind(_), do: 0

  @spec encode_agent_remote_connection_status(atom()) :: non_neg_integer()
  def encode_agent_remote_connection_status(:local), do: 0
  def encode_agent_remote_connection_status(:connected), do: 1
  def encode_agent_remote_connection_status(:reconnecting), do: 2
  def encode_agent_remote_connection_status(:disconnected), do: 3
  def encode_agent_remote_connection_status(:ended), do: 4
  def encode_agent_remote_connection_status(:unavailable), do: 5
  def encode_agent_remote_connection_status(_), do: 0

  @spec encode_agent_send_error_recovery_kind(atom()) :: non_neg_integer()
  def encode_agent_send_error_recovery_kind(:none), do: 0
  def encode_agent_send_error_recovery_kind(:retry), do: 1
  def encode_agent_send_error_recovery_kind(:sign_in), do: 2
  def encode_agent_send_error_recovery_kind(:choose_model), do: 3
  def encode_agent_send_error_recovery_kind(:open_messages), do: 4
  def encode_agent_send_error_recovery_kind(_), do: 0

  @spec encode_draft_attachment_kind(atom()) :: non_neg_integer()
  def encode_draft_attachment_kind(:selection), do: 0
  def encode_draft_attachment_kind(:buffer), do: 1
  def encode_draft_attachment_kind(:file), do: 2
  def encode_draft_attachment_kind(:diagnostics), do: 3
  def encode_draft_attachment_kind(_), do: 2

  @spec encode_subagent_setting_source(atom()) :: non_neg_integer()
  def encode_subagent_setting_source(:unavailable), do: 0
  def encode_subagent_setting_source(:unsupported), do: 1
  def encode_subagent_setting_source(:inherited), do: 2
  def encode_subagent_setting_source(:explicit), do: 3
  def encode_subagent_setting_source(_), do: 0

  @spec encode_brief_markdown_block_kind(atom()) :: non_neg_integer()
  def encode_brief_markdown_block_kind(:paragraph), do: 1
  def encode_brief_markdown_block_kind(:heading), do: 2
  def encode_brief_markdown_block_kind(:list_item), do: 3
  def encode_brief_markdown_block_kind(:blockquote), do: 4
  def encode_brief_markdown_block_kind(:rule), do: 5
  def encode_brief_markdown_block_kind(:spacer), do: 6
  def encode_brief_markdown_block_kind(:code_block), do: 7
  def encode_brief_markdown_block_kind(:table), do: 8
  def encode_brief_markdown_block_kind(_), do: 1

  @spec encode_brief_table_alignment(atom()) :: non_neg_integer()
  def encode_brief_table_alignment(:none), do: 0
  def encode_brief_table_alignment(:left), do: 1
  def encode_brief_table_alignment(:center), do: 2
  def encode_brief_table_alignment(:right), do: 3
  def encode_brief_table_alignment(_), do: 0

  @spec encode_header_bar_project_kind(atom()) :: non_neg_integer()
  def encode_header_bar_project_kind(:none), do: 0
  def encode_header_bar_project_kind(:project), do: 1
  def encode_header_bar_project_kind(:folder), do: 2
  def encode_header_bar_project_kind(_), do: 0

  @spec encode_header_bar_agent_state(atom()) :: non_neg_integer()
  def encode_header_bar_agent_state(:needs_you), do: 0
  def encode_header_bar_agent_state(:working), do: 1
  def encode_header_bar_agent_state(:failed), do: 2
  def encode_header_bar_agent_state(:waiting), do: 3
  def encode_header_bar_agent_state(:to_review), do: 4
  def encode_header_bar_agent_state(_), do: 0

  @spec encode_header_bar_nodes_severity(atom()) :: non_neg_integer()
  def encode_header_bar_nodes_severity(:healthy), do: 0
  def encode_header_bar_nodes_severity(:warning), do: 1
  def encode_header_bar_nodes_severity(:failure), do: 2
  def encode_header_bar_nodes_severity(_), do: 0

  @spec encode_thinking_option(map()) :: iodata()
  def encode_thinking_option(model), do: encode_thinking_option(model, :thinking_option, [])

  @spec encode_thinking_option(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_thinking_option(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:level | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :level)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
    ]
  end

  @spec encode_composer_hint(map()) :: iodata()
  def encode_composer_hint(model), do: encode_composer_hint(model, :composer_hint, [])

  @spec encode_composer_hint(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_composer_hint(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:keys | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :keys)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:action | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :action)),
    ]
  end

  @spec encode_draft_attachment_item(map()) :: iodata()
  def encode_draft_attachment_item(model), do: encode_draft_attachment_item(model, :draft_attachment_item, [])

  @spec encode_draft_attachment_item(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_draft_attachment_item(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:row_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :row_id)),
      (fn value -> validate_uint!(command, [:kind | path], value, 255); <<value::8>> end).(encode_draft_attachment_kind(Map.fetch!(model, :kind))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> validate_uint!(command, [:byte_size | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :byte_size)),
    ]
  end

  @spec encode_rect(map()) :: iodata()
  def encode_rect(model), do: encode_rect(model, :rect, [])

  @spec encode_rect(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_rect(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :row)),
      (fn value -> validate_uint!(command, [:col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :col)),
      (fn value -> validate_uint!(command, [:width | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :width)),
      (fn value -> validate_uint!(command, [:height | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :height)),
    ]
  end

  @spec encode_span(map()) :: iodata()
  def encode_span(model), do: encode_span(model, :span, [])

  @spec encode_span(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_span(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:start_col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :start_col)),
      (fn value -> validate_uint!(command, [:end_col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :end_col)),
      (fn value -> validate_uint!(command, [:fg | path], value, 16777215); <<value::24>> end).(Map.fetch!(model, :fg)),
      (fn value -> validate_uint!(command, [:bg | path], value, 16777215); <<value::24>> end).(Map.fetch!(model, :bg)),
      (fn value -> validate_uint!(command, [:attrs | path], value, 255); <<value::8>> end).(Map.fetch!(model, :attrs)),
      (fn value -> validate_uint!(command, [:font_weight | path], value, 255); <<value::8>> end).(Map.fetch!(model, :font_weight)),
      (fn value -> validate_uint!(command, [:font_id | path], value, 255); <<value::8>> end).(Map.fetch!(model, :font_id)),
    ]
  end

  @spec encode_row(map()) :: iodata()
  def encode_row(model), do: encode_row(model, :row, [])

  @spec encode_row(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_row(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:row_type | path], value, 255); <<value::8>> end).(Map.fetch!(model, :row_type)),
      (fn value -> validate_uint!(command, [:row_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :row_id)),
      (fn value -> validate_uint!(command, [:buf_line | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :buf_line)),
      (fn value -> validate_uint!(command, [:content_hash | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :content_hash)),
      (fn value -> validate_uint!(command, [:source_lines | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :source_lines)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:text | path], byte_size(bin), 4294967295); <<byte_size(bin)::32, bin::binary>> end).(Map.fetch!(model, :text)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:spans | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_span(value, command, [index | [:spans | path]]) end)] end).(Map.fetch!(model, :spans)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:inline_objects | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_inline_object(value, command, [index | [:inline_objects | path]]) end)] end).(Map.fetch!(model, :inline_objects)),
    ]
  end

  @spec encode_inline_object(map()) :: iodata()
  def encode_inline_object(model), do: encode_inline_object(model, :inline_object, [])

  @spec encode_inline_object(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_inline_object(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:start_col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :start_col)),
      (fn value -> validate_uint!(command, [:end_col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :end_col)),
      (fn value -> validate_uint!(command, [:kind | path], value, 255); <<value::8>> end).(Map.fetch!(model, :kind)),
      (fn value -> validate_uint!(command, [:object_id | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :object_id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:accessibility_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :accessibility_label)),
    ]
  end

  @spec encode_search_match(map()) :: iodata()
  def encode_search_match(model), do: encode_search_match(model, :search_match, [])

  @spec encode_search_match(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_search_match(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :row)),
      (fn value -> validate_uint!(command, [:start_col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :start_col)),
      (fn value -> validate_uint!(command, [:end_col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :end_col)),
      (fn value -> validate_uint!(command, [:is_current | path], value, 255); <<value::8>> end).(Map.fetch!(model, :is_current)),
    ]
  end

  @spec encode_diagnostic_range(map()) :: iodata()
  def encode_diagnostic_range(model), do: encode_diagnostic_range(model, :diagnostic_range, [])

  @spec encode_diagnostic_range(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_diagnostic_range(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:start_row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :start_row)),
      (fn value -> validate_uint!(command, [:start_col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :start_col)),
      (fn value -> validate_uint!(command, [:end_row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :end_row)),
      (fn value -> validate_uint!(command, [:end_col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :end_col)),
      (fn value -> validate_uint!(command, [:severity | path], value, 255); <<value::8>> end).(Map.fetch!(model, :severity)),
    ]
  end

  @spec encode_hidden_row_range(map()) :: iodata()
  def encode_hidden_row_range(model), do: encode_hidden_row_range(model, :hidden_row_range, [])

  @spec encode_hidden_row_range(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_hidden_row_range(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:start_row | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :start_row)),
      (fn value -> validate_uint!(command, [:row_count | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :row_count)),
    ]
  end

  @spec encode_accessibility_range(map()) :: iodata()
  def encode_accessibility_range(model), do: encode_accessibility_range(model, :accessibility_range, [])

  @spec encode_accessibility_range(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_accessibility_range(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :row)),
      (fn value -> validate_uint!(command, [:start_utf16 | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :start_utf16)),
      (fn value -> validate_uint!(command, [:end_utf16 | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :end_utf16)),
    ]
  end

  @spec encode_document_highlight(map()) :: iodata()
  def encode_document_highlight(model), do: encode_document_highlight(model, :document_highlight, [])

  @spec encode_document_highlight(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_document_highlight(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:start_row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :start_row)),
      (fn value -> validate_uint!(command, [:start_col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :start_col)),
      (fn value -> validate_uint!(command, [:end_row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :end_row)),
      (fn value -> validate_uint!(command, [:end_col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :end_col)),
      (fn value -> validate_uint!(command, [:kind | path], value, 255); <<value::8>> end).(Map.fetch!(model, :kind)),
    ]
  end

  @spec encode_annotation(map()) :: iodata()
  def encode_annotation(model), do: encode_annotation(model, :annotation, [])

  @spec encode_annotation(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_annotation(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :row)),
      (fn value -> validate_uint!(command, [:kind | path], value, 255); <<value::8>> end).(Map.fetch!(model, :kind)),
      (fn value -> validate_uint!(command, [:fg | path], value, 16777215); <<value::24>> end).(Map.fetch!(model, :fg)),
      (fn value -> validate_uint!(command, [:bg | path], value, 16777215); <<value::24>> end).(Map.fetch!(model, :bg)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:text | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :text)),
    ]
  end

  @spec encode_pane_file_identity(map()) :: iodata()
  def encode_pane_file_identity(model), do: encode_pane_file_identity(model, :pane_file_identity, [])

  @spec encode_pane_file_identity(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_pane_file_identity(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:basename | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :basename)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:directory | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :directory)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:qualifier | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :qualifier)),
    ]
  end

  @spec encode_pane_file_icon(map()) :: iodata()
  def encode_pane_file_icon(model), do: encode_pane_file_icon(model, :pane_file_icon, [])

  @spec encode_pane_file_icon(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_pane_file_icon(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:icon | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :icon)),
      (fn value -> validate_uint!(command, [:color | path], value, 16777215); <<value::24>> end).(Map.fetch!(model, :color)),
    ]
  end

  @spec encode_pane_review_source(map()) :: iodata()
  def encode_pane_review_source(model), do: encode_pane_review_source(model, :pane_review_source, [])

  @spec encode_pane_review_source(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_pane_review_source(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:ordinal | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :ordinal)),
      (fn value -> validate_uint!(command, [:total | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :total)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:path | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :path)),
    ]
  end

  @spec encode_pane_review_frame(map()) :: iodata()
  def encode_pane_review_frame(model), do: encode_pane_review_frame(model, :pane_review_frame, [])

  @spec encode_pane_review_frame(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_pane_review_frame(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:title | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :title)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:footer | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :footer)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:keys | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :keys)),
    ]
  end

  @spec encode_pane_minga_cursor(map()) :: iodata()
  def encode_pane_minga_cursor(model), do: encode_pane_minga_cursor(model, :pane_minga_cursor, [])

  @spec encode_pane_minga_cursor(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_pane_minga_cursor(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:row_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :row_id)),
      (fn value -> validate_uint!(command, [:column | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :column)),
      (fn value -> validate_uint!(command, [:label_column | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :label_column)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:title | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :title)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:target | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :target)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
    ]
  end

  @spec encode_hit_region(map()) :: iodata()
  def encode_hit_region(model), do: encode_hit_region(model, :hit_region, [])

  @spec encode_hit_region(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_hit_region(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:kind | path], value, 255); <<value::8>> end).(Map.fetch!(model, :kind)),
      encode_rect(Map.fetch!(model, :rect), command, [:rect | path]),
      (fn value -> validate_uint!(command, [:id | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :id)),
    ]
  end

  @spec encode_surface_placement(map()) :: iodata()
  def encode_surface_placement(model), do: encode_surface_placement(model, :surface_placement, [])

  @spec encode_surface_placement(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_surface_placement(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:surface_id | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :surface_id)),
      encode_rect(Map.fetch!(model, :rect), command, [:rect | path]),
      (fn value -> validate_uint!(command, [:z | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :z)),
      (fn value -> validate_uint!(command, [:hit_kind | path], value, 255); <<value::8>> end).(Map.fetch!(model, :hit_kind)),
    ]
  end

  @spec encode_gutter_entry(map()) :: iodata()
  def encode_gutter_entry(model), do: encode_gutter_entry(model, :gutter_entry, [])

  @spec encode_gutter_entry(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gutter_entry(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:buf_line | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :buf_line)),
      (fn value -> validate_uint!(command, [:display_type | path], value, 255); <<value::8>> end).(Map.fetch!(model, :display_type)),
      (fn value -> validate_uint!(command, [:sign_type | path], value, 255); <<value::8>> end).(Map.fetch!(model, :sign_type)),
      (fn value -> validate_uint!(command, [:fold_end_line | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :fold_end_line)),
      if Map.fetch!(model, :sign_type) == 8 do
        [
          (fn value -> validate_uint!(command, [:sign_fg | path], value, 16777215); <<value::24>> end).(Map.fetch!(model, :sign_fg)),
          (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:sign_text | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :sign_text)),
        ]
      else
        []
      end
    ]
  end

  @spec encode_gutter_diagnostic_mark(map()) :: iodata()
  def encode_gutter_diagnostic_mark(model), do: encode_gutter_diagnostic_mark(model, :gutter_diagnostic_mark, [])

  @spec encode_gutter_diagnostic_mark(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gutter_diagnostic_mark(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:line | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :line)),
      (fn value -> validate_uint!(command, [:severity | path], value, 255); <<value::8>> end).(Map.fetch!(model, :severity)),
    ]
  end

  @spec encode_gutter_review_mark(map()) :: iodata()
  def encode_gutter_review_mark(model), do: encode_gutter_review_mark(model, :gutter_review_mark, [])

  @spec encode_gutter_review_mark(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gutter_review_mark(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:row_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :row_id)),
      (fn value -> validate_uint!(command, [:kind | path], value, 255); <<value::8>> end).(Map.fetch!(model, :kind)),
    ]
  end

  @spec encode_gutter_authored_region(map()) :: iodata()
  def encode_gutter_authored_region(model), do: encode_gutter_authored_region(model, :gutter_authored_region, [])

  @spec encode_gutter_authored_region(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gutter_authored_region(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:role | path], value, 255); <<value::8>> end).(Map.fetch!(model, :role)),
      (fn value -> validate_uint!(command, [:unit | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :unit)),
      (fn value -> validate_uint!(command, [:first_line | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :first_line)),
      (fn value -> validate_uint!(command, [:first_column | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :first_column)),
      (fn value -> validate_uint!(command, [:last_line | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :last_line)),
    ]
  end

  @spec encode_gutter_authored_label(map()) :: iodata()
  def encode_gutter_authored_label(model), do: encode_gutter_authored_label(model, :gutter_authored_label, [])

  @spec encode_gutter_authored_label(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gutter_authored_label(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:unit | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :unit)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
    ]
  end

  @spec encode_gutter_blame_group(map()) :: iodata()
  def encode_gutter_blame_group(model), do: encode_gutter_blame_group(model, :gutter_blame_group, [])

  @spec encode_gutter_blame_group(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gutter_blame_group(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:group_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :group_id)),
      (fn value -> validate_uint!(command, [:line_count | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :line_count)),
      (fn value -> validate_uint!(command, [:role | path], value, 255); <<value::8>> end).(encode_gutter_blame_role(Map.fetch!(model, :role))),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
    ]
  end

  @spec encode_gutter_blame_splice_part(map()) :: iodata()
  def encode_gutter_blame_splice_part(model), do: encode_gutter_blame_splice_part(model, :gutter_blame_splice_part, [])

  @spec encode_gutter_blame_splice_part(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gutter_blame_splice_part(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:start_line | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :start_line)),
      (fn value -> validate_uint!(command, [:delete_line_count | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :delete_line_count)),
      (fn value -> validate_uint!(command, [:part | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :part)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:groups | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_gutter_blame_group(value, command, [index | [:groups | path]]) end)] end).(Map.fetch!(model, :groups)),
    ]
  end

  @spec encode_act_menu_row(map()) :: iodata()
  def encode_act_menu_row(model), do: encode_act_menu_row(model, :act_menu_row, [])

  @spec encode_act_menu_row(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_act_menu_row(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:id | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :key)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:hint | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :hint)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:detail | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :detail)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:section | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :section)),
      (fn value -> validate_uint!(command, [:destructive | path], value, 255); <<value::8>> end).(Map.fetch!(model, :destructive)),
    ]
  end

  @spec encode_modeline_segment(map()) :: iodata()
  def encode_modeline_segment(model), do: encode_modeline_segment(model, :modeline_segment, [])

  @spec encode_modeline_segment(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_modeline_segment(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:name | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :name)),
      (fn value -> validate_uint!(command, [:fg | path], value, 16777215); <<value::24>> end).(Map.fetch!(model, :fg)),
      (fn value -> validate_uint!(command, [:bg | path], value, 16777215); <<value::24>> end).(Map.fetch!(model, :bg)),
      (fn value -> validate_uint!(command, [:attrs | path], value, 255); <<value::8>> end).(Map.fetch!(model, :attrs)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:text | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :text)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:target | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :target)),
      (fn value -> validate_uint!(command, [:drop | path], value, 255); <<value::8>> end).(Map.fetch!(model, :drop)),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> validate_uint!(command, [:state | path], value, 255); <<value::8>> end).(Map.fetch!(model, :state)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:compact | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :compact)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :key)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:icon | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :icon)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:detail | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :detail)),
    ]
  end

  @spec encode_theme_color(map()) :: iodata()
  def encode_theme_color(model), do: encode_theme_color(model, :theme_color, [])

  @spec encode_theme_color(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_theme_color(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:slot | path], value, 255); <<value::8>> end).(Map.fetch!(model, :slot)),
      (fn value -> validate_uint!(command, [:color | path], value, 16777215); <<value::24>> end).(Map.fetch!(model, :color)),
    ]
  end

  @spec encode_completion_match_range(map()) :: iodata()
  def encode_completion_match_range(model), do: encode_completion_match_range(model, :completion_match_range, [])

  @spec encode_completion_match_range(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_completion_match_range(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:start | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :start)),
      (fn value -> validate_uint!(command, [:length | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :length)),
    ]
  end

  @spec encode_completion_item(map()) :: iodata()
  def encode_completion_item(model), do: encode_completion_item(model, :completion_item, [])

  @spec encode_completion_item(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_completion_item(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:kind | path], value, 255); <<value::8>> end).(encode_completion_kind(Map.fetch!(model, :kind))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:detail | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :detail)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:id | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:source | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :source)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:match_ranges | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_completion_match_range(value, command, [index | [:match_ranges | path]]) end)] end).(Map.fetch!(model, :match_ranges)),
    ]
  end

  @spec encode_picker_item(map()) :: iodata()
  def encode_picker_item(model), do: encode_picker_item(model, :picker_item, [])

  @spec encode_picker_item(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_picker_item(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:icon_color | path], value, 16777215); <<value::24>> end).(Map.fetch!(model, :icon_color)),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:description | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :description)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:annotation | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :annotation)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:match_positions | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> (fn value -> validate_uint!(command, [index | [:match_positions | path]], value, 65535); <<value::16>> end).(value) end)] end).(Map.fetch!(model, :match_positions)),
      (fn value -> validate_uint!(command, [:activation_id | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :activation_id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:status | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :status)),
      (fn value -> validate_uint!(command, [:status_tone | path], value, 255); <<value::8>> end).(encode_picker_status_tone(Map.fetch!(model, :status_tone))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:group | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :group)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:subgroup | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :subgroup)),
    ]
  end

  @spec encode_picker_item_columns(map()) :: iodata()
  def encode_picker_item_columns(model), do: encode_picker_item_columns(model, :picker_item_columns, [])

  @spec encode_picker_item_columns(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_picker_item_columns(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:item_index | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :item_index)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:primary | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :primary)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:secondary | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :secondary)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:tertiary | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :tertiary)),
    ]
  end

  @spec encode_picker_group_notice(map()) :: iodata()
  def encode_picker_group_notice(model), do: encode_picker_group_notice(model, :picker_group_notice, [])

  @spec encode_picker_group_notice(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_picker_group_notice(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:group | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :group)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:status | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :status)),
      (fn value -> validate_uint!(command, [:status_tone | path], value, 255); <<value::8>> end).(encode_picker_status_tone(Map.fetch!(model, :status_tone))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:message | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :message)),
    ]
  end

  @spec encode_empty_list_action(map()) :: iodata()
  def encode_empty_list_action(model), do: encode_empty_list_action(model, :empty_list_action, [])

  @spec encode_empty_list_action(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_empty_list_action(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:id | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:key | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :key)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
    ]
  end

  @spec encode_key_hint(map()) :: iodata()
  def encode_key_hint(model), do: encode_key_hint(model, :key_hint, [])

  @spec encode_key_hint(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_key_hint(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:keys | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :keys)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:word | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :word)),
    ]
  end

  @spec encode_empty_list(map()) :: iodata()
  def encode_empty_list(model), do: encode_empty_list(model, :empty_list, [])

  @spec encode_empty_list(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_empty_list(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:glyph | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :glyph)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:title | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :title)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:why | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :why)),
      (fn value -> validate_uint!(command, [:selected | path], value, 255); <<value::8>> end).(Map.fetch!(model, :selected)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:actions | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_empty_list_action(value, command, [index | [:actions | path]]) end)] end).(Map.fetch!(model, :actions)),
    ]
  end

  @spec encode_picker_key(map()) :: iodata()
  def encode_picker_key(model), do: encode_picker_key(model, :picker_key, [])

  @spec encode_picker_key(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_picker_key(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:codepoint | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :codepoint)),
      (fn value -> validate_uint!(command, [:modifiers | path], value, 255); <<value::8>> end).(Map.fetch!(model, :modifiers)),
      (fn value -> validate_uint!(command, [:preview | path], value, 255); <<value::8>> end).(encode_picker_key_preview(Map.fetch!(model, :preview))),
    ]
  end

  @spec encode_which_key_crumb(map()) :: iodata()
  def encode_which_key_crumb(model), do: encode_which_key_crumb(model, :which_key_crumb, [])

  @spec encode_which_key_crumb(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_which_key_crumb(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :key)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:path | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :path)),
    ]
  end

  @spec encode_which_key_hint(map()) :: iodata()
  def encode_which_key_hint(model), do: encode_which_key_hint(model, :which_key_hint, [])

  @spec encode_which_key_hint(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_which_key_hint(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :key)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
    ]
  end

  @spec encode_menu_bar_item(map()) :: iodata()
  def encode_menu_bar_item(model), do: encode_menu_bar_item(model, :menu_bar_item, [])

  @spec encode_menu_bar_item(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_menu_bar_item(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:path | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :path)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:section | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :section)),
      (fn value -> validate_uint!(command, [:kind | path], value, 255); <<value::8>> end).(Map.fetch!(model, :kind)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:command | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :command)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:platform_key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :platform_key)),
    ]
  end

  @spec encode_which_key_panel_entry(map()) :: iodata()
  def encode_which_key_panel_entry(model), do: encode_which_key_panel_entry(model, :which_key_panel_entry, [])

  @spec encode_which_key_panel_entry(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_which_key_panel_entry(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:kind | path], value, 255); <<value::8>> end).(Map.fetch!(model, :kind)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :key)),
      (fn value -> validate_uint!(command, [:codepoint | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :codepoint)),
      (fn value -> validate_uint!(command, [:modifiers | path], value, 255); <<value::8>> end).(Map.fetch!(model, :modifiers)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:section | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :section)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:count | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :count)),
      (fn value -> validate_uint!(command, [:count_tone | path], value, 255); <<value::8>> end).(Map.fetch!(model, :count_tone)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:platform_key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :platform_key)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:icon | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :icon)),
    ]
  end

  @spec encode_tasks_drawer_count(map()) :: iodata()
  def encode_tasks_drawer_count(model), do: encode_tasks_drawer_count(model, :tasks_drawer_count, [])

  @spec encode_tasks_drawer_count(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_tasks_drawer_count(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:state | path], value, 255); <<value::8>> end).(Map.fetch!(model, :state)),
      (fn value -> validate_uint!(command, [:count | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :count)),
    ]
  end

  @spec encode_tasks_drawer_hint(map()) :: iodata()
  def encode_tasks_drawer_hint(model), do: encode_tasks_drawer_hint(model, :tasks_drawer_hint, [])

  @spec encode_tasks_drawer_hint(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_tasks_drawer_hint(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :key)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
    ]
  end

  @spec encode_task_review_field(map()) :: iodata()
  def encode_task_review_field(model), do: encode_task_review_field(model, :task_review_field, [])

  @spec encode_task_review_field(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_task_review_field(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:role | path], value, 255); <<value::8>> end).(encode_task_review_field_role(Map.fetch!(model, :role))),
      (fn value -> validate_uint!(command, [:state | path], value, 255); <<value::8>> end).(Map.fetch!(model, :state)),
      (fn value -> validate_uint!(command, [:action | path], value, 255); <<value::8>> end).(Map.fetch!(model, :action)),
      (fn value -> validate_uint!(command, [:first_byte | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :first_byte)),
      (fn value -> validate_uint!(command, [:last_byte | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :last_byte)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:text | path], byte_size(bin), 4294967295); <<byte_size(bin)::32, bin::binary>> end).(Map.fetch!(model, :text)),
    ]
  end

  @spec encode_task_review_node(map()) :: iodata()
  def encode_task_review_node(model), do: encode_task_review_node(model, :task_review_node, [])

  @spec encode_task_review_node(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_task_review_node(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:id | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:parent_id | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :parent_id)),
      (fn value -> validate_uint!(command, [:kind | path], value, 255); <<value::8>> end).(encode_task_review_node_kind(Map.fetch!(model, :kind))),
      (fn value -> validate_uint!(command, [:line | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :line)),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:fields | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_task_review_field(value, command, [index | [:fields | path]]) end)] end).(Map.fetch!(model, :fields)),
    ]
  end

  @spec encode_task_review_fold(map()) :: iodata()
  def encode_task_review_fold(model), do: encode_task_review_fold(model, :task_review_fold, [])

  @spec encode_task_review_fold(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_task_review_fold(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:line | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :line)),
    ]
  end

  @spec encode_tasks_drawer_line(map()) :: iodata()
  def encode_tasks_drawer_line(model), do: encode_tasks_drawer_line(model, :tasks_drawer_line, [])

  @spec encode_tasks_drawer_line(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_tasks_drawer_line(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:text | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :text)),
      (fn value -> validate_uint!(command, [:number | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :number)),
    ]
  end

  @spec encode_tasks_drawer_row(map()) :: iodata()
  def encode_tasks_drawer_row(model), do: encode_tasks_drawer_row(model, :tasks_drawer_row, [])

  @spec encode_tasks_drawer_row(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_tasks_drawer_row(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:id | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :id)),
      (fn value -> validate_uint!(command, [:depth | path], value, 255); <<value::8>> end).(Map.fetch!(model, :depth)),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> validate_uint!(command, [:state | path], value, 255); <<value::8>> end).(Map.fetch!(model, :state)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:title | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :title)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:words | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :words)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:age | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :age)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:detail | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_tasks_drawer_line(value, command, [index | [:detail | path]]) end)] end).(Map.fetch!(model, :detail)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:actions | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_tasks_drawer_hint(value, command, [index | [:actions | path]]) end)] end).(Map.fetch!(model, :actions)),
      (fn value -> validate_uint!(command, [:approval_offer | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :approval_offer)),
    ]
  end

  @spec encode_structured_list_hint(map()) :: iodata()
  def encode_structured_list_hint(model), do: encode_structured_list_hint(model, :structured_list_hint, [])

  @spec encode_structured_list_hint(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_structured_list_hint(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :key)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:action_id | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :action_id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:accessibility_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :accessibility_label)),
    ]
  end

  @spec encode_structured_list_sample(map()) :: iodata()
  def encode_structured_list_sample(model), do: encode_structured_list_sample(model, :structured_list_sample, [])

  @spec encode_structured_list_sample(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_structured_list_sample(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:value | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :value)),
    ]
  end

  @spec encode_structured_list_banner(map()) :: iodata()
  def encode_structured_list_banner(model), do: encode_structured_list_banner(model, :structured_list_banner, [])

  @spec encode_structured_list_banner(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_structured_list_banner(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :id)),
      (fn value -> validate_uint!(command, [:tone | path], value, 255); <<value::8>> end).(encode_structured_list_tone(Map.fetch!(model, :tone))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:message | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :message)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:action_id | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :action_id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:action_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :action_label)),
    ]
  end

  @spec encode_structured_list_control(map()) :: iodata()
  def encode_structured_list_control(model), do: encode_structured_list_control(model, :structured_list_control, [])

  @spec encode_structured_list_control(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_structured_list_control(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:kind | path], value, 255); <<value::8>> end).(encode_structured_list_control_kind(Map.fetch!(model, :kind))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :key)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:value | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :value)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:action_id | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :action_id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:accessibility_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :accessibility_label)),
      (fn value -> validate_uint!(command, [:tone | path], value, 255); <<value::8>> end).(encode_structured_list_tone(Map.fetch!(model, :tone))),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
    ]
  end

  @spec encode_structured_list_row(map()) :: iodata()
  def encode_structured_list_row(model), do: encode_structured_list_row(model, :structured_list_row, [])

  @spec encode_structured_list_row(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_structured_list_row(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :id)),
      (fn value -> validate_uint!(command, [:parent_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :parent_id)),
      (fn value -> validate_uint!(command, [:depth | path], value, 255); <<value::8>> end).(Map.fetch!(model, :depth)),
      (fn value -> validate_uint!(command, [:glyph | path], value, 255); <<value::8>> end).(encode_structured_list_glyph(Map.fetch!(model, :glyph))),
      (fn value -> validate_uint!(command, [:tone | path], value, 255); <<value::8>> end).(encode_structured_list_tone(Map.fetch!(model, :tone))),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:icon | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :icon)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:title | path], byte_size(bin), 4294967295); <<byte_size(bin)::32, bin::binary>> end).(Map.fetch!(model, :title)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:subtitle | path], byte_size(bin), 4294967295); <<byte_size(bin)::32, bin::binary>> end).(Map.fetch!(model, :subtitle)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:badge | path], byte_size(bin), 4294967295); <<byte_size(bin)::32, bin::binary>> end).(Map.fetch!(model, :badge)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:meta | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :meta)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:samples | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_structured_list_sample(value, command, [index | [:samples | path]]) end)] end).(Map.fetch!(model, :samples)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:actions | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_structured_list_control(value, command, [index | [:actions | path]]) end)] end).(Map.fetch!(model, :actions)),
    ]
  end

  @spec encode_popover_action(map()) :: iodata()
  def encode_popover_action(model), do: encode_popover_action(model, :popover_action, [])

  @spec encode_popover_action(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_popover_action(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:action_id | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :action_id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :key)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:accessibility_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :accessibility_label)),
      (fn value -> validate_uint!(command, [:tone | path], value, 255); <<value::8>> end).(encode_popover_tone(Map.fetch!(model, :tone))),
    ]
  end

  @spec encode_popover_payload_action(map()) :: iodata()
  def encode_popover_payload_action(model), do: encode_popover_payload_action(model, :popover_payload_action, [])

  @spec encode_popover_payload_action(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_popover_payload_action(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:action_index | path], value, 255); <<value::8>> end).(Map.fetch!(model, :action_index)),
      (fn value -> validate_uint!(command, [:row_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :row_id)),
      (fn value -> validate_uint!(command, [:aux_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :aux_id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:payload | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :payload)),
    ]
  end

  @spec encode_popover_span(map()) :: iodata()
  def encode_popover_span(model), do: encode_popover_span(model, :popover_span, [])

  @spec encode_popover_span(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_popover_span(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:tone | path], value, 255); <<value::8>> end).(encode_popover_tone(Map.fetch!(model, :tone))),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> validate_uint!(command, [:link_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :link_id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:text | path], byte_size(bin), 4294967295); <<byte_size(bin)::32, bin::binary>> end).(Map.fetch!(model, :text)),
    ]
  end

  @spec encode_popover_cell(map()) :: iodata()
  def encode_popover_cell(model), do: encode_popover_cell(model, :popover_cell, [])

  @spec encode_popover_cell(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_popover_cell(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:text | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :text)),
    ]
  end

  @spec encode_new_project_step(map()) :: iodata()
  def encode_new_project_step(model), do: encode_new_project_step(model, :new_project_step, [])

  @spec encode_new_project_step(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_new_project_step(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
    ]
  end

  @spec encode_onboarding_step(map()) :: iodata()
  def encode_onboarding_step(model), do: encode_onboarding_step(model, :onboarding_step, [])

  @spec encode_onboarding_step(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_step(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:id | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:subtitle | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :subtitle)),
      (fn value -> validate_uint!(command, [:completed | path], value, 255); <<value::8>> end).(Map.fetch!(model, :completed)),
    ]
  end

  @spec encode_onboarding_key_hint(map()) :: iodata()
  def encode_onboarding_key_hint(model), do: encode_onboarding_key_hint(model, :onboarding_key_hint, [])

  @spec encode_onboarding_key_hint(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_key_hint(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :key)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> validate_uint!(command, [:tone | path], value, 255); <<value::8>> end).(encode_onboarding_tone(Map.fetch!(model, :tone))),
    ]
  end

  @spec encode_onboarding_editing_model_option(map()) :: iodata()
  def encode_onboarding_editing_model_option(model), do: encode_onboarding_editing_model_option(model, :onboarding_editing_model_option, [])

  @spec encode_onboarding_editing_model_option(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_editing_model_option(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:id | path], value, 255); <<value::8>> end).(encode_onboarding_editing_model(Map.fetch!(model, :id))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:title | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :title)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:badge | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :badge)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:description | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :description)),
      (fn value -> validate_uint!(command, [:selected | path], value, 255); <<value::8>> end).(Map.fetch!(model, :selected)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:hints | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_onboarding_key_hint(value, command, [index | [:hints | path]]) end)] end).(Map.fetch!(model, :hints)),
    ]
  end

  @spec encode_onboarding_preview_row(map()) :: iodata()
  def encode_onboarding_preview_row(model), do: encode_onboarding_preview_row(model, :onboarding_preview_row, [])

  @spec encode_onboarding_preview_row(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_preview_row(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:description | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :description)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:key | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :key)),
    ]
  end

  @spec encode_onboarding_palette_item(map()) :: iodata()
  def encode_onboarding_palette_item(model), do: encode_onboarding_palette_item(model, :onboarding_palette_item, [])

  @spec encode_onboarding_palette_item(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_palette_item(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:key | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :key)),
      (fn value -> validate_uint!(command, [:muted | path], value, 255); <<value::8>> end).(Map.fetch!(model, :muted)),
    ]
  end

  @spec encode_onboarding_theme_option(map()) :: iodata()
  def encode_onboarding_theme_option(model), do: encode_onboarding_theme_option(model, :onboarding_theme_option, [])

  @spec encode_onboarding_theme_option(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_theme_option(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:id | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:description | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :description)),
      (fn value -> validate_uint!(command, [:selected | path], value, 255); <<value::8>> end).(Map.fetch!(model, :selected)),
    ]
  end

  @spec encode_onboarding_font_option(map()) :: iodata()
  def encode_onboarding_font_option(model), do: encode_onboarding_font_option(model, :onboarding_font_option, [])

  @spec encode_onboarding_font_option(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_font_option(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:name | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :name)),
      (fn value -> validate_uint!(command, [:bundled | path], value, 255); <<value::8>> end).(Map.fetch!(model, :bundled)),
      (fn value -> validate_uint!(command, [:installed | path], value, 255); <<value::8>> end).(Map.fetch!(model, :installed)),
      (fn value -> validate_uint!(command, [:selected | path], value, 255); <<value::8>> end).(Map.fetch!(model, :selected)),
    ]
  end

  @spec encode_onboarding_token(map()) :: iodata()
  def encode_onboarding_token(model), do: encode_onboarding_token(model, :onboarding_token, [])

  @spec encode_onboarding_token(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_token(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:text | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :text)),
      (fn value -> validate_uint!(command, [:tone | path], value, 255); <<value::8>> end).(encode_onboarding_tone(Map.fetch!(model, :tone))),
    ]
  end

  @spec encode_onboarding_config_preview_line(map()) :: iodata()
  def encode_onboarding_config_preview_line(model), do: encode_onboarding_config_preview_line(model, :onboarding_config_preview_line, [])

  @spec encode_onboarding_config_preview_line(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_config_preview_line(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:line_number | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :line_number)),
      (fn value -> validate_uint!(command, [:is_active_step | path], value, 255); <<value::8>> end).(Map.fetch!(model, :is_active_step)),
      (fn value -> validate_uint!(command, [:twist_kind | path], value, 255); <<value::8>> end).(encode_onboarding_twist_kind(Map.fetch!(model, :twist_kind))),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:tokens | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_onboarding_token(value, command, [index | [:tokens | path]]) end)] end).(Map.fetch!(model, :tokens)),
    ]
  end

  @spec encode_onboarding_header(map()) :: iodata()
  def encode_onboarding_header(model), do: encode_onboarding_header(model, :onboarding_header, [])

  @spec encode_onboarding_header(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_header(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:header_subtitle | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :header_subtitle)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:config_path_display | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :config_path_display)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:save_error | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :save_error)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:status_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :status_label)),
    ]
  end

  @spec encode_onboarding_keys_section(map()) :: iodata()
  def encode_onboarding_keys_section(model), do: encode_onboarding_keys_section(model, :onboarding_keys_section, [])

  @spec encode_onboarding_keys_section(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_keys_section(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:editing_model | path], value, 255); <<value::8>> end).(encode_onboarding_editing_model(Map.fetch!(model, :editing_model))),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:options | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_onboarding_editing_model_option(value, command, [index | [:options | path]]) end)] end).(Map.fetch!(model, :options)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:preview_title | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :preview_title)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:preview_badge | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :preview_badge)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:preview_rows | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_onboarding_preview_row(value, command, [index | [:preview_rows | path]]) end)] end).(Map.fetch!(model, :preview_rows)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:palette_title | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :palette_title)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:palette_crumb | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :palette_crumb)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:palette_items | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_onboarding_palette_item(value, command, [index | [:palette_items | path]]) end)] end).(Map.fetch!(model, :palette_items)),
    ]
  end

  @spec encode_onboarding_appearance_section(map()) :: iodata()
  def encode_onboarding_appearance_section(model), do: encode_onboarding_appearance_section(model, :onboarding_appearance_section, [])

  @spec encode_onboarding_appearance_section(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_appearance_section(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:theme | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :theme)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:theme_options | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_onboarding_theme_option(value, command, [index | [:theme_options | path]]) end)] end).(Map.fetch!(model, :theme_options)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:font_family | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :font_family)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:font_options | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_onboarding_font_option(value, command, [index | [:font_options | path]]) end)] end).(Map.fetch!(model, :font_options)),
      (fn value -> validate_uint!(command, [:custom_font_selected | path], value, 255); <<value::8>> end).(Map.fetch!(model, :custom_font_selected)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:custom_font_text | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :custom_font_text)),
      (fn value -> validate_uint!(command, [:custom_font_focused | path], value, 255); <<value::8>> end).(Map.fetch!(model, :custom_font_focused)),
      (fn value -> validate_uint!(command, [:custom_font_status | path], value, 255); <<value::8>> end).(encode_onboarding_custom_font_status(Map.fetch!(model, :custom_font_status))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:custom_font_status_text | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :custom_font_status_text)),
      (fn value -> validate_uint!(command, [:font_size | path], value, 255); <<value::8>> end).(Map.fetch!(model, :font_size)),
      (fn value -> validate_uint!(command, [:font_ligatures | path], value, 255); <<value::8>> end).(Map.fetch!(model, :font_ligatures)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:font_zoom_hint | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :font_zoom_hint)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:ligature_sample | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :ligature_sample)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:sample_lines | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_onboarding_config_preview_line(value, command, [index | [:sample_lines | path]]) end)] end).(Map.fetch!(model, :sample_lines)),
    ]
  end

  @spec encode_onboarding_nav(map()) :: iodata()
  def encode_onboarding_nav(model), do: encode_onboarding_nav(model, :onboarding_nav, [])

  @spec encode_onboarding_nav(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_nav(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:can_back | path], value, 255); <<value::8>> end).(Map.fetch!(model, :can_back)),
      (fn value -> validate_uint!(command, [:can_next | path], value, 255); <<value::8>> end).(Map.fetch!(model, :can_next)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:next_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :next_label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:next_key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :next_key)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:back_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :back_label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:back_key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :back_key)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:skip_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :skip_label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:skip_key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :skip_key)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:footer_move_key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :footer_move_key)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:footer_move_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :footer_move_label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:footer_next_key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :footer_next_key)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:footer_next_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :footer_next_label)),
    ]
  end

  @spec encode_onboarding_ai_plugin(map()) :: iodata()
  def encode_onboarding_ai_plugin(model), do: encode_onboarding_ai_plugin(model, :onboarding_ai_plugin, [])

  @spec encode_onboarding_ai_plugin(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_ai_plugin(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:id | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:name | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :name)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:description | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :description)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:cli_name | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :cli_name)),
      (fn value -> validate_uint!(command, [:cli_status | path], value, 255); <<value::8>> end).(encode_onboarding_ai_cli_status(Map.fetch!(model, :cli_status))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:cli_status_text | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :cli_status_text)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:install_guidance | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :install_guidance)),
      (fn value -> validate_uint!(command, [:selected | path], value, 255); <<value::8>> end).(Map.fetch!(model, :selected)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:restart_hint | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :restart_hint)),
    ]
  end

  @spec encode_onboarding_apple_intelligence(map()) :: iodata()
  def encode_onboarding_apple_intelligence(model), do: encode_onboarding_apple_intelligence(model, :onboarding_apple_intelligence, [])

  @spec encode_onboarding_apple_intelligence(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_apple_intelligence(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:visible | path], value, 255); <<value::8>> end).(Map.fetch!(model, :visible)),
      (fn value -> validate_uint!(command, [:status | path], value, 255); <<value::8>> end).(encode_onboarding_apple_intelligence_status(Map.fetch!(model, :status))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:reason | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :reason)),
      (fn value -> validate_uint!(command, [:selected | path], value, 255); <<value::8>> end).(Map.fetch!(model, :selected)),
      (fn value -> validate_uint!(command, [:can_toggle | path], value, 255); <<value::8>> end).(Map.fetch!(model, :can_toggle)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:source_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :source_label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
    ]
  end

  @spec encode_onboarding_oauth_state(map()) :: iodata()
  def encode_onboarding_oauth_state(model), do: encode_onboarding_oauth_state(model, :onboarding_oauth_state, [])

  @spec encode_onboarding_oauth_state(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_oauth_state(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:status | path], value, 255); <<value::8>> end).(encode_onboarding_oauth_status(Map.fetch!(model, :status))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:error | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :error)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:status_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :status_label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:action_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :action_label)),
    ]
  end

  @spec encode_onboarding_api_key_provider(map()) :: iodata()
  def encode_onboarding_api_key_provider(model), do: encode_onboarding_api_key_provider(model, :onboarding_api_key_provider, [])

  @spec encode_onboarding_api_key_provider(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_api_key_provider(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:id | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:placeholder | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :placeholder)),
    ]
  end

  @spec encode_onboarding_saved_api_key(map()) :: iodata()
  def encode_onboarding_saved_api_key(model), do: encode_onboarding_saved_api_key(model, :onboarding_saved_api_key, [])

  @spec encode_onboarding_saved_api_key(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_saved_api_key(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:provider_id | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :provider_id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:provider_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :provider_label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:masked_value | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :masked_value)),
    ]
  end

  @spec encode_onboarding_gateway_model(map()) :: iodata()
  def encode_onboarding_gateway_model(model), do: encode_onboarding_gateway_model(model, :onboarding_gateway_model, [])

  @spec encode_onboarding_gateway_model(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_gateway_model(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:id | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :id)),
      (fn value -> validate_uint!(command, [:selected | path], value, 255); <<value::8>> end).(Map.fetch!(model, :selected)),
      (fn value -> validate_uint!(command, [:tools | path], value, 255); <<value::8>> end).(Map.fetch!(model, :tools)),
      (fn value -> validate_uint!(command, [:context_window | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :context_window)),
      (fn value -> validate_uint!(command, [:max_output | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :max_output)),
    ]
  end

  @spec encode_onboarding_gateway(map()) :: iodata()
  def encode_onboarding_gateway(model), do: encode_onboarding_gateway(model, :onboarding_gateway, [])

  @spec encode_onboarding_gateway(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_gateway(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:expanded | path], value, 255); <<value::8>> end).(Map.fetch!(model, :expanded)),
      (fn value -> validate_uint!(command, [:has_existing | path], value, 255); <<value::8>> end).(Map.fetch!(model, :has_existing)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:existing_guidance | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :existing_guidance)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:name | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :name)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:base_url | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :base_url)),
      (fn value -> validate_uint!(command, [:has_token | path], value, 255); <<value::8>> end).(Map.fetch!(model, :has_token)),
      (fn value -> validate_uint!(command, [:verify_status | path], value, 255); <<value::8>> end).(encode_onboarding_gateway_verify_status(Map.fetch!(model, :verify_status))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:verify_error | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :verify_error)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:validation_error | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :validation_error)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:discovered_models | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_onboarding_gateway_model(value, command, [index | [:discovered_models | path]]) end)] end).(Map.fetch!(model, :discovered_models)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:manual_models | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_onboarding_gateway_model(value, command, [index | [:manual_models | path]]) end)] end).(Map.fetch!(model, :manual_models)),
      (fn value -> validate_uint!(command, [:can_verify | path], value, 255); <<value::8>> end).(Map.fetch!(model, :can_verify)),
      (fn value -> validate_uint!(command, [:has_draft | path], value, 255); <<value::8>> end).(Map.fetch!(model, :has_draft)),
    ]
  end

  @spec encode_onboarding_ai_section(map()) :: iodata()
  def encode_onboarding_ai_section(model), do: encode_onboarding_ai_section(model, :onboarding_ai_section, [])

  @spec encode_onboarding_ai_section(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_ai_section(model, command, path) do
    [
      (fn items -> count = Enum.count(items); validate_uint!(command, [:plugins | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_onboarding_ai_plugin(value, command, [index | [:plugins | path]]) end)] end).(Map.fetch!(model, :plugins)),
      encode_onboarding_apple_intelligence(Map.fetch!(model, :apple_intelligence), command, [:apple_intelligence | path]),
      encode_onboarding_oauth_state(Map.fetch!(model, :oauth), command, [:oauth | path]),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:api_key_providers | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_onboarding_api_key_provider(value, command, [index | [:api_key_providers | path]]) end)] end).(Map.fetch!(model, :api_key_providers)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:saved_api_keys | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_onboarding_saved_api_key(value, command, [index | [:saved_api_keys | path]]) end)] end).(Map.fetch!(model, :saved_api_keys)),
      encode_onboarding_gateway(Map.fetch!(model, :gateway), command, [:gateway | path]),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:credentials_note | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :credentials_note)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:config_preview_footnote | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :config_preview_footnote)),
    ]
  end

  @spec encode_onboarding_finish_result(map()) :: iodata()
  def encode_onboarding_finish_result(model), do: encode_onboarding_finish_result(model, :onboarding_finish_result, [])

  @spec encode_onboarding_finish_result(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_finish_result(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:phase | path], value, 255); <<value::8>> end).(encode_onboarding_finish_phase(Map.fetch!(model, :phase))),
      (fn value -> validate_uint!(command, [:apply_outcome | path], value, 255); <<value::8>> end).(encode_onboarding_apply_outcome(Map.fetch!(model, :apply_outcome))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:status_text | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :status_text)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:recovery_text | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :recovery_text)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:restart_summary | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :restart_summary)),
      (fn value -> validate_uint!(command, [:can_retry | path], value, 255); <<value::8>> end).(Map.fetch!(model, :can_retry)),
      (fn value -> validate_uint!(command, [:can_open_home | path], value, 255); <<value::8>> end).(Map.fetch!(model, :can_open_home)),
      (fn value -> validate_uint!(command, [:can_continue_to_home | path], value, 255); <<value::8>> end).(Map.fetch!(model, :can_continue_to_home)),
    ]
  end

  @spec encode_onboarding_mcp_harness(map()) :: iodata()
  def encode_onboarding_mcp_harness(model), do: encode_onboarding_mcp_harness(model, :onboarding_mcp_harness, [])

  @spec encode_onboarding_mcp_harness(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_mcp_harness(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:id | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> validate_uint!(command, [:detected | path], value, 255); <<value::8>> end).(Map.fetch!(model, :detected)),
      (fn value -> validate_uint!(command, [:selectable | path], value, 255); <<value::8>> end).(Map.fetch!(model, :selectable)),
      (fn value -> validate_uint!(command, [:selected | path], value, 255); <<value::8>> end).(Map.fetch!(model, :selected)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:install_hint | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :install_hint)),
      (fn value -> validate_uint!(command, [:result | path], value, 255); <<value::8>> end).(encode_onboarding_mcp_harness_result(Map.fetch!(model, :result))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:result_detail | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :result_detail)),
    ]
  end

  @spec encode_onboarding_remote_host(map()) :: iodata()
  def encode_onboarding_remote_host(model), do: encode_onboarding_remote_host(model, :onboarding_remote_host, [])

  @spec encode_onboarding_remote_host(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_remote_host(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:id | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:display | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :display)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:host | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :host)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:user | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :user)),
      (fn value -> validate_uint!(command, [:has_port | path], value, 255); <<value::8>> end).(Map.fetch!(model, :has_port)),
      (fn value -> validate_uint!(command, [:port | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :port)),
    ]
  end

  @spec encode_onboarding_integrations_section(map()) :: iodata()
  def encode_onboarding_integrations_section(model), do: encode_onboarding_integrations_section(model, :onboarding_integrations_section, [])

  @spec encode_onboarding_integrations_section(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_integrations_section(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:mcp_mode | path], value, 255); <<value::8>> end).(encode_onboarding_mcp_mode(Map.fetch!(model, :mcp_mode))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:mcp_summary | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :mcp_summary)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:harnesses | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_onboarding_mcp_harness(value, command, [index | [:harnesses | path]]) end)] end).(Map.fetch!(model, :harnesses)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:remote_hosts | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_onboarding_remote_host(value, command, [index | [:remote_hosts | path]]) end)] end).(Map.fetch!(model, :remote_hosts)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:remote_draft | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :remote_draft)),
      (fn value -> validate_uint!(command, [:can_add_remote | path], value, 255); <<value::8>> end).(Map.fetch!(model, :can_add_remote)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:remote_error | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :remote_error)),
    ]
  end

  @spec encode_onboarding_extension_option(map()) :: iodata()
  def encode_onboarding_extension_option(model), do: encode_onboarding_extension_option(model, :onboarding_extension_option, [])

  @spec encode_onboarding_extension_option(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_extension_option(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:id | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> validate_uint!(command, [:recommended | path], value, 255); <<value::8>> end).(Map.fetch!(model, :recommended)),
      (fn value -> validate_uint!(command, [:selected | path], value, 255); <<value::8>> end).(Map.fetch!(model, :selected)),
      (fn value -> validate_uint!(command, [:supports_hex | path], value, 255); <<value::8>> end).(Map.fetch!(model, :supports_hex)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:supported_sources_note | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :supported_sources_note)),
    ]
  end

  @spec encode_onboarding_finish_task(map()) :: iodata()
  def encode_onboarding_finish_task(model), do: encode_onboarding_finish_task(model, :onboarding_finish_task, [])

  @spec encode_onboarding_finish_task(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_finish_task(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:id | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> validate_uint!(command, [:status | path], value, 255); <<value::8>> end).(encode_onboarding_finish_task_status(Map.fetch!(model, :status))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:detail | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :detail)),
    ]
  end

  @spec encode_onboarding_extras_section(map()) :: iodata()
  def encode_onboarding_extras_section(model), do: encode_onboarding_extras_section(model, :onboarding_extras_section, [])

  @spec encode_onboarding_extras_section(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_onboarding_extras_section(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:install_cli | path], value, 255); <<value::8>> end).(Map.fetch!(model, :install_cli)),
      (fn value -> validate_uint!(command, [:cli_already_installed | path], value, 255); <<value::8>> end).(Map.fetch!(model, :cli_already_installed)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:cli_status_note | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :cli_status_note)),
      (fn value -> validate_uint!(command, [:approval_mode | path], value, 255); <<value::8>> end).(encode_onboarding_approval_mode(Map.fetch!(model, :approval_mode))),
      (fn value -> validate_uint!(command, [:sandbox_enabled | path], value, 255); <<value::8>> end).(Map.fetch!(model, :sandbox_enabled)),
      (fn value -> validate_uint!(command, [:sandbox_available | path], value, 255); <<value::8>> end).(Map.fetch!(model, :sandbox_available)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:sandbox_status_note | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :sandbox_status_note)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:sandbox_tooltip | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :sandbox_tooltip)),
      (fn value -> validate_uint!(command, [:extension_source | path], value, 255); <<value::8>> end).(encode_onboarding_extension_source(Map.fetch!(model, :extension_source))),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:extensions | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_onboarding_extension_option(value, command, [index | [:extensions | path]]) end)] end).(Map.fetch!(model, :extensions)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:finish_tasks | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_onboarding_finish_task(value, command, [index | [:finish_tasks | path]]) end)] end).(Map.fetch!(model, :finish_tasks)),
    ]
  end

  @spec encode_popover_block(map()) :: iodata()
  def encode_popover_block(model), do: encode_popover_block(model, :popover_block, [])

  @spec encode_popover_block(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_popover_block(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:kind | path], value, 255); <<value::8>> end).(encode_popover_block_kind(Map.fetch!(model, :kind))),
      (fn value -> validate_uint!(command, [:tone | path], value, 255); <<value::8>> end).(encode_popover_tone(Map.fetch!(model, :tone))),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> validate_uint!(command, [:level | path], value, 255); <<value::8>> end).(Map.fetch!(model, :level)),
      (fn value -> validate_uint!(command, [:value | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :value)),
      (fn value -> validate_uint!(command, [:id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:text | path], byte_size(bin), 4294967295); <<byte_size(bin)::32, bin::binary>> end).(Map.fetch!(model, :text)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:spans | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_popover_span(value, command, [index | [:spans | path]]) end)] end).(Map.fetch!(model, :spans)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:cells | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_popover_cell(value, command, [index | [:cells | path]]) end)] end).(Map.fetch!(model, :cells)),
    ]
  end

  @spec encode_agent_queue_hint(map()) :: iodata()
  def encode_agent_queue_hint(model), do: encode_agent_queue_hint(model, :agent_queue_hint, [])

  @spec encode_agent_queue_hint(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_agent_queue_hint(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:action | path], value, 255); <<value::8>> end).(encode_agent_queue_action(Map.fetch!(model, :action))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :key)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
    ]
  end

  @spec encode_agent_queue_attachment(map()) :: iodata()
  def encode_agent_queue_attachment(model), do: encode_agent_queue_attachment(model, :agent_queue_attachment, [])

  @spec encode_agent_queue_attachment(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_agent_queue_attachment(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
    ]
  end

  @spec encode_agent_queue_row(map()) :: iodata()
  def encode_agent_queue_row(model), do: encode_agent_queue_row(model, :agent_queue_row, [])

  @spec encode_agent_queue_row(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_agent_queue_row(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :id)),
      (fn value -> validate_uint!(command, [:revision | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :revision)),
      (fn value -> validate_uint!(command, [:kind | path], value, 255); <<value::8>> end).(Map.fetch!(model, :kind)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:preview | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :preview)),
      (fn value -> validate_uint!(command, [:attachment_count | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :attachment_count)),
      (fn value -> validate_uint!(command, [:more_lines | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :more_lines)),
      (fn value -> validate_uint!(command, [:send_now | path], value, 255); <<value::8>> end).(Map.fetch!(model, :send_now)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:attachments | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_agent_queue_attachment(value, command, [index | [:attachments | path]]) end)] end).(Map.fetch!(model, :attachments)),
    ]
  end

  @spec encode_agent_transcript_entry_details(map()) :: iodata()
  def encode_agent_transcript_entry_details(model), do: encode_agent_transcript_entry_details(model, :agent_transcript_entry_details, [])

  @spec encode_agent_transcript_entry_details(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_agent_transcript_entry_details(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:id | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :id)),
      (fn value -> validate_uint!(command, [:has_diff | path], value, 255); <<value::8>> end).(Map.fetch!(model, :has_diff)),
      (fn value -> validate_uint!(command, [:lines_added | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :lines_added)),
      (fn value -> validate_uint!(command, [:lines_removed | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :lines_removed)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:edit_filename | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :edit_filename)),
      (fn value -> validate_uint!(command, [:started_at_unix_ms | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :started_at_unix_ms)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:stop_key | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :stop_key)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:timestamp | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :timestamp)),
      (fn value -> validate_uint!(command, [:footer_kind | path], value, 255); <<value::8>> end).(Map.fetch!(model, :footer_kind)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:footer_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :footer_label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:footer_duration | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :footer_duration)),
      (fn value -> validate_uint!(command, [:occurred_at_unix_ms | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :occurred_at_unix_ms)),
      (fn value -> validate_uint!(command, [:turn_number | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :turn_number)),
    ]
  end

  @spec encode_subagent_peek_step(map()) :: iodata()
  def encode_subagent_peek_step(model), do: encode_subagent_peek_step(model, :subagent_peek_step, [])

  @spec encode_subagent_peek_step(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_subagent_peek_step(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:entry_id | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :entry_id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:token | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :token)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:report | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :report)),
    ]
  end

  @spec encode_subagent_peek_sibling(map()) :: iodata()
  def encode_subagent_peek_sibling(model), do: encode_subagent_peek_sibling(model, :subagent_peek_sibling, [])

  @spec encode_subagent_peek_sibling(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_subagent_peek_sibling(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:token | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :token)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:title | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :title)),
      (fn value -> validate_uint!(command, [:state | path], value, 255); <<value::8>> end).(Map.fetch!(model, :state)),
    ]
  end

  @spec encode_subagent_peek_pane(map()) :: iodata()
  def encode_subagent_peek_pane(model), do: encode_subagent_peek_pane(model, :subagent_peek_pane, [])

  @spec encode_subagent_peek_pane(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_subagent_peek_pane(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:window_id | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :window_id)),
      encode_rect(Map.fetch!(model, :parent_rect), command, [:parent_rect | path]),
      encode_rect(Map.fetch!(model, :peek_rect), command, [:peek_rect | path]),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:token | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :token)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:parent | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :parent)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:title | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :title)),
      (fn value -> validate_uint!(command, [:state | path], value, 255); <<value::8>> end).(Map.fetch!(model, :state)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:elapsed | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :elapsed)),
      (fn value -> validate_uint!(command, [:index | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :index)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:siblings | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_subagent_peek_sibling(value, command, [index | [:siblings | path]]) end)] end).(Map.fetch!(model, :siblings)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:brief | path], byte_size(bin), 4294967295); <<byte_size(bin)::32, bin::binary>> end).(Map.fetch!(model, :brief)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:result | path], byte_size(bin), 4294967295); <<byte_size(bin)::32, bin::binary>> end).(Map.fetch!(model, :result)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:prompt | path], byte_size(bin), 4294967295); <<byte_size(bin)::32, bin::binary>> end).(Map.fetch!(model, :prompt)),
      (fn value -> validate_uint!(command, [:cursor_row | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :cursor_row)),
      (fn value -> validate_uint!(command, [:cursor_column | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :cursor_column)),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:notice | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :notice)),
    ]
  end

  @spec encode_notification_card(map()) :: iodata()
  def encode_notification_card(model), do: encode_notification_card(model, :notification_card, [])

  @spec encode_notification_card(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_notification_card(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:id | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :id)),
      (fn value -> validate_uint!(command, [:level | path], value, 255); <<value::8>> end).(encode_notification_level(Map.fetch!(model, :level))),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> validate_uint!(command, [:created_at | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :created_at)),
      (fn value -> validate_uint!(command, [:updated_at | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :updated_at)),
      (fn value -> validate_uint!(command, [:auto_dismiss_ms | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :auto_dismiss_ms)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:title | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :title)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:body | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :body)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:source | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :source)),
      (fn value -> validate_uint!(command, [:repeat_count | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :repeat_count)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:actions | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_notification_card_action(value, command, [index | [:actions | path]]) end)] end).(Map.fetch!(model, :actions)),
    ]
  end

  @spec encode_notification_card_action(map()) :: iodata()
  def encode_notification_card_action(model), do: encode_notification_card_action(model, :notification_card_action, [])

  @spec encode_notification_card_action(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_notification_card_action(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:id | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:key | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :key)),
    ]
  end

  @spec encode_extension_overlay_entry(map()) :: iodata()
  def encode_extension_overlay_entry(model), do: encode_extension_overlay_entry(model, :extension_overlay_entry, [])

  @spec encode_extension_overlay_entry(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_extension_overlay_entry(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:extension | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :extension)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:overlay_id | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :overlay_id)),
      (fn value -> validate_uint!(command, [:window_id | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :window_id)),
      (fn value -> validate_uint!(command, [:row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :row)),
      (fn value -> validate_uint!(command, [:col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :col)),
      (fn value -> validate_uint!(command, [:shape | path], value, 255); <<value::8>> end).(encode_extension_overlay_shape(Map.fetch!(model, :shape))),
      (fn value -> validate_uint!(command, [:fg | path], value, 16777215); <<value::24>> end).(Map.fetch!(model, :fg)),
      (fn value -> validate_uint!(command, [:opacity | path], value, 255); <<value::8>> end).(Map.fetch!(model, :opacity)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:content | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :content)),
    ]
  end

  @spec encode_inline_object_asset(map()) :: iodata()
  def encode_inline_object_asset(model), do: encode_inline_object_asset(model, :inline_object_asset, [])

  @spec encode_inline_object_asset(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_inline_object_asset(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:object_id | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :object_id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:sha256 | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :sha256)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:media_type | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :media_type)),
      (fn value -> validate_uint!(command, [:byte_size | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :byte_size)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:filename | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :filename)),
    ]
  end

  @spec encode_message_image(map()) :: iodata()
  def encode_message_image(model), do: encode_message_image(model, :message_image, [])

  @spec encode_message_image(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_message_image(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:start_byte | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :start_byte)),
      (fn value -> validate_uint!(command, [:end_byte | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :end_byte)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:filename | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :filename)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:media_type | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :media_type)),
      (fn value -> validate_uint!(command, [:byte_size | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :byte_size)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:sha256 | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :sha256)),
      (fn value -> validate_uint!(command, [:available | path], value, 255); <<value::8>> end).(Map.fetch!(model, :available)),
    ]
  end

  @spec encode_message_image_entry(map()) :: iodata()
  def encode_message_image_entry(model), do: encode_message_image_entry(model, :message_image_entry, [])

  @spec encode_message_image_entry(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_message_image_entry(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:message_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :message_id)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:images | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_message_image(value, command, [index | [:images | path]]) end)] end).(Map.fetch!(model, :images)),
    ]
  end

  @spec encode_brief_styled_run(map()) :: iodata()
  def encode_brief_styled_run(model), do: encode_brief_styled_run(model, :brief_styled_run, [])

  @spec encode_brief_styled_run(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_brief_styled_run(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:text | path], byte_size(bin), 4294967295); <<byte_size(bin)::32, bin::binary>> end).(Map.fetch!(model, :text)),
      (fn value -> validate_uint!(command, [:fg | path], value, 16777215); <<value::24>> end).(Map.fetch!(model, :fg)),
      (fn value -> validate_uint!(command, [:bg | path], value, 16777215); <<value::24>> end).(Map.fetch!(model, :bg)),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:url | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :url)),
    ]
  end

  @spec encode_brief_styled_line(map()) :: iodata()
  def encode_brief_styled_line(model), do: encode_brief_styled_line(model, :brief_styled_line, [])

  @spec encode_brief_styled_line(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_brief_styled_line(model, command, path) do
    [
      (fn items -> count = Enum.count(items); validate_uint!(command, [:runs | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_brief_styled_run(value, command, [index | [:runs | path]]) end)] end).(Map.fetch!(model, :runs)),
    ]
  end

  @spec encode_brief_table_header_cell(map()) :: iodata()
  def encode_brief_table_header_cell(model), do: encode_brief_table_header_cell(model, :brief_table_header_cell, [])

  @spec encode_brief_table_header_cell(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_brief_table_header_cell(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:alignment | path], value, 255); <<value::8>> end).(encode_brief_table_alignment(Map.fetch!(model, :alignment))),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:runs | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_brief_styled_run(value, command, [index | [:runs | path]]) end)] end).(Map.fetch!(model, :runs)),
    ]
  end

  @spec encode_brief_table_row(map()) :: iodata()
  def encode_brief_table_row(model), do: encode_brief_table_row(model, :brief_table_row, [])

  @spec encode_brief_table_row(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_brief_table_row(model, command, path) do
    [
      (fn items -> count = Enum.count(items); validate_uint!(command, [:cells | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_brief_styled_line(value, command, [index | [:cells | path]]) end)] end).(Map.fetch!(model, :cells)),
    ]
  end

  @spec encode_brief_markdown_block(map()) :: iodata()
  def encode_brief_markdown_block(model), do: encode_brief_markdown_block(model, :brief_markdown_block, [])

  @spec encode_brief_markdown_block(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_brief_markdown_block(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:block_id | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :block_id)),
      (fn value -> validate_uint!(command, [:kind | path], value, 255); <<value::8>> end).(encode_brief_markdown_block_kind(Map.fetch!(model, :kind))),
      (fn value -> validate_uint!(command, [:level | path], value, 255); <<value::8>> end).(Map.fetch!(model, :level)),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> validate_uint!(command, [:number | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :number)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:language | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :language)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:code | path], byte_size(bin), 4294967295); <<byte_size(bin)::32, bin::binary>> end).(Map.fetch!(model, :code)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:runs | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_brief_styled_run(value, command, [index | [:runs | path]]) end)] end).(Map.fetch!(model, :runs)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:lines | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_brief_styled_line(value, command, [index | [:lines | path]]) end)] end).(Map.fetch!(model, :lines)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:header_cells | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_brief_table_header_cell(value, command, [index | [:header_cells | path]]) end)] end).(Map.fetch!(model, :header_cells)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:rows | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_brief_table_row(value, command, [index | [:rows | path]]) end)] end).(Map.fetch!(model, :rows)),
    ]
  end

  @spec encode_header_bar_agent_item(map()) :: iodata()
  def encode_header_bar_agent_item(model), do: encode_header_bar_agent_item(model, :header_bar_agent_item, [])

  @spec encode_header_bar_agent_item(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_header_bar_agent_item(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:item_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :item_id)),
      (fn value -> validate_uint!(command, [:state | path], value, 255); <<value::8>> end).(encode_header_bar_agent_state(Map.fetch!(model, :state))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:compact_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :compact_label)),
      (fn value -> validate_uint!(command, [:count | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :count)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:command | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :command)),
    ]
  end

  @spec encode_gui_window_content_header(map()) :: iodata()
  def encode_gui_window_content_header(model), do: encode_gui_window_content_header(model, :gui_window_content, [:header])

  @spec encode_gui_window_content_header(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_content_header(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:window_id | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :window_id)),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> validate_uint!(command, [:cursor_row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :cursor_row)),
      (fn value -> validate_uint!(command, [:cursor_col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :cursor_col)),
      (fn value -> validate_uint!(command, [:cursor_shape | path], value, 255); <<value::8>> end).(Map.fetch!(model, :cursor_shape)),
      (fn value -> validate_uint!(command, [:scroll_left | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :scroll_left)),
      (fn value -> validate_uint!(command, [:content_epoch | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :content_epoch)),
    ]
  end

  @spec encode_gui_window_content_rows([term()]) :: iodata()
  def encode_gui_window_content_rows(items) when is_list(items), do: encode_gui_window_content_rows(items, :gui_window_content, [:rows])

  @spec encode_gui_window_content_rows([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_content_rows(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 4294967295)
    [<<count::32>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_row(value, command, [index | path]) end)]
  end

  @spec encode_gui_window_content_selection(map()) :: iodata()
  def encode_gui_window_content_selection(model), do: encode_gui_window_content_selection(model, :gui_window_content, [:selection])

  @spec encode_gui_window_content_selection(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_content_selection(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:type | path], value, 255); <<value::8>> end).(Map.fetch!(model, :type)),
      if Map.fetch!(model, :type) != 0 do
        [
          (fn value -> validate_uint!(command, [:start_row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :start_row)),
          (fn value -> validate_uint!(command, [:start_col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :start_col)),
          (fn value -> validate_uint!(command, [:end_row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :end_row)),
          (fn value -> validate_uint!(command, [:end_col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :end_col)),
        ]
      else
        []
      end
    ]
  end

  @spec encode_gui_window_content_search_matches([term()]) :: iodata()
  def encode_gui_window_content_search_matches(items) when is_list(items), do: encode_gui_window_content_search_matches(items, :gui_window_content, [:search_matches])

  @spec encode_gui_window_content_search_matches([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_content_search_matches(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 65535)
    [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_search_match(value, command, [index | path]) end)]
  end

  @spec encode_gui_window_content_diagnostic_ranges([term()]) :: iodata()
  def encode_gui_window_content_diagnostic_ranges(items) when is_list(items), do: encode_gui_window_content_diagnostic_ranges(items, :gui_window_content, [:diagnostic_ranges])

  @spec encode_gui_window_content_diagnostic_ranges([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_content_diagnostic_ranges(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 65535)
    [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_diagnostic_range(value, command, [index | path]) end)]
  end

  @spec encode_gui_window_content_document_highlights([term()]) :: iodata()
  def encode_gui_window_content_document_highlights(items) when is_list(items), do: encode_gui_window_content_document_highlights(items, :gui_window_content, [:document_highlights])

  @spec encode_gui_window_content_document_highlights([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_content_document_highlights(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 65535)
    [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_document_highlight(value, command, [index | path]) end)]
  end

  @spec encode_gui_window_content_annotations([term()]) :: iodata()
  def encode_gui_window_content_annotations(items) when is_list(items), do: encode_gui_window_content_annotations(items, :gui_window_content, [:annotations])

  @spec encode_gui_window_content_annotations([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_content_annotations(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 65535)
    [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_annotation(value, command, [index | path]) end)]
  end

  @spec encode_gui_window_content_geometry(map()) :: iodata()
  def encode_gui_window_content_geometry(model), do: encode_gui_window_content_geometry(model, :gui_window_content, [:geometry])

  @spec encode_gui_window_content_geometry(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_content_geometry(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:window_id | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :window_id)),
      encode_rect(Map.fetch!(model, :total_rect), command, [:total_rect | path]),
      encode_rect(Map.fetch!(model, :content_rect), command, [:content_rect | path]),
      encode_rect(Map.fetch!(model, :text_rect), command, [:text_rect | path]),
      encode_rect(Map.fetch!(model, :gutter_rect), command, [:gutter_rect | path]),
      encode_rect(Map.fetch!(model, :clip_rect), command, [:clip_rect | path]),
      (fn value -> validate_uint!(command, [:viewport_top | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :viewport_top)),
      (fn value -> validate_uint!(command, [:viewport_left | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :viewport_left)),
      (fn value -> validate_uint!(command, [:viewport_rows | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :viewport_rows)),
      (fn value -> validate_uint!(command, [:viewport_cols | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :viewport_cols)),
      (fn value -> validate_uint!(command, [:viewport_total_lines | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :viewport_total_lines)),
      (fn value -> validate_uint!(command, [:viewport_visual_row_offset | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :viewport_visual_row_offset)),
      (fn value -> validate_uint!(command, [:viewport_total_visual_rows | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :viewport_total_visual_rows)),
      (fn value -> validate_uint!(command, [:line_number_width | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :line_number_width)),
      (fn value -> validate_uint!(command, [:sign_col_width | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :sign_col_width)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:hit_regions | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_hit_region(value, command, [index | [:hit_regions | path]]) end)] end).(Map.fetch!(model, :hit_regions)),
    ]
  end

  @spec encode_gui_window_content_cursorline(map()) :: iodata()
  def encode_gui_window_content_cursorline(model), do: encode_gui_window_content_cursorline(model, :gui_window_content, [:cursorline])

  @spec encode_gui_window_content_cursorline(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_content_cursorline(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :row)),
      (fn value -> validate_uint!(command, [:bg | path], value, 16777215); <<value::24>> end).(Map.fetch!(model, :bg)),
    ]
  end

  @spec encode_gui_window_content_scroll_presentation(map()) :: iodata()
  def encode_gui_window_content_scroll_presentation(model), do: encode_gui_window_content_scroll_presentation(model, :gui_window_content, [:scroll_presentation])

  @spec encode_gui_window_content_scroll_presentation(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_content_scroll_presentation(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:window_id | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :window_id)),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> validate_uint!(command, [:anchor_top | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :anchor_top)),
      (fn value -> validate_uint!(command, [:anchor_left | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :anchor_left)),
      (fn value -> validate_uint!(command, [:anchor_visual_row_offset | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :anchor_visual_row_offset)),
      (fn value -> validate_uint!(command, [:visible_start_line | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :visible_start_line)),
      (fn value -> validate_uint!(command, [:visible_end_line | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :visible_end_line)),
      (fn value -> validate_uint!(command, [:overscan_start_line | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :overscan_start_line)),
      (fn value -> validate_uint!(command, [:overscan_end_line | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :overscan_end_line)),
      (fn value -> validate_uint!(command, [:content_epoch | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :content_epoch)),
      (fn value -> validate_uint!(command, [:layout_generation | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :layout_generation)),
      (fn value -> validate_uint!(command, [:scroll_seq | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :scroll_seq)),
      (fn value -> validate_uint!(command, [:horizontal_pan_ack | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :horizontal_pan_ack)),
      (fn value -> validate_uint!(command, [:horizontal_pan_limit | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :horizontal_pan_limit)),
      (fn value -> validate_uint!(command, [:scroll_ack | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :scroll_ack)),
      (fn value -> validate_uint!(command, [:authoritative_scroll_seq | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :authoritative_scroll_seq)),
      (fn value -> validate_uint!(command, [:fold_generation | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :fold_generation)),
      (fn value -> validate_uint!(command, [:buffer_sequence | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :buffer_sequence)),
    ]
  end

  @spec encode_gui_window_content_accessibility(map()) :: iodata()
  def encode_gui_window_content_accessibility(model), do: encode_gui_window_content_accessibility(model, :gui_window_content, [:accessibility])

  @spec encode_gui_window_content_accessibility(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_content_accessibility(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:generation | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :generation)),
      (fn value -> validate_uint!(command, [:cursor_row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :cursor_row)),
      (fn value -> validate_uint!(command, [:cursor_utf16 | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :cursor_utf16)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:selection_ranges | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_accessibility_range(value, command, [index | [:selection_ranges | path]]) end)] end).(Map.fetch!(model, :selection_ranges)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
    ]
  end

  @spec encode_gui_window_content_hidden_rows([term()]) :: iodata()
  def encode_gui_window_content_hidden_rows(items) when is_list(items), do: encode_gui_window_content_hidden_rows(items, :gui_window_content, [:hidden_rows])

  @spec encode_gui_window_content_hidden_rows([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_content_hidden_rows(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 4294967295)
    [<<count::32>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_hidden_row_range(value, command, [index | path]) end)]
  end

  @spec encode_gui_window_content_file_identity(map()) :: iodata()
  def encode_gui_window_content_file_identity(model), do: encode_gui_window_content_file_identity(model, :gui_window_content, [:file_identity])

  @spec encode_gui_window_content_file_identity(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_content_file_identity(model, command, path) do
    [
      encode_pane_file_identity(Map.fetch!(model, :identity), command, [:identity | path]),
    ]
  end

  @spec encode_gui_window_content_review_source(map()) :: iodata()
  def encode_gui_window_content_review_source(model), do: encode_gui_window_content_review_source(model, :gui_window_content, [:review_source])

  @spec encode_gui_window_content_review_source(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_content_review_source(model, command, path) do
    [
      encode_pane_review_source(Map.fetch!(model, :source), command, [:source | path]),
    ]
  end

  @spec encode_gui_window_content_review_frame(map()) :: iodata()
  def encode_gui_window_content_review_frame(model), do: encode_gui_window_content_review_frame(model, :gui_window_content, [:review_frame])

  @spec encode_gui_window_content_review_frame(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_content_review_frame(model, command, path) do
    [
      encode_pane_review_frame(Map.fetch!(model, :frame), command, [:frame | path]),
    ]
  end

  @spec encode_gui_window_content_minga_cursor(map()) :: iodata()
  def encode_gui_window_content_minga_cursor(model), do: encode_gui_window_content_minga_cursor(model, :gui_window_content, [:minga_cursor])

  @spec encode_gui_window_content_minga_cursor(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_content_minga_cursor(model, command, path) do
    [
      encode_pane_minga_cursor(Map.fetch!(model, :cursor), command, [:cursor | path]),
    ]
  end

  @spec encode_gui_window_content_minga_cursors([term()]) :: iodata()
  def encode_gui_window_content_minga_cursors(items) when is_list(items), do: encode_gui_window_content_minga_cursors(items, :gui_window_content, [:minga_cursors])

  @spec encode_gui_window_content_minga_cursors([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_content_minga_cursors(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 65535)
    [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_pane_minga_cursor(value, command, [index | path]) end)]
  end

  @spec encode_gui_window_content_file_icon(map()) :: iodata()
  def encode_gui_window_content_file_icon(model), do: encode_gui_window_content_file_icon(model, :gui_window_content, [:file_icon])

  @spec encode_gui_window_content_file_icon(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_content_file_icon(model, command, path) do
    [
      encode_pane_file_icon(Map.fetch!(model, :icon), command, [:icon | path]),
    ]
  end

  @spec encode_gui_status_bar_identity(map()) :: iodata()
  def encode_gui_status_bar_identity(model), do: encode_gui_status_bar_identity(model, :gui_status_bar, [:identity])

  @spec encode_gui_status_bar_identity(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_status_bar_identity(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:content_kind | path], value, 255); <<value::8>> end).(Map.fetch!(model, :content_kind)),
      (fn value -> validate_uint!(command, [:mode | path], value, 255); <<value::8>> end).(Map.fetch!(model, :mode)),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
    ]
  end

  @spec encode_gui_status_bar_cursor(map()) :: iodata()
  def encode_gui_status_bar_cursor(model), do: encode_gui_status_bar_cursor(model, :gui_status_bar, [:cursor])

  @spec encode_gui_status_bar_cursor(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_status_bar_cursor(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:line | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :line)),
      (fn value -> validate_uint!(command, [:col | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :col)),
      (fn value -> validate_uint!(command, [:line_count | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :line_count)),
    ]
  end

  @spec encode_gui_status_bar_diagnostics(map()) :: iodata()
  def encode_gui_status_bar_diagnostics(model), do: encode_gui_status_bar_diagnostics(model, :gui_status_bar, [:diagnostics])

  @spec encode_gui_status_bar_diagnostics(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_status_bar_diagnostics(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:errors | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :errors)),
      (fn value -> validate_uint!(command, [:warnings | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :warnings)),
      (fn value -> validate_uint!(command, [:info | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :info)),
      (fn value -> validate_uint!(command, [:hints | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :hints)),
    ]
  end

  @spec encode_gui_status_bar_language(map()) :: iodata()
  def encode_gui_status_bar_language(model), do: encode_gui_status_bar_language(model, :gui_status_bar, [:language])

  @spec encode_gui_status_bar_language(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_status_bar_language(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:lsp_status | path], value, 255); <<value::8>> end).(Map.fetch!(model, :lsp_status)),
      (fn value -> validate_uint!(command, [:parser_status | path], value, 255); <<value::8>> end).(Map.fetch!(model, :parser_status)),
    ]
  end

  @spec encode_gui_status_bar_git(map()) :: iodata()
  def encode_gui_status_bar_git(model), do: encode_gui_status_bar_git(model, :gui_status_bar, [:git])

  @spec encode_gui_status_bar_git(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_status_bar_git(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:branch | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :branch)),
      (fn value -> validate_uint!(command, [:added | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :added)),
      (fn value -> validate_uint!(command, [:modified | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :modified)),
      (fn value -> validate_uint!(command, [:deleted | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :deleted)),
    ]
  end

  @spec encode_gui_status_bar_file(map()) :: iodata()
  def encode_gui_status_bar_file(model), do: encode_gui_status_bar_file(model, :gui_status_bar, [:file])

  @spec encode_gui_status_bar_file(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_status_bar_file(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:icon | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :icon)),
      (fn value -> validate_uint!(command, [:icon_color | path], value, 16777215); <<value::24>> end).(Map.fetch!(model, :icon_color)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:filename | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :filename)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:filetype | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :filetype)),
    ]
  end

  @spec encode_gui_status_bar_message(map()) :: iodata()
  def encode_gui_status_bar_message(model), do: encode_gui_status_bar_message(model, :gui_status_bar, [:message])

  @spec encode_gui_status_bar_message(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_status_bar_message(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:text | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :text)),
    ]
  end

  @spec encode_gui_status_bar_recording(map()) :: iodata()
  def encode_gui_status_bar_recording(model), do: encode_gui_status_bar_recording(model, :gui_status_bar, [:recording])

  @spec encode_gui_status_bar_recording(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_status_bar_recording(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:macro_register | path], value, 255); <<value::8>> end).(Map.fetch!(model, :macro_register)),
    ]
  end

  @spec encode_gui_status_bar_indent(map()) :: iodata()
  def encode_gui_status_bar_indent(model), do: encode_gui_status_bar_indent(model, :gui_status_bar, [:indent])

  @spec encode_gui_status_bar_indent(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_status_bar_indent(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:indent_type | path], value, 255); <<value::8>> end).(Map.fetch!(model, :indent_type)),
      (fn value -> validate_uint!(command, [:indent_size | path], value, 255); <<value::8>> end).(Map.fetch!(model, :indent_size)),
    ]
  end

  @spec encode_gui_status_bar_selection(map()) :: iodata()
  def encode_gui_status_bar_selection(model), do: encode_gui_status_bar_selection(model, :gui_status_bar, [:selection])

  @spec encode_gui_status_bar_selection(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_status_bar_selection(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:selection_mode | path], value, 255); <<value::8>> end).(Map.fetch!(model, :selection_mode)),
      (fn value -> validate_uint!(command, [:selection_size | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :selection_size)),
    ]
  end

  @spec encode_gui_status_bar_pending_keys(map()) :: iodata()
  def encode_gui_status_bar_pending_keys(model), do: encode_gui_status_bar_pending_keys(model, :gui_status_bar, [:pending_keys])

  @spec encode_gui_status_bar_pending_keys(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_status_bar_pending_keys(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:keys | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :keys)),
    ]
  end

  @spec encode_gui_status_bar_operation(map()) :: iodata()
  def encode_gui_status_bar_operation(model), do: encode_gui_status_bar_operation(model, :gui_status_bar, [:operation])

  @spec encode_gui_status_bar_operation(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_status_bar_operation(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:operation_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :operation_id)),
      (fn value -> validate_uint!(command, [:kind | path], value, 255); <<value::8>> end).(encode_operation_kind(Map.fetch!(model, :kind))),
      (fn value -> validate_uint!(command, [:status | path], value, 255); <<value::8>> end).(encode_operation_status(Map.fetch!(model, :status))),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:message | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :message)),
      (fn value -> validate_uint!(command, [:queue_position | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :queue_position)),
      (fn value -> validate_uint!(command, [:queue_total | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :queue_total)),
      (fn value -> validate_uint!(command, [:progress_current | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :progress_current)),
      (fn value -> validate_uint!(command, [:progress_total | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :progress_total)),
    ]
  end

  @spec encode_gui_status_bar_review(map()) :: iodata()
  def encode_gui_status_bar_review(model), do: encode_gui_status_bar_review(model, :gui_status_bar, [:review])

  @spec encode_gui_status_bar_review(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_status_bar_review(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:path | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :path)),
      (fn value -> validate_uint!(command, [:freshness | path], value, 255); <<value::8>> end).(Map.fetch!(model, :freshness)),
      (fn value -> validate_uint!(command, [:generation | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :generation)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:item_id | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :item_id)),
    ]
  end

  @spec encode_gui_status_bar_message_actions([term()]) :: iodata()
  def encode_gui_status_bar_message_actions(items) when is_list(items), do: encode_gui_status_bar_message_actions(items, :gui_status_bar, [:message_actions])

  @spec encode_gui_status_bar_message_actions([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_status_bar_message_actions(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 255)
    [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_empty_list_action(value, command, [index | path]) end)]
  end

  @spec encode_gui_gutter_window(map()) :: iodata()
  def encode_gui_gutter_window(model), do: encode_gui_gutter_window(model, :gui_gutter, [:window])

  @spec encode_gui_gutter_window(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_gutter_window(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:window_id | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :window_id)),
      (fn value -> validate_uint!(command, [:content_row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :content_row)),
      (fn value -> validate_uint!(command, [:content_col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :content_col)),
      (fn value -> validate_uint!(command, [:content_height | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :content_height)),
      (fn value -> validate_uint!(command, [:is_active | path], value, 255); <<value::8>> end).(Map.fetch!(model, :is_active)),
      (fn value -> validate_uint!(command, [:content_width | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :content_width)),
    ]
  end

  @spec encode_gui_gutter_config(map()) :: iodata()
  def encode_gui_gutter_config(model), do: encode_gui_gutter_config(model, :gui_gutter, [:config])

  @spec encode_gui_gutter_config(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_gutter_config(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:cursor_line | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :cursor_line)),
      (fn value -> validate_uint!(command, [:line_number_style | path], value, 255); <<value::8>> end).(Map.fetch!(model, :line_number_style)),
      (fn value -> validate_uint!(command, [:line_number_width | path], value, 255); <<value::8>> end).(Map.fetch!(model, :line_number_width)),
      (fn value -> validate_uint!(command, [:sign_col_width | path], value, 255); <<value::8>> end).(Map.fetch!(model, :sign_col_width)),
    ]
  end

  @spec encode_gui_gutter_entries([term()]) :: iodata()
  def encode_gui_gutter_entries(items) when is_list(items), do: encode_gui_gutter_entries(items, :gui_gutter, [:entries])

  @spec encode_gui_gutter_entries([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_gutter_entries(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 65535)
    [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_gutter_entry(value, command, [index | path]) end)]
  end

  @spec encode_gui_gutter_resident(map()) :: iodata()
  def encode_gui_gutter_resident(model), do: encode_gui_gutter_resident(model, :gui_gutter, [:resident])

  @spec encode_gui_gutter_resident(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_gutter_resident(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:content_epoch | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :content_epoch)),
      (fn value -> validate_uint!(command, [:line_count | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :line_count)),
      (fn value -> validate_uint!(command, [:retain_overrides | path], value, 255); <<value::8>> end).(Map.fetch!(model, :retain_overrides)),
    ]
  end

  @spec encode_gui_gutter_resident_overrides([term()]) :: iodata()
  def encode_gui_gutter_resident_overrides(items) when is_list(items), do: encode_gui_gutter_resident_overrides(items, :gui_gutter, [:resident_overrides])

  @spec encode_gui_gutter_resident_overrides([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_gutter_resident_overrides(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 65535)
    [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_gutter_entry(value, command, [index | path]) end)]
  end

  @spec encode_gui_gutter_authorship(map()) :: iodata()
  def encode_gui_gutter_authorship(model), do: encode_gui_gutter_authorship(model, :gui_gutter, [:authorship])

  @spec encode_gui_gutter_authorship(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_gutter_authorship(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:kind | path], value, 255); <<value::8>> end).(Map.fetch!(model, :kind)),
      (fn value -> validate_uint!(command, [:base_revision | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :base_revision)),
      (fn value -> validate_uint!(command, [:revision | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :revision)),
    ]
  end

  @spec encode_gui_gutter_authorship_added([term()]) :: iodata()
  def encode_gui_gutter_authorship_added(items) when is_list(items), do: encode_gui_gutter_authorship_added(items, :gui_gutter, [:authorship_added])

  @spec encode_gui_gutter_authorship_added([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_gutter_authorship_added(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 65535)
    [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_gutter_authored_region(value, command, [index | path]) end)]
  end

  @spec encode_gui_gutter_authorship_removed([term()]) :: iodata()
  def encode_gui_gutter_authorship_removed(items) when is_list(items), do: encode_gui_gutter_authorship_removed(items, :gui_gutter, [:authorship_removed])

  @spec encode_gui_gutter_authorship_removed([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_gutter_authorship_removed(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 65535)
    [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_gutter_authored_region(value, command, [index | path]) end)]
  end

  @spec encode_gui_gutter_cursor_diagnostic(map()) :: iodata()
  def encode_gui_gutter_cursor_diagnostic(model), do: encode_gui_gutter_cursor_diagnostic(model, :gui_gutter, [:cursor_diagnostic])

  @spec encode_gui_gutter_cursor_diagnostic(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_gutter_cursor_diagnostic(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:message | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :message)),
    ]
  end

  @spec encode_gui_gutter_diagnostic_overview(map()) :: iodata()
  def encode_gui_gutter_diagnostic_overview(model), do: encode_gui_gutter_diagnostic_overview(model, :gui_gutter, [:diagnostic_overview])

  @spec encode_gui_gutter_diagnostic_overview(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_gutter_diagnostic_overview(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:revision | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :revision)),
      (fn value -> validate_uint!(command, [:retain | path], value, 255); <<value::8>> end).(Map.fetch!(model, :retain)),
    ]
  end

  @spec encode_gui_gutter_diagnostic_overview_marks([term()]) :: iodata()
  def encode_gui_gutter_diagnostic_overview_marks(items) when is_list(items), do: encode_gui_gutter_diagnostic_overview_marks(items, :gui_gutter, [:diagnostic_overview_marks])

  @spec encode_gui_gutter_diagnostic_overview_marks([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_gutter_diagnostic_overview_marks(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 65535)
    [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_gutter_diagnostic_mark(value, command, [index | path]) end)]
  end

  @spec encode_gui_gutter_review_marks([term()]) :: iodata()
  def encode_gui_gutter_review_marks(items) when is_list(items), do: encode_gui_gutter_review_marks(items, :gui_gutter, [:review_marks])

  @spec encode_gui_gutter_review_marks([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_gutter_review_marks(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 65535)
    [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_gutter_review_mark(value, command, [index | path]) end)]
  end

  @spec encode_gui_gutter_authorship_labels([term()]) :: iodata()
  def encode_gui_gutter_authorship_labels(items) when is_list(items), do: encode_gui_gutter_authorship_labels(items, :gui_gutter, [:authorship_labels])

  @spec encode_gui_gutter_authorship_labels([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_gutter_authorship_labels(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 65535)
    [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_gutter_authored_label(value, command, [index | path]) end)]
  end

  @spec encode_gui_gutter_blame_column(map()) :: iodata()
  def encode_gui_gutter_blame_column(model), do: encode_gui_gutter_blame_column(model, :gui_gutter, [:blame_column])

  @spec encode_gui_gutter_blame_column(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_gutter_blame_column(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:mode | path], value, 255); <<value::8>> end).(encode_gutter_blame_mode(Map.fetch!(model, :mode))),
      (fn value -> validate_uint!(command, [:content_epoch | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :content_epoch)),
      (fn value -> validate_uint!(command, [:buffer_sequence | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :buffer_sequence)),
      (fn value -> validate_uint!(command, [:source_line_count | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :source_line_count)),
      (fn value -> validate_uint!(command, [:width_cells | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :width_cells)),
      (fn value -> validate_uint!(command, [:base_revision | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :base_revision)),
      (fn value -> validate_uint!(command, [:revision | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :revision)),
      (fn value -> validate_uint!(command, [:offer | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :offer)),
      (fn value -> validate_uint!(command, [:part_count | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :part_count)),
    ]
  end

  @spec encode_gui_gutter_blame_chunks([term()]) :: iodata()
  def encode_gui_gutter_blame_chunks(items) when is_list(items), do: encode_gui_gutter_blame_chunks(items, :gui_gutter, [:blame_chunks])

  @spec encode_gui_gutter_blame_chunks([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_gutter_blame_chunks(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 65535)
    [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_gutter_blame_splice_part(value, command, [index | path]) end)]
  end

  @spec encode_gui_window_viewport_delta_header(map()) :: iodata()
  def encode_gui_window_viewport_delta_header(model), do: encode_gui_window_viewport_delta_header(model, :gui_window_viewport_delta, [:header])

  @spec encode_gui_window_viewport_delta_header(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_viewport_delta_header(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:window_id | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :window_id)),
      (fn value -> validate_uint!(command, [:content_epoch | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :content_epoch)),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> validate_uint!(command, [:cursor_row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :cursor_row)),
      (fn value -> validate_uint!(command, [:cursor_col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :cursor_col)),
      (fn value -> validate_uint!(command, [:cursor_shape | path], value, 255); <<value::8>> end).(Map.fetch!(model, :cursor_shape)),
      (fn value -> validate_uint!(command, [:scroll_left | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :scroll_left)),
    ]
  end

  @spec encode_gui_window_viewport_delta_rows([term()]) :: iodata()
  def encode_gui_window_viewport_delta_rows(items) when is_list(items), do: encode_gui_window_viewport_delta_rows(items, :gui_window_viewport_delta, [:rows])

  @spec encode_gui_window_viewport_delta_rows([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_viewport_delta_rows(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 4294967295)
    [<<count::32>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_row(value, command, [index | path]) end)]
  end

  @spec encode_gui_window_viewport_delta_accessibility(map()) :: iodata()
  def encode_gui_window_viewport_delta_accessibility(model), do: encode_gui_window_viewport_delta_accessibility(model, :gui_window_viewport_delta, [:accessibility])

  @spec encode_gui_window_viewport_delta_accessibility(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_viewport_delta_accessibility(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:generation | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :generation)),
      (fn value -> validate_uint!(command, [:cursor_row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :cursor_row)),
      (fn value -> validate_uint!(command, [:cursor_utf16 | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :cursor_utf16)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:selection_ranges | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_accessibility_range(value, command, [index | [:selection_ranges | path]]) end)] end).(Map.fetch!(model, :selection_ranges)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
    ]
  end

  @spec encode_gui_window_viewport_delta_hidden_rows([term()]) :: iodata()
  def encode_gui_window_viewport_delta_hidden_rows(items) when is_list(items), do: encode_gui_window_viewport_delta_hidden_rows(items, :gui_window_viewport_delta, [:hidden_rows])

  @spec encode_gui_window_viewport_delta_hidden_rows([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_viewport_delta_hidden_rows(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 4294967295)
    [<<count::32>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_hidden_row_range(value, command, [index | path]) end)]
  end

  @spec encode_gui_window_viewport_delta_file_identity(map()) :: iodata()
  def encode_gui_window_viewport_delta_file_identity(model), do: encode_gui_window_viewport_delta_file_identity(model, :gui_window_viewport_delta, [:file_identity])

  @spec encode_gui_window_viewport_delta_file_identity(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_viewport_delta_file_identity(model, command, path) do
    [
      encode_pane_file_identity(Map.fetch!(model, :identity), command, [:identity | path]),
    ]
  end

  @spec encode_gui_window_viewport_delta_review_source(map()) :: iodata()
  def encode_gui_window_viewport_delta_review_source(model), do: encode_gui_window_viewport_delta_review_source(model, :gui_window_viewport_delta, [:review_source])

  @spec encode_gui_window_viewport_delta_review_source(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_viewport_delta_review_source(model, command, path) do
    [
      encode_pane_review_source(Map.fetch!(model, :source), command, [:source | path]),
    ]
  end

  @spec encode_gui_window_viewport_delta_review_frame(map()) :: iodata()
  def encode_gui_window_viewport_delta_review_frame(model), do: encode_gui_window_viewport_delta_review_frame(model, :gui_window_viewport_delta, [:review_frame])

  @spec encode_gui_window_viewport_delta_review_frame(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_viewport_delta_review_frame(model, command, path) do
    [
      encode_pane_review_frame(Map.fetch!(model, :frame), command, [:frame | path]),
    ]
  end

  @spec encode_gui_window_viewport_delta_minga_cursor(map()) :: iodata()
  def encode_gui_window_viewport_delta_minga_cursor(model), do: encode_gui_window_viewport_delta_minga_cursor(model, :gui_window_viewport_delta, [:minga_cursor])

  @spec encode_gui_window_viewport_delta_minga_cursor(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_viewport_delta_minga_cursor(model, command, path) do
    [
      encode_pane_minga_cursor(Map.fetch!(model, :cursor), command, [:cursor | path]),
    ]
  end

  @spec encode_gui_window_viewport_delta_minga_cursors([term()]) :: iodata()
  def encode_gui_window_viewport_delta_minga_cursors(items) when is_list(items), do: encode_gui_window_viewport_delta_minga_cursors(items, :gui_window_viewport_delta, [:minga_cursors])

  @spec encode_gui_window_viewport_delta_minga_cursors([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_viewport_delta_minga_cursors(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 65535)
    [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_pane_minga_cursor(value, command, [index | path]) end)]
  end

  @spec encode_gui_window_viewport_delta_file_icon(map()) :: iodata()
  def encode_gui_window_viewport_delta_file_icon(model), do: encode_gui_window_viewport_delta_file_icon(model, :gui_window_viewport_delta, [:file_icon])

  @spec encode_gui_window_viewport_delta_file_icon(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_viewport_delta_file_icon(model, command, path) do
    [
      encode_pane_file_icon(Map.fetch!(model, :icon), command, [:icon | path]),
    ]
  end

  @spec encode_gui_window_rows_delta_header(map()) :: iodata()
  def encode_gui_window_rows_delta_header(model), do: encode_gui_window_rows_delta_header(model, :gui_window_rows_delta, [:header])

  @spec encode_gui_window_rows_delta_header(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_rows_delta_header(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:window_id | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :window_id)),
      (fn value -> validate_uint!(command, [:content_epoch | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :content_epoch)),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> validate_uint!(command, [:cursor_row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :cursor_row)),
      (fn value -> validate_uint!(command, [:cursor_col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :cursor_col)),
      (fn value -> validate_uint!(command, [:cursor_shape | path], value, 255); <<value::8>> end).(Map.fetch!(model, :cursor_shape)),
      (fn value -> validate_uint!(command, [:scroll_left | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :scroll_left)),
    ]
  end

  @spec encode_gui_window_rows_delta_rows([term()]) :: iodata()
  def encode_gui_window_rows_delta_rows(items) when is_list(items), do: encode_gui_window_rows_delta_rows(items, :gui_window_rows_delta, [:rows])

  @spec encode_gui_window_rows_delta_rows([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_rows_delta_rows(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 4294967295)
    [<<count::32>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_row(value, command, [index | path]) end)]
  end

  @spec encode_gui_window_rows_delta_accessibility(map()) :: iodata()
  def encode_gui_window_rows_delta_accessibility(model), do: encode_gui_window_rows_delta_accessibility(model, :gui_window_rows_delta, [:accessibility])

  @spec encode_gui_window_rows_delta_accessibility(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_rows_delta_accessibility(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:generation | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :generation)),
      (fn value -> validate_uint!(command, [:cursor_row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :cursor_row)),
      (fn value -> validate_uint!(command, [:cursor_utf16 | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :cursor_utf16)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:selection_ranges | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_accessibility_range(value, command, [index | [:selection_ranges | path]]) end)] end).(Map.fetch!(model, :selection_ranges)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
    ]
  end

  @spec encode_gui_window_rows_delta_hidden_rows([term()]) :: iodata()
  def encode_gui_window_rows_delta_hidden_rows(items) when is_list(items), do: encode_gui_window_rows_delta_hidden_rows(items, :gui_window_rows_delta, [:hidden_rows])

  @spec encode_gui_window_rows_delta_hidden_rows([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_rows_delta_hidden_rows(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 4294967295)
    [<<count::32>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_hidden_row_range(value, command, [index | path]) end)]
  end

  @spec encode_gui_window_rows_delta_file_identity(map()) :: iodata()
  def encode_gui_window_rows_delta_file_identity(model), do: encode_gui_window_rows_delta_file_identity(model, :gui_window_rows_delta, [:file_identity])

  @spec encode_gui_window_rows_delta_file_identity(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_rows_delta_file_identity(model, command, path) do
    [
      encode_pane_file_identity(Map.fetch!(model, :identity), command, [:identity | path]),
    ]
  end

  @spec encode_gui_window_rows_delta_review_source(map()) :: iodata()
  def encode_gui_window_rows_delta_review_source(model), do: encode_gui_window_rows_delta_review_source(model, :gui_window_rows_delta, [:review_source])

  @spec encode_gui_window_rows_delta_review_source(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_rows_delta_review_source(model, command, path) do
    [
      encode_pane_review_source(Map.fetch!(model, :source), command, [:source | path]),
    ]
  end

  @spec encode_gui_window_rows_delta_review_frame(map()) :: iodata()
  def encode_gui_window_rows_delta_review_frame(model), do: encode_gui_window_rows_delta_review_frame(model, :gui_window_rows_delta, [:review_frame])

  @spec encode_gui_window_rows_delta_review_frame(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_rows_delta_review_frame(model, command, path) do
    [
      encode_pane_review_frame(Map.fetch!(model, :frame), command, [:frame | path]),
    ]
  end

  @spec encode_gui_window_rows_delta_minga_cursor(map()) :: iodata()
  def encode_gui_window_rows_delta_minga_cursor(model), do: encode_gui_window_rows_delta_minga_cursor(model, :gui_window_rows_delta, [:minga_cursor])

  @spec encode_gui_window_rows_delta_minga_cursor(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_rows_delta_minga_cursor(model, command, path) do
    [
      encode_pane_minga_cursor(Map.fetch!(model, :cursor), command, [:cursor | path]),
    ]
  end

  @spec encode_gui_window_rows_delta_minga_cursors([term()]) :: iodata()
  def encode_gui_window_rows_delta_minga_cursors(items) when is_list(items), do: encode_gui_window_rows_delta_minga_cursors(items, :gui_window_rows_delta, [:minga_cursors])

  @spec encode_gui_window_rows_delta_minga_cursors([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_rows_delta_minga_cursors(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 65535)
    [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_pane_minga_cursor(value, command, [index | path]) end)]
  end

  @spec encode_gui_window_rows_delta_file_icon(map()) :: iodata()
  def encode_gui_window_rows_delta_file_icon(model), do: encode_gui_window_rows_delta_file_icon(model, :gui_window_rows_delta, [:file_icon])

  @spec encode_gui_window_rows_delta_file_icon(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_window_rows_delta_file_icon(model, command, path) do
    [
      encode_pane_file_icon(Map.fetch!(model, :icon), command, [:icon | path]),
    ]
  end

  @spec encode_gui_surface_layout_placements([term()]) :: iodata()
  def encode_gui_surface_layout_placements(items) when is_list(items), do: encode_gui_surface_layout_placements(items, :gui_surface_layout, [:placements])

  @spec encode_gui_surface_layout_placements([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_surface_layout_placements(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 65535)
    [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_surface_placement(value, command, [index | path]) end)]
  end

  @spec encode_gui_picker_header(map()) :: iodata()
  def encode_gui_picker_header(model), do: encode_gui_picker_header(model, :gui_picker, [:header])

  @spec encode_gui_picker_header(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_picker_header(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:visible | path], value, 255); <<value::8>> end).(Map.fetch!(model, :visible)),
      (fn value -> validate_uint!(command, [:selected_index | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :selected_index)),
      (fn value -> validate_uint!(command, [:filtered_count | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :filtered_count)),
      (fn value -> validate_uint!(command, [:total_count | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :total_count)),
      (fn value -> validate_uint!(command, [:has_preview | path], value, 255); <<value::8>> end).(Map.fetch!(model, :has_preview)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:title | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :title)),
      (fn value -> validate_uint!(command, [:activation_generation | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :activation_generation)),
      (fn value -> validate_uint!(command, [:list_revision | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :list_revision)),
      (fn value -> validate_uint!(command, [:presentation | path], value, 255); <<value::8>> end).(Map.fetch!(model, :presentation)),
    ]
  end

  @spec encode_gui_picker_query(map()) :: iodata()
  def encode_gui_picker_query(model), do: encode_gui_picker_query(model, :gui_picker, [:query])

  @spec encode_gui_picker_query(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_picker_query(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:text | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :text)),
      (fn value -> validate_uint!(command, [:generation | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :generation)),
      (fn value -> validate_uint!(command, [:acknowledged_edit_seq | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :acknowledged_edit_seq)),
    ]
  end

  @spec encode_gui_picker_items([term()]) :: iodata()
  def encode_gui_picker_items(items) when is_list(items), do: encode_gui_picker_items(items, :gui_picker, [:items])

  @spec encode_gui_picker_items([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_picker_items(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 65535)
    [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_picker_item(value, command, [index | path]) end)]
  end

  @spec encode_gui_picker_mode_prefix(map()) :: iodata()
  def encode_gui_picker_mode_prefix(model), do: encode_gui_picker_mode_prefix(model, :gui_picker, [:mode_prefix])

  @spec encode_gui_picker_mode_prefix(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_picker_mode_prefix(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:text | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :text)),
    ]
  end

  @spec encode_gui_picker_load_status(map()) :: iodata()
  def encode_gui_picker_load_status(model), do: encode_gui_picker_load_status(model, :gui_picker, [:load_status])

  @spec encode_gui_picker_load_status(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_picker_load_status(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:status | path], value, 255); <<value::8>> end).(Map.fetch!(model, :status)),
      if Map.fetch!(model, :status) == 2 do
        [
          (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:message | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :message)),
        ]
      else
        []
      end
    ]
  end

  @spec encode_gui_picker_empty(map()) :: iodata()
  def encode_gui_picker_empty(model), do: encode_gui_picker_empty(model, :gui_picker, [:empty])

  @spec encode_gui_picker_empty(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_picker_empty(model, command, path) do
    [
      encode_empty_list(Map.fetch!(model, :empty), command, [:empty | path]),
      (fn value -> validate_uint!(command, [:list_keys | path], value, 255); <<value::8>> end).(Map.fetch!(model, :list_keys)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:hints | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_key_hint(value, command, [index | [:hints | path]]) end)] end).(Map.fetch!(model, :hints)),
    ]
  end

  @spec encode_gui_picker_keys([term()]) :: iodata()
  def encode_gui_picker_keys(items) when is_list(items), do: encode_gui_picker_keys(items, :gui_picker, [:keys])

  @spec encode_gui_picker_keys([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_picker_keys(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 4294967295)
    [<<count::32>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_picker_key(value, command, [index | path]) end)]
  end

  @spec encode_gui_picker_enter_selection(map()) :: iodata()
  def encode_gui_picker_enter_selection(model), do: encode_gui_picker_enter_selection(model, :gui_picker, [:enter_selection])

  @spec encode_gui_picker_enter_selection(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_picker_enter_selection(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:selects | path], value, 255); <<value::8>> end).(Map.fetch!(model, :selects)),
    ]
  end

  @spec encode_gui_picker_hints([term()]) :: iodata()
  def encode_gui_picker_hints(items) when is_list(items), do: encode_gui_picker_hints(items, :gui_picker, [:hints])

  @spec encode_gui_picker_hints([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_picker_hints(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 255)
    [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_key_hint(value, command, [index | path]) end)]
  end

  @spec encode_gui_picker_picker_presentation(map()) :: iodata()
  def encode_gui_picker_picker_presentation(model), do: encode_gui_picker_picker_presentation(model, :gui_picker, [:picker_presentation])

  @spec encode_gui_picker_picker_presentation(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_picker_picker_presentation(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:row_layout | path], value, 255); <<value::8>> end).(encode_gui_picker_row_layout(Map.fetch!(model, :row_layout))),
      (fn value -> validate_uint!(command, [:label_style | path], value, 255); <<value::8>> end).(encode_gui_picker_label_style(Map.fetch!(model, :label_style))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:placeholder | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :placeholder)),
    ]
  end

  @spec encode_gui_picker_item_columns([term()]) :: iodata()
  def encode_gui_picker_item_columns(items) when is_list(items), do: encode_gui_picker_item_columns(items, :gui_picker, [:item_columns])

  @spec encode_gui_picker_item_columns([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_picker_item_columns(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 65535)
    [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_picker_item_columns(value, command, [index | path]) end)]
  end

  @spec encode_gui_picker_group_notices([term()]) :: iodata()
  def encode_gui_picker_group_notices(items) when is_list(items), do: encode_gui_picker_group_notices(items, :gui_picker, [:group_notices])

  @spec encode_gui_picker_group_notices([term()], atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_picker_group_notices(items, command, path) when is_list(items) do
    count = Enum.count(items)
    validate_uint!(command, path, count, 65535)
    [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_picker_group_notice(value, command, [index | path]) end)]
  end

  @spec encode_gui_agent_chat_header(map()) :: iodata()
  def encode_gui_agent_chat_header(model), do: encode_gui_agent_chat_header(model, :gui_agent_chat, [:header])

  @spec encode_gui_agent_chat_header(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_header(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:visible | path], value, 255); <<value::8>> end).(Map.fetch!(model, :visible)),
      (fn value -> validate_uint!(command, [:status | path], value, 255); <<value::8>> end).(Map.fetch!(model, :status)),
    ]
  end

  @spec encode_gui_agent_chat_draft_attachments(map()) :: iodata()
  def encode_gui_agent_chat_draft_attachments(model), do: encode_gui_agent_chat_draft_attachments(model, :gui_agent_chat, [:draft_attachments])

  @spec encode_gui_agent_chat_draft_attachments(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_draft_attachments(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:count | path], value, 255); <<value::8>> end).(Map.fetch!(model, :count)),
      (fn value -> validate_uint!(command, [:offer | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :offer)),
    ]
  end

  @spec encode_gui_agent_chat_prompt_presentation(map()) :: iodata()
  def encode_gui_agent_chat_prompt_presentation(model), do: encode_gui_agent_chat_prompt_presentation(model, :gui_agent_chat, [:prompt_presentation])

  @spec encode_gui_agent_chat_prompt_presentation(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_prompt_presentation(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:generation | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :generation)),
    ]
  end

  @spec encode_gui_agent_chat_queue_target(map()) :: iodata()
  def encode_gui_agent_chat_queue_target(model), do: encode_gui_agent_chat_queue_target(model, :gui_agent_chat, [:queue_target])

  @spec encode_gui_agent_chat_queue_target(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_queue_target(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:session_id | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :session_id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:request_id | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :request_id)),
      (fn value -> validate_uint!(command, [:sequence | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :sequence)),
    ]
  end

  @spec encode_gui_agent_chat_lifecycle(map()) :: iodata()
  def encode_gui_agent_chat_lifecycle(model), do: encode_gui_agent_chat_lifecycle(model, :gui_agent_chat, [:lifecycle])

  @spec encode_gui_agent_chat_lifecycle(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_lifecycle(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:kind | path], value, 255); <<value::8>> end).(Map.fetch!(model, :kind)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:reason | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :reason)),
      (fn value -> validate_uint!(command, [:remedy | path], value, 255); <<value::8>> end).(Map.fetch!(model, :remedy)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:action_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :action_label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:key_hint | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :key_hint)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:headline | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :headline)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:note | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :note)),
    ]
  end

  @spec encode_gui_agent_chat_composer_hints(map()) :: iodata()
  def encode_gui_agent_chat_composer_hints(model), do: encode_gui_agent_chat_composer_hints(model, :gui_agent_chat, [:composer_hints])

  @spec encode_gui_agent_chat_composer_hints(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_composer_hints(model, command, path) do
    [
      (fn items -> count = Enum.count(items); validate_uint!(command, [:hints | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_composer_hint(value, command, [index | [:hints | path]]) end)] end).(Map.fetch!(model, :hints)),
    ]
  end

  @spec encode_gui_agent_chat_continue_target(map()) :: iodata()
  def encode_gui_agent_chat_continue_target(model), do: encode_gui_agent_chat_continue_target(model, :gui_agent_chat, [:continue_target])

  @spec encode_gui_agent_chat_continue_target(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_continue_target(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:session_id | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :session_id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:request_id | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :request_id)),
    ]
  end

  @spec encode_gui_agent_chat_conversation_title(map()) :: iodata()
  def encode_gui_agent_chat_conversation_title(model), do: encode_gui_agent_chat_conversation_title(model, :gui_agent_chat, [:conversation_title])

  @spec encode_gui_agent_chat_conversation_title(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_conversation_title(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:title | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :title)),
    ]
  end

  @spec encode_gui_agent_chat_context_usage(map()) :: iodata()
  def encode_gui_agent_chat_context_usage(model), do: encode_gui_agent_chat_context_usage(model, :gui_agent_chat, [:context_usage])

  @spec encode_gui_agent_chat_context_usage(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_context_usage(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:detail | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :detail)),
    ]
  end

  @spec encode_gui_agent_chat_pending_model_change(map()) :: iodata()
  def encode_gui_agent_chat_pending_model_change(model), do: encode_gui_agent_chat_pending_model_change(model, :gui_agent_chat, [:pending_model_change])

  @spec encode_gui_agent_chat_pending_model_change(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_pending_model_change(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
    ]
  end

  @spec encode_gui_agent_chat_thinking_options(map()) :: iodata()
  def encode_gui_agent_chat_thinking_options(model), do: encode_gui_agent_chat_thinking_options(model, :gui_agent_chat, [:thinking_options])

  @spec encode_gui_agent_chat_thinking_options(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_thinking_options(model, command, path) do
    [
      (fn items -> count = Enum.count(items); validate_uint!(command, [:options | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_thinking_option(value, command, [index | [:options | path]]) end)] end).(Map.fetch!(model, :options)),
    ]
  end

  @spec encode_gui_agent_chat_pane_label(map()) :: iodata()
  def encode_gui_agent_chat_pane_label(model), do: encode_gui_agent_chat_pane_label(model, :gui_agent_chat, [:pane_label])

  @spec encode_gui_agent_chat_pane_label(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_pane_label(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:focused | path], value, 255); <<value::8>> end).(Map.fetch!(model, :focused)),
    ]
  end

  @spec encode_gui_agent_chat_model_pill(map()) :: iodata()
  def encode_gui_agent_chat_model_pill(model), do: encode_gui_agent_chat_model_pill(model, :gui_agent_chat, [:model_pill])

  @spec encode_gui_agent_chat_model_pill(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_model_pill(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
    ]
  end

  @spec encode_gui_agent_chat_reply_chrome(map()) :: iodata()
  def encode_gui_agent_chat_reply_chrome(model), do: encode_gui_agent_chat_reply_chrome(model, :gui_agent_chat, [:reply_chrome])

  @spec encode_gui_agent_chat_reply_chrome(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_reply_chrome(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:session_started_at_unix_ms | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :session_started_at_unix_ms)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:review_key | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :review_key)),
    ]
  end

  @spec encode_gui_agent_chat_pane_target(map()) :: iodata()
  def encode_gui_agent_chat_pane_target(model), do: encode_gui_agent_chat_pane_target(model, :gui_agent_chat, [:pane_target])

  @spec encode_gui_agent_chat_pane_target(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_pane_target(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:window_id | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :window_id)),
      (fn value -> validate_uint!(command, [:generation | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :generation)),
    ]
  end

  @spec encode_gui_agent_chat_stop_key_hint(map()) :: iodata()
  def encode_gui_agent_chat_stop_key_hint(model), do: encode_gui_agent_chat_stop_key_hint(model, :gui_agent_chat, [:stop_key_hint])

  @spec encode_gui_agent_chat_stop_key_hint(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_stop_key_hint(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:key | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :key)),
    ]
  end

  @spec encode_gui_agent_chat_transcript_focus(map()) :: iodata()
  def encode_gui_agent_chat_transcript_focus(model), do: encode_gui_agent_chat_transcript_focus(model, :gui_agent_chat, [:transcript_focus])

  @spec encode_gui_agent_chat_transcript_focus(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_transcript_focus(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:focused_entry_id | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :focused_entry_id)),
      (fn value -> validate_uint!(command, [:focused_block_index | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :focused_block_index)),
      (fn value -> validate_uint!(command, [:rail_toggle_entry_id | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :rail_toggle_entry_id)),
      (fn value -> validate_uint!(command, [:rail_toggle_gen | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :rail_toggle_gen)),
      (fn value -> validate_uint!(command, [:scroll_cmd | path], value, 255); <<value::8>> end).(Map.fetch!(model, :scroll_cmd)),
      (fn value -> validate_uint!(command, [:scroll_gen | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :scroll_gen)),
    ]
  end

  @spec encode_gui_agent_chat_working_folder(map()) :: iodata()
  def encode_gui_agent_chat_working_folder(model), do: encode_gui_agent_chat_working_folder(model, :gui_agent_chat, [:working_folder])

  @spec encode_gui_agent_chat_working_folder(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_working_folder(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:kind | path], value, 255); <<value::8>> end).(encode_agent_working_folder_kind(Map.fetch!(model, :kind))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:path | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :path)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:detail | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :detail)),
      (fn value -> validate_uint!(command, [:can_move | path], value, 255); <<value::8>> end).(Map.fetch!(model, :can_move)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:remote_host | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :remote_host)),
      (fn value -> validate_uint!(command, [:remote_status | path], value, 255); <<value::8>> end).(encode_agent_remote_connection_status(Map.fetch!(model, :remote_status))),
    ]
  end

  @spec encode_gui_agent_chat_send_error_recovery(map()) :: iodata()
  def encode_gui_agent_chat_send_error_recovery(model), do: encode_gui_agent_chat_send_error_recovery(model, :gui_agent_chat, [:send_error_recovery])

  @spec encode_gui_agent_chat_send_error_recovery(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_send_error_recovery(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:message_id | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :message_id)),
      (fn value -> validate_uint!(command, [:offer | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :offer)),
      (fn value -> validate_uint!(command, [:kind | path], value, 255); <<value::8>> end).(encode_agent_send_error_recovery_kind(Map.fetch!(model, :kind))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:action_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :action_label)),
      (fn value -> validate_uint!(command, [:pending | path], value, 255); <<value::8>> end).(Map.fetch!(model, :pending)),
    ]
  end

  @spec encode_gui_agent_chat_stopping(map()) :: iodata()
  def encode_gui_agent_chat_stopping(model), do: encode_gui_agent_chat_stopping(model, :gui_agent_chat, [:stopping])

  @spec encode_gui_agent_chat_stopping(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_stopping(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:pending | path], value, 255); <<value::8>> end).(Map.fetch!(model, :pending)),
    ]
  end

  @spec encode_gui_agent_chat_model_routing(map()) :: iodata()
  def encode_gui_agent_chat_model_routing(model), do: encode_gui_agent_chat_model_routing(model, :gui_agent_chat, [:model_routing])

  @spec encode_gui_agent_chat_model_routing(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_model_routing(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:route_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :route_label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:credential_profile | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :credential_profile)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:capabilities_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :capabilities_label)),
      (fn value -> validate_uint!(command, [:context_pressure_percent | path], value, 255); <<value::8>> end).(Map.fetch!(model, :context_pressure_percent)),
      (fn value -> validate_uint!(command, [:context_pressure_high | path], value, 255); <<value::8>> end).(Map.fetch!(model, :context_pressure_high)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:session_details_hint | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :session_details_hint)),
    ]
  end

  @spec encode_gui_agent_chat_draft_attachment_items(map()) :: iodata()
  def encode_gui_agent_chat_draft_attachment_items(model), do: encode_gui_agent_chat_draft_attachment_items(model, :gui_agent_chat, [:draft_attachment_items])

  @spec encode_gui_agent_chat_draft_attachment_items(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_chat_draft_attachment_items(model, command, path) do
    [
      (fn items -> count = Enum.count(items); validate_uint!(command, [:items | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_draft_attachment_item(value, command, [index | [:items | path]]) end)] end).(Map.fetch!(model, :items)),
    ]
  end

  @spec encode_gui_theme(map()) :: iodata()
  def encode_gui_theme(model), do: encode_gui_theme(model, :gui_theme, [])

  @spec encode_gui_theme(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_theme(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:color_count | path], value, 255); <<value::8>> end).(Map.fetch!(model, :color_count)),
    ]
  end

  @spec encode_gui_picker_preview(map()) :: iodata()
  def encode_gui_picker_preview(model), do: encode_gui_picker_preview(model, :gui_picker_preview, [])

  @spec encode_gui_picker_preview(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_picker_preview(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:visible | path], value, 255); <<value::8>> end).(Map.fetch!(model, :visible)),
    ]
  end

  @spec encode_gui_completion(map()) :: iodata()
  def encode_gui_completion(model), do: encode_gui_completion(model, :gui_completion, [])

  @spec encode_gui_completion(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_completion(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:visible | path], value, 255); <<value::8>> end).(Map.fetch!(model, :visible)),
      if Map.fetch!(model, :visible) == 1 do
        [
          (fn value -> validate_uint!(command, [:cursor_row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :cursor_row)),
          (fn value -> validate_uint!(command, [:cursor_col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :cursor_col)),
          (fn value -> validate_uint!(command, [:selected_offset | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :selected_offset)),
          (fn items -> count = Enum.count(items); validate_uint!(command, [:items | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_completion_item(value, command, [index | [:items | path]]) end)] end).(Map.fetch!(model, :items)),
          (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:selected_item_id | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :selected_item_id)),
          (fn value -> validate_uint!(command, [:total_count | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :total_count)),
          (fn value -> validate_uint!(command, [:matched_count | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :matched_count)),
          (fn value -> validate_uint!(command, [:incomplete | path], value, 255); <<value::8>> end).(Map.fetch!(model, :incomplete)),
          (fn value -> validate_uint!(command, [:generation | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :generation)),
        ]
      else
        []
      end
    ]
  end

  @spec encode_gui_which_key_panel(map()) :: iodata()
  def encode_gui_which_key_panel(model), do: encode_gui_which_key_panel(model, :gui_which_key_panel, [])

  @spec encode_gui_which_key_panel(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_which_key_panel(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:visible | path], value, 255); <<value::8>> end).(Map.fetch!(model, :visible)),
      if Map.fetch!(model, :visible) == 1 do
        [
          (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:path | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :path)),
          (fn items -> count = Enum.count(items); validate_uint!(command, [:crumbs | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_which_key_crumb(value, command, [index | [:crumbs | path]]) end)] end).(Map.fetch!(model, :crumbs)),
          (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:count | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :count)),
          (fn value -> validate_uint!(command, [:count_tone | path], value, 255); <<value::8>> end).(Map.fetch!(model, :count_tone)),
          (fn items -> count = Enum.count(items); validate_uint!(command, [:hints | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_which_key_hint(value, command, [index | [:hints | path]]) end)] end).(Map.fetch!(model, :hints)),
          (fn items -> count = Enum.count(items); validate_uint!(command, [:entries | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_which_key_panel_entry(value, command, [index | [:entries | path]]) end)] end).(Map.fetch!(model, :entries)),
        ]
      else
        []
      end
    ]
  end

  @spec encode_gui_agent_transcript_details(map()) :: iodata()
  def encode_gui_agent_transcript_details(model), do: encode_gui_agent_transcript_details(model, :gui_agent_transcript_details, [])

  @spec encode_gui_agent_transcript_details(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_transcript_details(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:epoch | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :epoch)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:entries | path], count, 4294967295); [<<count::32>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_agent_transcript_entry_details(value, command, [index | [:entries | path]]) end)] end).(Map.fetch!(model, :entries)),
    ]
  end

  @spec encode_gui_focus_owner(map()) :: iodata()
  def encode_gui_focus_owner(model), do: encode_gui_focus_owner(model, :gui_focus_owner, [])

  @spec encode_gui_focus_owner(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_focus_owner(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:responder | path], value, 255); <<value::8>> end).(Map.fetch!(model, :responder)),
      (fn value -> validate_uint!(command, [:surface | path], value, 255); <<value::8>> end).(Map.fetch!(model, :surface)),
      (fn value -> validate_uint!(command, [:window_id | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :window_id)),
      (fn value -> validate_uint!(command, [:generation | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :generation)),
    ]
  end

  @spec encode_gui_minibuffer(map()) :: iodata()
  def encode_gui_minibuffer(model), do: encode_gui_minibuffer(model, :gui_minibuffer, [])

  @spec encode_gui_minibuffer(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_minibuffer(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:visible | path], value, 255); <<value::8>> end).(Map.fetch!(model, :visible)),
    ]
  end

  @spec encode_gui_split_separators(map()) :: iodata()
  def encode_gui_split_separators(model), do: encode_gui_split_separators(model, :gui_split_separators, [])

  @spec encode_gui_split_separators(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_split_separators(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:bg | path], value, 16777215); <<value::24>> end).(Map.fetch!(model, :bg)),
      (fn value -> validate_uint!(command, [:vertical_count | path], value, 255); <<value::8>> end).(Map.fetch!(model, :vertical_count)),
    ]
  end

  @spec encode_gui_gutter_sep(map()) :: iodata()
  def encode_gui_gutter_sep(model), do: encode_gui_gutter_sep(model, :gui_gutter_sep, [])

  @spec encode_gui_gutter_sep(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_gutter_sep(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :col)),
      (fn value -> validate_uint!(command, [:bg | path], value, 16777215); <<value::24>> end).(Map.fetch!(model, :bg)),
    ]
  end

  @spec encode_gui_search_state(map()) :: iodata()
  def encode_gui_search_state(model), do: encode_gui_search_state(model, :gui_search_state, [])

  @spec encode_gui_search_state(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_search_state(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:active | path], value, 255); <<value::8>> end).(Map.fetch!(model, :active)),
      (fn value -> validate_uint!(command, [:match_count | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :match_count)),
      (fn value -> validate_uint!(command, [:current_index | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :current_index)),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:query | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :query)),
      (fn value -> validate_uint!(command, [:session_id | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :session_id)),
      (fn value -> validate_uint!(command, [:acknowledged_edit_seq | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :acknowledged_edit_seq)),
      (fn value -> validate_uint!(command, [:status | path], value, 255); <<value::8>> end).(Map.fetch!(model, :status)),
    ]
  end

  @spec encode_gui_tasks_drawer(map()) :: iodata()
  def encode_gui_tasks_drawer(model), do: encode_gui_tasks_drawer(model, :gui_tasks_drawer, [])

  @spec encode_gui_tasks_drawer(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_tasks_drawer(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:visible | path], value, 255); <<value::8>> end).(Map.fetch!(model, :visible)),
      (fn value -> validate_uint!(command, [:focused | path], value, 255); <<value::8>> end).(Map.fetch!(model, :focused)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:name | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :name)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:title | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :title)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:note | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :note)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:counts | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_tasks_drawer_count(value, command, [index | [:counts | path]]) end)] end).(Map.fetch!(model, :counts)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:hints | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_tasks_drawer_hint(value, command, [index | [:hints | path]]) end)] end).(Map.fetch!(model, :hints)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:rows | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_tasks_drawer_row(value, command, [index | [:rows | path]]) end)] end).(Map.fetch!(model, :rows)),
      (fn value -> validate_uint!(command, [:view | path], value, 255); <<value::8>> end).(Map.fetch!(model, :view)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:view_title | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :view_title)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:view_lines | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_tasks_drawer_line(value, command, [index | [:view_lines | path]]) end)] end).(Map.fetch!(model, :view_lines)),
      (fn value -> validate_uint!(command, [:view_offset | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :view_offset)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:prompt | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :prompt)),
      (fn value -> validate_uint!(command, [:has_empty | path], value, 255); <<value::8>> end).(Map.fetch!(model, :has_empty)),
      encode_empty_list(Map.fetch!(model, :empty), command, [:empty | path]),
      (fn value -> validate_uint!(command, [:key_offer | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :key_offer)),
    ]
  end

  @spec encode_gui_structured_list(map()) :: iodata()
  def encode_gui_structured_list(model), do: encode_gui_structured_list(model, :gui_structured_list, [])

  @spec encode_gui_structured_list(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_structured_list(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:surface_id | path], value, 255); <<value::8>> end).(encode_structured_list_surface(Map.fetch!(model, :surface_id))),
      (fn value -> validate_uint!(command, [:instance_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :instance_id)),
      (fn value -> validate_uint!(command, [:placement | path], value, 255); <<value::8>> end).(encode_structured_list_placement(Map.fetch!(model, :placement))),
      (fn value -> validate_uint!(command, [:offer | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :offer)),
      (fn value -> validate_uint!(command, [:focused | path], value, 255); <<value::8>> end).(Map.fetch!(model, :focused)),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> validate_uint!(command, [:status | path], value, 255); <<value::8>> end).(encode_structured_list_status(Map.fetch!(model, :status))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:status_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :status_label)),
      (fn value -> validate_uint!(command, [:height_percent | path], value, 255); <<value::8>> end).(Map.fetch!(model, :height_percent)),
      (fn value -> validate_uint!(command, [:selected_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :selected_id)),
      (fn value -> validate_uint!(command, [:current_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :current_id)),
      (fn value -> validate_uint!(command, [:marked_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :marked_id)),
      (fn value -> validate_uint!(command, [:anchor_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :anchor_id)),
      (fn value -> validate_uint!(command, [:resume_generation | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :resume_generation)),
      (fn value -> validate_uint!(command, [:scroll_sequence | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :scroll_sequence)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:title | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :title)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:subtitle | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :subtitle)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:footer_caption | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :footer_caption)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:hints | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_structured_list_hint(value, command, [index | [:hints | path]]) end)] end).(Map.fetch!(model, :hints)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:controls | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_structured_list_control(value, command, [index | [:controls | path]]) end)] end).(Map.fetch!(model, :controls)),
      encode_structured_list_banner(Map.fetch!(model, :banner), command, [:banner | path]),
      encode_empty_list(Map.fetch!(model, :empty), command, [:empty | path]),
      (fn value -> validate_uint!(command, [:replace_rows | path], value, 255); <<value::8>> end).(Map.fetch!(model, :replace_rows)),
      (fn value -> validate_uint!(command, [:first_retained_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :first_retained_id)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:rows | path], count, 4294967295); [<<count::32>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_structured_list_row(value, command, [index | [:rows | path]]) end)] end).(Map.fetch!(model, :rows)),
      (fn value -> validate_uint!(command, [:chrome_anchor | path], value, 255); <<value::8>> end).(encode_chrome_anchor(Map.fetch!(model, :chrome_anchor))),
    ]
  end

  @spec encode_gui_popover_card(map()) :: iodata()
  def encode_gui_popover_card(model), do: encode_gui_popover_card(model, :gui_popover_card, [])

  @spec encode_gui_popover_card(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_popover_card(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:surface_id | path], value, 255); <<value::8>> end).(encode_popover_card_surface(Map.fetch!(model, :surface_id))),
      (fn value -> validate_uint!(command, [:card_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :card_id)),
      (fn value -> validate_uint!(command, [:offer | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :offer)),
      (fn value -> validate_uint!(command, [:placement | path], value, 255); <<value::8>> end).(encode_popover_placement(Map.fetch!(model, :placement))),
      (fn value -> validate_uint!(command, [:size_hint | path], value, 255); <<value::8>> end).(encode_popover_size(Map.fetch!(model, :size_hint))),
      (fn value -> validate_uint!(command, [:extent_kind | path], value, 255); <<value::8>> end).(encode_popover_extent_kind(Map.fetch!(model, :extent_kind))),
      (fn value -> validate_uint!(command, [:extent_value | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :extent_value)),
      (fn value -> validate_uint!(command, [:anchor_row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :anchor_row)),
      (fn value -> validate_uint!(command, [:anchor_col | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :anchor_col)),
      (fn value -> validate_uint!(command, [:focused | path], value, 255); <<value::8>> end).(Map.fetch!(model, :focused)),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> validate_uint!(command, [:scroll_offset | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :scroll_offset)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:title | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :title)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:subtitle | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :subtitle)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:badge | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :badge)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:actions | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_popover_action(value, command, [index | [:actions | path]]) end)] end).(Map.fetch!(model, :actions)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:blocks | path], count, 4294967295); [<<count::32>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_popover_block(value, command, [index | [:blocks | path]]) end)] end).(Map.fetch!(model, :blocks)),
      (fn value -> validate_uint!(command, [:chrome_anchor | path], value, 255); <<value::8>> end).(encode_chrome_anchor(Map.fetch!(model, :chrome_anchor))),
      if Map.fetch!(model, :flags) >= 128 do
        [
          (fn items -> count = Enum.count(items); validate_uint!(command, [:payload_actions | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_popover_payload_action(value, command, [index | [:payload_actions | path]]) end)] end).(Map.fetch!(model, :payload_actions)),
        ]
      else
        []
      end
    ]
  end

  @spec encode_gui_new_project_modal(map()) :: iodata()
  def encode_gui_new_project_modal(model), do: encode_gui_new_project_modal(model, :gui_new_project_modal, [])

  @spec encode_gui_new_project_modal(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_new_project_modal(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:visible | path], value, 255); <<value::8>> end).(Map.fetch!(model, :visible)),
      (fn value -> validate_uint!(command, [:is_existing_git | path], value, 255); <<value::8>> end).(Map.fetch!(model, :is_existing_git)),
      (fn value -> validate_uint!(command, [:submitting | path], value, 255); <<value::8>> end).(Map.fetch!(model, :submitting)),
      (fn value -> validate_uint!(command, [:can_submit | path], value, 255); <<value::8>> end).(Map.fetch!(model, :can_submit)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:title | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :title)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:path_text | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :path_text)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:resolved_path | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :resolved_path)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:error | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :error)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:status_text | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :status_text)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:create_hint | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :create_hint)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:submit_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :submit_label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:submit_key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :submit_key)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:cancel_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :cancel_label)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:cancel_key | path], byte_size(bin), 255); <<byte_size(bin)::8, bin::binary>> end).(Map.fetch!(model, :cancel_key)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:steps | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_new_project_step(value, command, [index | [:steps | path]]) end)] end).(Map.fetch!(model, :steps)),
      (fn value -> validate_uint!(command, [:generation | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :generation)),
      (fn value -> validate_uint!(command, [:acknowledged_edit_seq | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :acknowledged_edit_seq)),
    ]
  end

  @spec encode_gui_onboarding(map()) :: iodata()
  def encode_gui_onboarding(model), do: encode_gui_onboarding(model, :gui_onboarding, [])

  @spec encode_gui_onboarding(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_onboarding(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:visible | path], value, 255); <<value::8>> end).(Map.fetch!(model, :visible)),
      (fn value -> validate_uint!(command, [:step_index | path], value, 255); <<value::8>> end).(Map.fetch!(model, :step_index)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:steps | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_onboarding_step(value, command, [index | [:steps | path]]) end)] end).(Map.fetch!(model, :steps)),
      encode_onboarding_header(Map.fetch!(model, :header), command, [:header | path]),
      encode_onboarding_keys_section(Map.fetch!(model, :keys), command, [:keys | path]),
      encode_onboarding_appearance_section(Map.fetch!(model, :appearance), command, [:appearance | path]),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:config_preview_lines | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_onboarding_config_preview_line(value, command, [index | [:config_preview_lines | path]]) end)] end).(Map.fetch!(model, :config_preview_lines)),
      encode_onboarding_nav(Map.fetch!(model, :nav), command, [:nav | path]),
      encode_onboarding_ai_section(Map.fetch!(model, :ai), command, [:ai | path]),
      encode_onboarding_finish_result(Map.fetch!(model, :finish), command, [:finish | path]),
      (fn value -> validate_uint!(command, [:font_selection_seq | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :font_selection_seq)),
      encode_onboarding_integrations_section(Map.fetch!(model, :integrations), command, [:integrations | path]),
      encode_onboarding_extras_section(Map.fetch!(model, :extras), command, [:extras | path]),
    ]
  end

  @spec encode_gui_task_review(map()) :: iodata()
  def encode_gui_task_review(model), do: encode_gui_task_review(model, :gui_task_review, [])

  @spec encode_gui_task_review(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_task_review(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:window_id | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :window_id)),
      (fn value -> validate_uint!(command, [:generation | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :generation)),
      (fn value -> validate_uint!(command, [:offer | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :offer)),
      (fn value -> validate_uint!(command, [:selected_line | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :selected_line)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:closed_groups | path], count, 4294967295); [<<count::32>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_task_review_fold(value, command, [index | [:closed_groups | path]]) end)] end).(Map.fetch!(model, :closed_groups)),
      (fn value -> validate_uint!(command, [:replace_nodes | path], value, 255); <<value::8>> end).(Map.fetch!(model, :replace_nodes)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:nodes | path], count, 4294967295); [<<count::32>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_task_review_node(value, command, [index | [:nodes | path]]) end)] end).(Map.fetch!(model, :nodes)),
    ]
  end

  @spec encode_gui_agent_queue(map()) :: iodata()
  def encode_gui_agent_queue(model), do: encode_gui_agent_queue(model, :gui_agent_queue, [])

  @spec encode_gui_agent_queue(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_agent_queue(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:visible | path], value, 255); <<value::8>> end).(Map.fetch!(model, :visible)),
      if Map.fetch!(model, :visible) == 1 do
        [
          (fn value -> validate_uint!(command, [:focused | path], value, 255); <<value::8>> end).(Map.fetch!(model, :focused)),
          (fn value -> validate_uint!(command, [:workspace_id | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :workspace_id)),
          (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:record_id | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :record_id)),
          (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:title | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :title)),
          (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:summary | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :summary)),
          (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:removed_note | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :removed_note)),
          (fn value -> validate_uint!(command, [:selected_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :selected_id)),
          (fn items -> count = Enum.count(items); validate_uint!(command, [:hints | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_agent_queue_hint(value, command, [index | [:hints | path]]) end)] end).(Map.fetch!(model, :hints)),
          (fn items -> count = Enum.count(items); validate_uint!(command, [:pending | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_agent_queue_row(value, command, [index | [:pending | path]]) end)] end).(Map.fetch!(model, :pending)),
          (fn items -> count = Enum.count(items); validate_uint!(command, [:removed | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_agent_queue_row(value, command, [index | [:removed | path]]) end)] end).(Map.fetch!(model, :removed)),
          encode_empty_list(Map.fetch!(model, :empty), command, [:empty | path]),
        ]
      else
        []
      end
    ]
  end

  @spec encode_gui_subagent_peek(map()) :: iodata()
  def encode_gui_subagent_peek(model), do: encode_gui_subagent_peek(model, :gui_subagent_peek, [])

  @spec encode_gui_subagent_peek(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_subagent_peek(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:parent_window_id | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :parent_window_id)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:steps | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_subagent_peek_step(value, command, [index | [:steps | path]]) end)] end).(Map.fetch!(model, :steps)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:panes | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_subagent_peek_pane(value, command, [index | [:panes | path]]) end)] end).(Map.fetch!(model, :panes)),
    ]
  end

  @spec encode_gui_act_menu(map()) :: iodata()
  def encode_gui_act_menu(model), do: encode_gui_act_menu(model, :gui_act_menu, [])

  @spec encode_gui_act_menu(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_act_menu(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:visible | path], value, 255); <<value::8>> end).(Map.fetch!(model, :visible)),
      if Map.fetch!(model, :visible) == 1 do
        [
          (fn value -> validate_uint!(command, [:offer_id | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :offer_id)),
          (fn value -> validate_uint!(command, [:role | path], value, 255); <<value::8>> end).(Map.fetch!(model, :role)),
          (fn value -> validate_uint!(command, [:bound_keys | path], value, 255); <<value::8>> end).(Map.fetch!(model, :bound_keys)),
          (fn value -> validate_uint!(command, [:anchor_row | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :anchor_row)),
          (fn value -> validate_uint!(command, [:anchor_column | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :anchor_column)),
          (fn value -> validate_uint!(command, [:selected | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :selected)),
          (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:title | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :title)),
          (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:query | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :query)),
          (fn items -> count = Enum.count(items); validate_uint!(command, [:lead | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_act_menu_row(value, command, [index | [:lead | path]]) end)] end).(Map.fetch!(model, :lead)),
          (fn items -> count = Enum.count(items); validate_uint!(command, [:rows | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_act_menu_row(value, command, [index | [:rows | path]]) end)] end).(Map.fetch!(model, :rows)),
        ]
      else
        []
      end
    ]
  end

  @spec encode_gui_notifications(map()) :: iodata()
  def encode_gui_notifications(model), do: encode_gui_notifications(model, :gui_notifications, [])

  @spec encode_gui_notifications(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_notifications(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:version | path], value, 255); <<value::8>> end).(Map.fetch!(model, :version)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:notifications | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_notification_card(value, command, [index | [:notifications | path]]) end)] end).(Map.fetch!(model, :notifications)),
    ]
  end

  @spec encode_gui_extension_overlay(map()) :: iodata()
  def encode_gui_extension_overlay(model), do: encode_gui_extension_overlay(model, :gui_extension_overlay, [])

  @spec encode_gui_extension_overlay(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_extension_overlay(model, command, path) do
    [
      (fn items -> count = Enum.count(items); validate_uint!(command, [:entries | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_extension_overlay_entry(value, command, [index | [:entries | path]]) end)] end).(Map.fetch!(model, :entries)),
    ]
  end

  @spec encode_gui_file_tree(map()) :: iodata()
  def encode_gui_file_tree(model), do: encode_gui_file_tree(model, :gui_file_tree, [])

  @spec encode_gui_file_tree(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_file_tree(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:visible | path], value, 255); <<value::8>> end).(Map.fetch!(model, :visible)),
      (fn value -> validate_uint!(command, [:flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :flags)),
      (fn value -> validate_uint!(command, [:status | path], value, 255); <<value::8>> end).(Map.fetch!(model, :status)),
    ]
  end

  @spec encode_asset_put(map()) :: iodata()
  def encode_asset_put(model), do: encode_asset_put(model, :asset_put, [])

  @spec encode_asset_put(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_asset_put(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:sha256 | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :sha256)),
      (fn value -> validate_uint!(command, [:total_bytes | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :total_bytes)),
      (fn value -> validate_uint!(command, [:offset | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :offset)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:media_type | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :media_type)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:data | path], byte_size(bin), 4294967295); <<byte_size(bin)::32, bin::binary>> end).(Map.fetch!(model, :data)),
    ]
  end

  @spec encode_asset_release(map()) :: iodata()
  def encode_asset_release(model), do: encode_asset_release(model, :asset_release, [])

  @spec encode_asset_release(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_asset_release(model, command, path) do
    [
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:sha256 | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :sha256)),
    ]
  end

  @spec encode_gui_inline_object_assets(map()) :: iodata()
  def encode_gui_inline_object_assets(model), do: encode_gui_inline_object_assets(model, :gui_inline_object_assets, [])

  @spec encode_gui_inline_object_assets(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_inline_object_assets(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:window_id | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :window_id)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:entries | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_inline_object_asset(value, command, [index | [:entries | path]]) end)] end).(Map.fetch!(model, :entries)),
    ]
  end

  @spec encode_gui_inline_object_preview(map()) :: iodata()
  def encode_gui_inline_object_preview(model), do: encode_gui_inline_object_preview(model, :gui_inline_object_preview, [])

  @spec encode_gui_inline_object_preview(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_inline_object_preview(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:window_id | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :window_id)),
      (fn value -> validate_uint!(command, [:object_id | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :object_id)),
    ]
  end

  @spec encode_gui_message_images(map()) :: iodata()
  def encode_gui_message_images(model), do: encode_gui_message_images(model, :gui_message_images, [])

  @spec encode_gui_message_images(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_message_images(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:surface | path], value, 255); <<value::8>> end).(Map.fetch!(model, :surface)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:entries | path], count, 4294967295); [<<count::32>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_message_image_entry(value, command, [index | [:entries | path]]) end)] end).(Map.fetch!(model, :entries)),
    ]
  end

  @spec encode_gui_sidebar_layout_context(map()) :: iodata()
  def encode_gui_sidebar_layout_context(model), do: encode_gui_sidebar_layout_context(model, :gui_sidebar_layout_context, [])

  @spec encode_gui_sidebar_layout_context(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_sidebar_layout_context(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:window_token | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :window_token)),
      (fn value -> validate_uint!(command, [:layout_epoch | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :layout_epoch)),
    ]
  end

  @spec encode_gui_header_bar(map()) :: iodata()
  def encode_gui_header_bar(model), do: encode_gui_header_bar(model, :gui_header_bar, [])

  @spec encode_gui_header_bar(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_header_bar(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:offer | path], value, 18446744073709551615); <<value::64>> end).(Map.fetch!(model, :offer)),
      (fn value -> validate_uint!(command, [:hide_interactive_controls | path], value, 255); <<value::8>> end).(Map.fetch!(model, :hide_interactive_controls)),
      (fn value -> validate_uint!(command, [:project_kind | path], value, 255); <<value::8>> end).(encode_header_bar_project_kind(Map.fetch!(model, :project_kind))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:project_label | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :project_label)),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:agent_items | path], count, 255); [<<count::8>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_header_bar_agent_item(value, command, [index | [:agent_items | path]]) end)] end).(Map.fetch!(model, :agent_items)),
      (fn value -> validate_uint!(command, [:connected_count | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :connected_count)),
      (fn value -> validate_uint!(command, [:degraded_severity | path], value, 255); <<value::8>> end).(encode_header_bar_nodes_severity(Map.fetch!(model, :degraded_severity))),
      (fn value -> validate_uint!(command, [:has_configured_hosts | path], value, 255); <<value::8>> end).(Map.fetch!(model, :has_configured_hosts)),
      (fn value -> validate_uint!(command, [:pane_toggle_flags | path], value, 255); <<value::8>> end).(Map.fetch!(model, :pane_toggle_flags)),
    ]
  end

  @spec encode_gui_subagent_peek_details(map()) :: iodata()
  def encode_gui_subagent_peek_details(model), do: encode_gui_subagent_peek_details(model, :gui_subagent_peek_details, [])

  @spec encode_gui_subagent_peek_details(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_gui_subagent_peek_details(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:window_id | path], value, 65535); <<value::16>> end).(Map.fetch!(model, :window_id)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:token | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :token)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:assignment | path], byte_size(bin), 4294967295); <<byte_size(bin)::32, bin::binary>> end).(Map.fetch!(model, :assignment)),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:model | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :model)),
      (fn value -> validate_uint!(command, [:model_source | path], value, 255); <<value::8>> end).(encode_subagent_setting_source(Map.fetch!(model, :model_source))),
      (fn value -> bin = :erlang.iolist_to_binary([value]); validate_uint!(command, [:thinking_level | path], byte_size(bin), 65535); <<byte_size(bin)::16, bin::binary>> end).(Map.fetch!(model, :thinking_level)),
      (fn value -> validate_uint!(command, [:thinking_source | path], value, 255); <<value::8>> end).(encode_subagent_setting_source(Map.fetch!(model, :thinking_source))),
      (fn items -> count = Enum.count(items); validate_uint!(command, [:brief_blocks | path], count, 65535); [<<count::16>> | Enum.map(Stream.with_index(items), fn {value, index} -> encode_brief_markdown_block(value, command, [index | [:brief_blocks | path]]) end)] end).(Map.fetch!(model, :brief_blocks)),
    ]
  end

  @spec encode_reset_probe(map()) :: iodata()
  def encode_reset_probe(model), do: encode_reset_probe(model, :reset_probe, [])

  @spec encode_reset_probe(map(), atom(), [atom() | non_neg_integer()]) :: iodata()
  defp encode_reset_probe(model, command, path) do
    [
      (fn value -> validate_uint!(command, [:epoch | path], value, 4294967295); <<value::32>> end).(Map.fetch!(model, :epoch)),
    ]
  end

  @spec validate_uint!(atom(), [atom() | non_neg_integer()], term(), non_neg_integer()) :: :ok
  defp validate_uint!(_command, _path, value, max)
       when is_integer(value) and value >= 0 and value <= max,
       do: :ok

  defp validate_uint!(command, reverse_path, value, max) do
    field_path = Enum.reverse(reverse_path)
    raise EncodingError,
      command: command,
      field: Enum.find(reverse_path, &is_atom/1),
      field_path: field_path,
      actual: value,
      min: 0,
      max: max
  end

end
