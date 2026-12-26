defmodule MingaEditor.Frontend.Protocol.GUI do
  @moduledoc """
  Binary protocol encoder/decoder for GUI chrome commands (BEAM → Swift/GTK).

  This module handles the structured data protocol for native GUI elements:
  file trees, which-key popups, completion menus,
  status bars, pickers, agent chat, and theme colors. These are separate
  from the TUI cell-grid rendering commands in `MingaEditor.Frontend.Protocol`.

  ## GUI Chrome Commands (BEAM → Frontend)

  GUI chrome opcodes start at 0x70. Newer commands use the 0x90+ length-prefixed envelope so frontends can skip unknown messages.

  | Opcode | Name            | Description                    |
  |--------|-----------------|--------------------------------|
  | 0x93   | gui_file_tree   | Semantic file tree state       |
  | 0x94   | gui_file_tree_selection | File tree selection-only update |
  | 0x72   | gui_which_key   | Which-key popup bindings       |
  | 0x73   | gui_completion  | Completion popup items         |
  | 0x74   | gui_theme       | Theme color slots              |
  | 0x76   | gui_status_bar  | Status bar data                |
  | 0x77   | gui_picker      | Fuzzy picker items + mode prefix |
  | 0x78   | gui_agent_chat  | Agent conversation view        |
  | 0x79   | gui_gutter_sep  | Gutter separator col + color   |
  | 0x7A   | gui_cursorline  | Cursorline row + bg color      |
  | 0x7B   | gui_gutter      | Structured gutter data         |
  | 0xB4   | gui_output_drawer | Messages or Warnings and retained matching rows |
  | 0xBA   | gui_install_output_drawer | Show output for one extension install |
  | 0x7D   | gui_picker_preview | Picker preview content      |
  | 0x7F   | gui_minibuffer  | Native minibuffer + candidates|
  | 0x81   | gui_hover_popup | Native hover tooltip popup    |
  | 0x82   | gui_signature_help | Signature help popup       |
  | 0x83   | gui_float_popup | Float popup window            |
  | 0x84   | gui_split_separators | Split pane separator lines |
  | 0x85   | gui_git_status       | Git status panel data      |
  | 0x97   | gui_config_state    | Settings panel state       |
  | 0xAD   | gui_menu_bar        | Leader menu bar mirror     |
  | 0x9E   | gui_search_state    | Search toolbar state       |
  | 0x9F   | gui_sidebars        | Semantic sidebar metadata  |
  | 0xA3   | gui_extension_runtime | Generic extension-owned frontend runtime envelope |

  ## GUI Actions (Frontend → BEAM)

  | Sub-opcode | Name                 |
  |------------|----------------------|
  | 0x03       | file_tree_click      |
  | 0x04       | file_tree_toggle     |
  | 0x05       | completion_select    |
  | 0x07       | toggle_panel         |
  | 0x0C       | open_file            |
  | 0x0D       | file_tree_new_file   |
  | 0x0E       | file_tree_new_folder |
  | 0x2D       | file_tree_edit_confirm |
  | 0x2E       | file_tree_edit_cancel  |
  | 0x2F       | scroll_to_line         |
  | 0x30       | file_tree_delete       |
  | 0x0F       | file_tree_collapse_all |
  | 0x10       | file_tree_refresh    |
  | 0x15       | agent_tool_toggle    |
  | 0x16       | execute_command      |
  | 0x17       | minibuffer_select    |
  | 0x18       | git_stage_file       |
  | 0x19       | git_unstage_file     |
  | 0x1A       | git_discard_file     |
  | 0x1B       | git_stage_all        |
  | 0x1C       | git_unstage_all      |
  | 0x1D       | git_commit           |
  | 0x1E       | git_open_file        |
  | 0x3D       | file_tree_open_in_split |
  | 0x3F       | hover_open_action       |
  | 0x40       | file_tree_drop          |
  | 0x41       | fold_toggle_at_line     |
  | 0x42       | git_open_diff           |
  | 0x43       | config_update           |
  | 0x44       | config_query            |
  | 0x47       | power_thermal_state     |
  | 0x4D       | observatory_inspect     |
  | 0x4E       | font_size_adjust        |
  | 0x4F       | timeline_navigate       |
  | 0x50       | extension_panel_action  |
  | 0x51       | search_query            |
  | 0x52       | search_next             |
  | 0x53       | search_prev             |
  | 0x54       | search_replace          |
  | 0x55       | search_replace_all      |
  | 0x56       | search_dismiss          |
  | 0x58       | extension_action        |
  | 0x34       | system_will_sleep       |
  | 0x35       | system_did_wake         |
  | 0x5A       | system_will_unmount     |
  | 0x5C       | chat_scrolled_away_from_bottom |
  | 0x5D       | chat_returned_to_bottom |
  | 0x5F       | picker_query_changed    |
  | 0x60       | picker_item_activate    |
  | 0x62       | search_focus            |
  | 0x63       | file_dialog_result      |
  | 0x64       | focus_window            |
  | 0x70       | picker_fit              |
  | 0x71       | tasks_drawer_action     |
  | 0x72       | agent_notification_open |
  | 0x76       | agent_queue_action      |
  | 0x7E       | hover_focus             |
  | 0x88       | chat_visible_anchor     |

  """

  import Bitwise

  alias Minga.Config.Options
  alias Minga.Keymap.Active, as: KeymapActive
  alias Minga.Keymap.Bindings
  alias MingaAgent.ToolApproval.Target, as: ApprovalTarget
  alias MingaEditor.FileTree.DropIntent
  alias MingaEditor.Target

  alias Minga.Protocol.Opcodes

  @op_clipboard_write Opcodes.clipboard_write()
  @op_gui_extension_runtime Opcodes.gui_extension_runtime()

  @gui_action_empty_state_activate Opcodes.gui_action_empty_state_activate()
  @gui_action_empty_state_composer_focus Opcodes.gui_action_empty_state_composer_focus()
  @gui_action_empty_state_composer_change Opcodes.gui_action_empty_state_composer_change()
  @gui_action_empty_state_composer_submit Opcodes.gui_action_empty_state_composer_submit()
  @gui_action_empty_state_composer_insert_newline Opcodes.gui_action_empty_state_composer_insert_newline()
  @gui_action_empty_state_pick_model Opcodes.gui_action_empty_state_pick_model()
  @gui_action_empty_state_review Opcodes.gui_action_empty_state_review()
  @gui_action_new_project_modal_change Opcodes.gui_action_new_project_modal_change()
  @gui_action_new_project_modal_submit Opcodes.gui_action_new_project_modal_submit()
  @gui_action_new_project_modal_cancel Opcodes.gui_action_new_project_modal_cancel()
  @gui_action_onboarding_select_step Opcodes.gui_action_onboarding_select_step()
  @gui_action_onboarding_next Opcodes.gui_action_onboarding_next()
  @gui_action_onboarding_back Opcodes.gui_action_onboarding_back()
  @gui_action_onboarding_finish Opcodes.gui_action_onboarding_finish()
  @gui_action_onboarding_skip Opcodes.gui_action_onboarding_skip()
  @gui_action_onboarding_cancel Opcodes.gui_action_onboarding_cancel()
  @gui_action_onboarding_set_editing_model Opcodes.gui_action_onboarding_set_editing_model()
  @gui_action_onboarding_set_theme Opcodes.gui_action_onboarding_set_theme()
  @gui_action_onboarding_set_font_family Opcodes.gui_action_onboarding_set_font_family()
  @gui_action_onboarding_custom_font_focus Opcodes.gui_action_onboarding_custom_font_focus()
  @gui_action_onboarding_custom_font_change Opcodes.gui_action_onboarding_custom_font_change()
  @gui_action_onboarding_set_font_size Opcodes.gui_action_onboarding_set_font_size()
  @gui_action_onboarding_set_font_ligatures Opcodes.gui_action_onboarding_set_font_ligatures()
  @gui_action_onboarding_copy_config_preview Opcodes.gui_action_onboarding_copy_config_preview()
  @gui_action_onboarding_set_available_fonts Opcodes.gui_action_onboarding_set_available_fonts()
  @gui_action_onboarding_toggle_ai_plugin Opcodes.gui_action_onboarding_toggle_ai_plugin()
  @gui_action_onboarding_set_apple_intelligence Opcodes.gui_action_onboarding_set_apple_intelligence()
  @gui_action_onboarding_oauth_start Opcodes.gui_action_onboarding_oauth_start()
  @gui_action_onboarding_oauth_cancel Opcodes.gui_action_onboarding_oauth_cancel()
  @gui_action_onboarding_oauth_sign_out Opcodes.gui_action_onboarding_oauth_sign_out()
  @gui_action_onboarding_api_key_save Opcodes.gui_action_onboarding_api_key_save()
  @gui_action_onboarding_api_key_delete Opcodes.gui_action_onboarding_api_key_delete()
  @gui_action_onboarding_gateway_toggle Opcodes.gui_action_onboarding_gateway_toggle()
  @gui_action_onboarding_gateway_update Opcodes.gui_action_onboarding_gateway_update()
  @gui_action_onboarding_gateway_verify Opcodes.gui_action_onboarding_gateway_verify()
  @gui_action_onboarding_gateway_discard_draft Opcodes.gui_action_onboarding_gateway_discard_draft()
  @gui_action_onboarding_ai_input_focus Opcodes.gui_action_onboarding_ai_input_focus()
  @gui_action_onboarding_retry_failed Opcodes.gui_action_onboarding_retry_failed()
  @gui_action_onboarding_open_home Opcodes.gui_action_onboarding_open_home()
  @gui_action_toggle_panel Opcodes.gui_action_toggle_panel()
  @gui_action_output_drawer_action Opcodes.gui_action_output_drawer_action()
  @gui_action_open_file Opcodes.gui_action_open_file()
  @gui_action_file_tree_collapse_all Opcodes.gui_action_file_tree_collapse_all()
  @gui_action_file_tree_refresh Opcodes.gui_action_file_tree_refresh()
  @gui_action_agent_tool_toggle Opcodes.gui_action_agent_tool_toggle()
  @gui_action_agent_read_retained_output Opcodes.gui_action_agent_read_retained_output()
  @gui_action_agent_open_transcript_source Opcodes.gui_action_agent_open_transcript_source()
  @gui_action_agent_folder_recovery Opcodes.gui_action_agent_folder_recovery()
  @gui_action_agent_composer_submit Opcodes.gui_action_agent_composer_submit()
  @gui_action_agent_composer_queue Opcodes.gui_action_agent_composer_queue()
  @gui_action_agent_start_remedy Opcodes.gui_action_agent_start_remedy()
  @gui_action_tasks_drawer_action Opcodes.gui_action_tasks_drawer_action()
  @gui_action_install_output_drawer_action Opcodes.gui_action_install_output_drawer_action()
  @gui_action_surface_action Opcodes.gui_action_surface_action()
  @gui_action_surface_action_payload Opcodes.gui_action_surface_action_payload()
  @gui_action_task_review_action Opcodes.gui_action_task_review_action()
  @gui_action_agent_notification_open Opcodes.gui_action_agent_notification_open()
  @gui_action_agent_question_action Opcodes.gui_action_agent_question_action()
  @gui_action_agent_stop_turn Opcodes.gui_action_agent_stop_turn()
  @gui_action_agent_continue_turn Opcodes.gui_action_agent_continue_turn()
  @gui_action_agent_queue_action Opcodes.gui_action_agent_queue_action()
  @gui_action_subagent_peek_action Opcodes.gui_action_subagent_peek_action()
  @gui_action_act_menu_action Opcodes.gui_action_act_menu_action()
  @gui_action_review_ribbon_act Opcodes.gui_action_review_ribbon_act()
  @gui_action_act_menu_target Opcodes.gui_action_act_menu_target()
  @gui_action_execute_command Opcodes.gui_action_execute_command()
  @gui_action_git_stage_file Opcodes.gui_action_git_stage_file()
  @gui_action_git_unstage_file Opcodes.gui_action_git_unstage_file()
  @gui_action_git_discard_file Opcodes.gui_action_git_discard_file()
  @gui_action_git_stage_all Opcodes.gui_action_git_stage_all()
  @gui_action_git_unstage_all Opcodes.gui_action_git_unstage_all()
  @gui_action_git_commit Opcodes.gui_action_git_commit()
  @gui_action_git_open_file Opcodes.gui_action_git_open_file()
  @gui_action_space_leader_gesture Opcodes.gui_action_space_leader_gesture()
  @gui_action_text_commit Opcodes.gui_action_text_commit()
  @gui_action_which_key_press Opcodes.gui_action_which_key_press()
  @gui_action_which_key_back Opcodes.gui_action_which_key_back()
  @gui_action_find_pasteboard_search Opcodes.gui_action_find_pasteboard_search()
  @gui_action_file_tree_edit_confirm Opcodes.gui_action_file_tree_edit_confirm()
  @gui_action_file_tree_edit_cancel Opcodes.gui_action_file_tree_edit_cancel()
  @gui_action_scroll_to_line Opcodes.gui_action_scroll_to_line()
  @gui_action_scroll_to_visual_rank Opcodes.gui_action_scroll_to_visual_rank()
  @gui_action_system_will_sleep Opcodes.gui_action_system_will_sleep()
  @gui_action_system_did_wake Opcodes.gui_action_system_did_wake()
  @gui_action_system_will_unmount Opcodes.gui_action_system_will_unmount()
  @gui_action_power_thermal_state Opcodes.gui_action_power_thermal_state()
  @gui_action_cmd_copy Opcodes.gui_action_cmd_copy()
  @gui_action_cmd_cut Opcodes.gui_action_cmd_cut()
  @gui_action_git_push Opcodes.gui_action_git_push()
  @gui_action_git_pull Opcodes.gui_action_git_pull()
  @gui_action_git_fetch Opcodes.gui_action_git_fetch()
  @gui_action_git_commit_amend Opcodes.gui_action_git_commit_amend()
  @gui_action_git_pull_and_retry Opcodes.gui_action_git_pull_and_retry()
  @gui_action_hover_open_action Opcodes.gui_action_hover_open_action()
  @gui_action_hover_focus Opcodes.gui_action_hover_focus()
  @gui_action_file_tree_drop Opcodes.gui_action_file_tree_drop()
  @gui_action_fold_toggle_at_line Opcodes.gui_action_fold_toggle_at_line()
  @gui_action_git_open_diff Opcodes.gui_action_git_open_diff()
  @gui_action_config_update Opcodes.gui_action_config_update()
  @gui_action_config_query Opcodes.gui_action_config_query()
  @gui_action_notification_dismiss Opcodes.gui_action_notification_dismiss()
  @gui_action_notification_action Opcodes.gui_action_notification_action()
  @gui_action_observatory_inspect Opcodes.gui_action_observatory_inspect()
  @gui_action_font_size_adjust Opcodes.gui_action_font_size_adjust()
  @gui_action_extension_panel_action Opcodes.gui_action_extension_panel_action()
  @gui_action_extension_action Opcodes.gui_action_extension_action()
  @gui_action_float_popup_dismiss Opcodes.gui_action_float_popup_dismiss()
  @gui_action_chat_scrolled_away_from_bottom Opcodes.gui_action_chat_scrolled_away_from_bottom()
  @gui_action_chat_returned_to_bottom Opcodes.gui_action_chat_returned_to_bottom()
  @gui_action_chat_visible_anchor Opcodes.gui_action_chat_visible_anchor()
  @gui_action_picker_query_changed Opcodes.gui_action_picker_query_changed()
  @gui_action_picker_item_activate Opcodes.gui_action_picker_item_activate()
  @gui_action_picker_fit Opcodes.gui_action_picker_fit()
  @gui_action_focus_window Opcodes.gui_action_focus_window()
  @gui_action_search_query Opcodes.gui_action_search_query()
  @gui_action_search_next Opcodes.gui_action_search_next()
  @gui_action_search_prev Opcodes.gui_action_search_prev()
  @gui_action_search_replace Opcodes.gui_action_search_replace()
  @gui_action_search_replace_all Opcodes.gui_action_search_replace_all()
  @gui_action_search_dismiss Opcodes.gui_action_search_dismiss()
  @gui_action_search_focus Opcodes.gui_action_search_focus()
  @gui_action_file_dialog_result Opcodes.gui_action_file_dialog_result()
  @gui_action_drop_files Opcodes.gui_action_drop_files()
  @gui_action_inline_object_action Opcodes.gui_action_inline_object_action()
  @gui_action_semantic_item_activate Opcodes.gui_action_semantic_item_activate()
  @gui_action_agent_prompt_fit Opcodes.gui_action_agent_prompt_fit()
  @gui_action_agent_prompt_scroll Opcodes.gui_action_agent_prompt_scroll()
  @gui_action_agent_tool_approval Opcodes.gui_action_agent_tool_approval()
  @gui_action_pane_row_fit Opcodes.gui_action_pane_row_fit()

  @search_flag_replace_mode 0x01
  @search_flag_case_sensitive 0x02
  @search_flag_whole_word 0x04
  @search_flag_regex 0x08

  @typedoc "macOS thermal pressure level reported by the native GUI frontend."
  @type thermal_state :: :nominal | :fair | :serious | :critical | {:unknown, non_neg_integer()}

  # ── Sectioned format section IDs ──
  # Used by opcodes that encode their fields in self-describing sections.
  # Format: section_id(1) + section_len(2, big-endian) + payload(section_len)
  # Unknown sections are skipped by reading the length. See #1228.

  @value_boolean 0x01
  @value_integer 0x02
  @value_string 0x03
  @value_atom 0x04
  @value_float 0x05

  @settings_options [
    :theme,
    :font_family,
    :font_size,
    :font_weight,
    :font_ligatures,
    :tab_width,
    :line_numbers,
    :wrap,
    :cursorline,
    :cursor_blink,
    :mcp_server
  ]

  # ── Types ──

  @typedoc "An operation on one offered output drawer and its retained rows."
  @type output_action ::
          :close
          | :reset_filters
          | :latest
          | :open_query
          | :open_levels
          | :open_subsystems
          | {:visit | :select, pos_integer()}
          | {:scrolled_away, pos_integer(), pos_integer()}
          | {:viewport, pos_integer(), non_neg_integer()}
          | {:toggle_level, 0..3}
          | {:toggle_subsystem, 0..7}
          | {:query, String.t()}
          | {:resize, 10..60}

  @typedoc """
  A text position a frontend names exactly as `editor_text_event` does: the window, its presentation, and the row and UTF-16 offset in that presentation.
  """
  @type text_position :: %{
          window_id: non_neg_integer(),
          presentation_id: non_neg_integer(),
          row_index: non_neg_integer(),
          row_id: non_neg_integer(),
          utf16_offset: non_neg_integer()
        }

  @typedoc "Where files were dropped: a text position in a pane (the composer is window 65534), or the agent transcript."
  @type drop_target :: {:text, text_position()} | :transcript

  @typedoc "What to do with an inline object a frontend drew, such as a composer image marker."
  @type inline_object_action :: :open | :remove | :menu | {:move, text_position()}

  @typedoc "A semantic GUI action from the frontend."
  @type gui_action ::
          {:empty_state_activate, item_id :: String.t()}
          | {:empty_state_composer_focus, boolean()}
          | {:empty_state_composer_change, String.t()}
          | :empty_state_composer_submit
          | :empty_state_composer_insert_newline
          | :empty_state_pick_model
          | :empty_state_review
          | {:new_project_modal_change, String.t()}
          | :new_project_modal_submit
          | :new_project_modal_cancel
          | {:onboarding_select_step, String.t()}
          | :onboarding_next
          | :onboarding_back
          | :onboarding_finish
          | :onboarding_skip
          | :onboarding_cancel
          | {:onboarding_set_editing_model, :vim | :cua}
          | {:onboarding_set_theme, String.t()}
          | {:onboarding_set_font_family, String.t()}
          | {:onboarding_custom_font_focus, boolean()}
          | {:onboarding_custom_font_change, String.t()}
          | {:onboarding_set_font_size, non_neg_integer()}
          | {:onboarding_set_font_ligatures, boolean()}
          | :onboarding_copy_config_preview
          | {:onboarding_set_available_fonts, [String.t()]}
          | {:onboarding_toggle_ai_plugin, String.t(), boolean()}
          | {:onboarding_set_apple_intelligence, boolean()}
          | :onboarding_oauth_start
          | :onboarding_oauth_cancel
          | :onboarding_oauth_sign_out
          | {:onboarding_api_key_save, String.t(), String.t()}
          | {:onboarding_api_key_delete, String.t()}
          | {:onboarding_gateway_toggle, boolean()}
          | {:onboarding_gateway_update, onboarding_gateway_update()}
          | :onboarding_gateway_verify
          | :onboarding_gateway_discard_draft
          | {:onboarding_ai_input_focus, boolean()}
          | :onboarding_retry_failed
          | :onboarding_open_home
          | {:toggle_panel, panel :: non_neg_integer()}
          | {:output_drawer_action, pos_integer(), pos_integer(), output_action()}
          | {:open_file, path :: String.t()}
          | {:file_tree_edit_confirm, token :: non_neg_integer(), text :: String.t()}
          | :file_tree_edit_cancel
          | :file_tree_collapse_all
          | :file_tree_refresh
          | {:agent_tool_toggle, message_id :: non_neg_integer()}
          | {:agent_read_retained_output, MingaEditor.Agent.RetainedOutputTarget.t()}
          | {:agent_open_transcript_source, MingaEditor.Agent.TranscriptSourceTarget.t()}
          | {:agent_folder_recovery, MingaEditor.Agent.FolderRecovery.t()}
          | {:agent_composer_submit, generation :: pos_integer(), offer :: pos_integer() | nil}
          | {:agent_composer_queue, pos_integer(), pos_integer() | nil, :steering | :follow_up,
             MingaAgent.Session.queue_target()}
          | {:agent_question_action, pos_integer(), byte(), byte(), byte()}
          | {:agent_start_remedy, :retry | :set_up_provider}
          | {:tasks_drawer_action,
             {:click, row_id :: String.t(), action :: String.t()}
             | {:key, codepoint :: non_neg_integer(), modifiers :: byte()},
             {offer :: non_neg_integer(), target_visible? :: boolean()}}
          | {:install_output_drawer_action, non_neg_integer(),
             MingaEditor.Shell.Traditional.InstallOutputDrawerWorkflow.action()}
          | {:surface_action, 0..5 | 7 | 128 | 129 | 130 | 131 | 192 | 193 | 194, pos_integer(),
             binary(), non_neg_integer()}
          | {:surface_action_payload, 0..7 | 128..131 | 192 | 193 | 194, pos_integer(), binary(),
             non_neg_integer(), non_neg_integer(), binary()}
          | {:task_review_action, non_neg_integer(), pos_integer(), non_neg_integer(),
             {:press, non_neg_integer(), non_neg_integer()}
             | {:decision,
                :task_review_keep
                | :task_review_reject
                | :task_review_keep_all
                | :task_review_diff}
             | {:fit, pos_integer(), pos_integer()}}
          | {:agent_notification_open, alert :: <<_::128>>}
          | {:agent_stop_turn, {String.t(), String.t()}}
          | {:agent_continue_turn, {String.t(), String.t()}}
          | {:agent_queue_action, {non_neg_integer(), String.t()},
             Minga.RenderModel.UI.Queue.action(),
             MingaAgent.Session.QueuedInputSummary.identity() | nil,
             MingaAgent.Session.QueuedInputSummary.identity() | nil}
          | {:subagent_peek_action, MingaEditor.Agent.SubagentPeekWorkflow.click(), pos_integer(),
             binary(), binary(), {non_neg_integer(), non_neg_integer()}}
          | {:act_menu_action, pos_integer(), non_neg_integer()}
          | {:act_menu_action, pos_integer(), non_neg_integer(), boolean()}
          | {:act_menu_key, pos_integer(), non_neg_integer(), non_neg_integer(), boolean()}
          | {:act_menu_filter_text, pos_integer(), String.t()}
          | {:review_ribbon_act, pos_integer(), pos_integer(), Minga.Buffer.ReviewRibbon.head(),
             Minga.RenderModel.UI.ActMenu.anchor()}
          | {:act_menu_target,
             {:picker, non_neg_integer(), pos_integer()}
             | {:fold, pos_integer(), pos_integer(), non_neg_integer()}
             | {:file_tree, non_neg_integer(), String.t()}
             | {:approval, ApprovalTarget.t()}
             | {:task, String.t(), non_neg_integer()}}
          | {:agent_tool_approval, ApprovalTarget.t(), MingaAgent.Session.approval_decision()}
          | {:execute_command, name :: String.t()}
          | {:git_stage_file, panel_id :: pos_integer(), path :: String.t(), section :: 0..3}
          | {:git_unstage_file, panel_id :: pos_integer(), path :: String.t(), section :: 0..3}
          | {:git_discard_file, panel_id :: pos_integer(), path :: String.t(), section :: 0..3}
          | {:git_stage_all, panel_id :: pos_integer()}
          | {:git_unstage_all, panel_id :: pos_integer()}
          | {:git_commit, panel_id :: pos_integer(), message :: String.t(), amend? :: boolean()}
          | {:git_open_file, panel_id :: pos_integer(), path :: String.t(), section :: 0..3}
          | {:git_open_diff, panel_id :: pos_integer(), path :: String.t(), section :: 0..3}
          | {:space_leader_gesture, :begin | :tap | :repeat_initial | :repeat_next | :cancel}
          | {:space_leader_gesture,
             {:chord, codepoint :: non_neg_integer(), modifiers :: non_neg_integer()}}
          | {:text_commit, :ordered | {:document, pos_integer(), pos_integer()}, String.t()}
          | {:which_key_press, path :: String.t(), codepoint :: non_neg_integer(),
             modifiers :: non_neg_integer()}
          | {:which_key_back, path :: String.t()}
          | {:find_pasteboard_search, text :: String.t(), direction :: non_neg_integer()}
          | {:file_tree_drop, DropIntent.t()}
          | {:fold_toggle_at_line, window_id :: non_neg_integer(),
             generation :: non_neg_integer(), buffer_line :: non_neg_integer()}
          | {:focus_window, window_id :: non_neg_integer(), generation :: non_neg_integer()}
          | {:pane_row_fit, window_id :: non_neg_integer(), generation :: non_neg_integer(),
             rows :: pos_integer()}
          | {:scroll_to_line, window_id :: non_neg_integer(), generation :: non_neg_integer(),
             line :: non_neg_integer()}
          | {:scroll_to_visual_rank, window_id :: non_neg_integer(),
             presentation_id :: non_neg_integer(), rank :: non_neg_integer()}
          | {:hover_open_action, offer_id :: pos_integer(),
             :open | :actions | :focus | :copy | :close | {:link, pos_integer()}}
          | {:hover_focus, offer_id :: pos_integer()}
          | :system_will_sleep
          | :system_did_wake
          | {:system_will_unmount, volume_path :: String.t()}
          | {:power_thermal_state, low_power? :: boolean(), thermal_state()}
          | :cmd_copy
          | :cmd_cut
          | {:git_push, panel_id :: pos_integer()}
          | {:git_pull, panel_id :: pos_integer()}
          | {:git_fetch, panel_id :: pos_integer()}
          | {:git_pull_and_retry, non_neg_integer()}
          | {:config_update, Options.option_name(), term()}
          | :config_query
          | {:notification_dismiss, notification_id :: String.t()}
          | {:notification_action, notification_id :: String.t(), action_id :: String.t()}
          | {:observatory_inspect, pid_string :: String.t()}
          | {:font_size_adjust, direction :: :decrease | :increase | :reset}
          | {:picker_query_changed, generation :: non_neg_integer(),
             edit_seq :: non_neg_integer(), query :: String.t()}
          | {:picker_item_activate, generation :: non_neg_integer(),
             activation_id :: non_neg_integer()}
          | {:picker_fit, generation :: pos_integer(), rows :: pos_integer()}
          | Target.t()
          | {:search_query, session_id :: non_neg_integer(), edit_seq :: non_neg_integer(),
             query :: String.t(), flags :: non_neg_integer()}
          | {:search_focus, replace_mode :: boolean()}
          | :search_next
          | :search_prev
          | {:search_replace, replacement :: String.t()}
          | {:search_replace_all, replacement :: String.t()}
          | :search_dismiss
          | {:extension_panel_action, ext_name :: String.t(), action_name :: String.t(),
             context :: map()}
          | {:extension_action, extension_id :: String.t(), action :: String.t(),
             payload :: binary()}
          | :float_popup_dismiss
          | :chat_scrolled_away_from_bottom
          | :chat_returned_to_bottom
          | {:chat_visible_anchor, epoch :: non_neg_integer(), entry_id :: non_neg_integer(),
             block_index :: integer()}
          | {:agent_prompt_fit, pos_integer(), pos_integer(), pos_integer(), pos_integer()}
          | {:agent_prompt_fit, pos_integer(), pos_integer(), pos_integer(), pos_integer(),
             Minga.Core.WidthOracle.Proportional.t()}
          | {:agent_prompt_scroll, pos_integer(), pos_integer(), integer()}
          | {:file_dialog_result, request_id :: non_neg_integer(),
             :cancel | {:open, [String.t()]} | {:save_as, String.t()}}
          | {:drop_files, drop_id :: non_neg_integer(), drop_target(), [String.t(), ...]}
          | {:inline_object_action, object_id :: pos_integer(), inline_object_action()}

  # ═══════════════════════════════════════════════════════════════════════════
  # Encoding (BEAM → Frontend)
  # ═══════════════════════════════════════════════════════════════════════════

  @doc """
  Encodes a generic frontend-extension runtime message.

  Shared protocol owns only the envelope. The named frontend extension owns the payload schema and decoder.

  Format: opcode(1) + payload_length(4) + extension_id_len(2) + extension_id + channel_len(2) + channel + payload.
  """
  @spec encode_gui_extension_runtime(String.t(), String.t(), binary()) :: binary()
  def encode_gui_extension_runtime(extension_id, channel, payload)
      when is_binary(extension_id) and is_binary(channel) and is_binary(payload) do
    envelope =
      <<byte_size(extension_id)::16, extension_id::binary, byte_size(channel)::16,
        channel::binary, payload::binary>>

    <<@op_gui_extension_runtime, byte_size(envelope)::32, envelope::binary>>
  end

  # ── Clipboard write (forward-compatible, 0x90+) ──

  @typedoc "Clipboard target for the write opcode."
  @type clipboard_target :: :general | :find

  @doc """
  Encodes a clipboard_write command.

  Uses the forward-compatible 0x90+ format: opcode(1) + payload_length(4) + payload.
  Payload: target(1) + text_length(4) + text(text_length).

  Target: 0 = general pasteboard (Cmd+C), 1 = find pasteboard (Cmd+E).
  """
  @spec encode_clipboard_write(String.t(), clipboard_target()) :: binary()
  def encode_clipboard_write(text, target \\ :general) do
    target_byte = if target == :find, do: 1, else: 0
    text_bytes = :erlang.iolist_to_binary([text])
    text_len = byte_size(text_bytes)
    payload_len = 1 + 4 + text_len

    <<@op_clipboard_write, payload_len::32, target_byte::8, text_len::32, text_bytes::binary>>
  end

  # ── Config state (forward-compatible, 0x97) ──

  @typedoc "Theme preview swatch sent to native settings UI."
  @type theme_preview :: %{
          required(:name) => String.t(),
          required(:atom) => String.t(),
          required(:editor_bg) => non_neg_integer(),
          required(:editor_fg) => non_neg_integer(),
          required(:accent) => non_neg_integer()
        }

  @typedoc "Read-only keybinding entry sent to native settings UI."
  @type keybinding_entry :: %{
          required(:mode) => String.t(),
          required(:key) => String.t(),
          required(:command) => String.t(),
          required(:description) => String.t()
        }

  @typedoc "Settings state payload sent to native settings UI."
  @type config_state :: %{
          required(:options) => %{Options.option_name() => term()},
          required(:theme_previews) => [theme_preview()],
          required(:keybindings) => [keybinding_entry()]
        }

  @doc """
  Builds settings from the supplied option and keymap owners.

  If the keymap owner is unavailable, compatibility fallback uses default bindings
  and the global registered scope declarations. It does not preserve a fixed scope
  authority after that authority's owner has become unavailable.
  """
  @spec config_state(Options.server(), Minga.Keymap.server()) :: config_state()
  def config_state(
        options_server \\ Options.default_server(),
        keymap_server \\ Minga.Keymap.default_server()
      ) do
    options =
      @settings_options
      |> Enum.map(fn name -> {name, Options.get(options_server, name)} end)
      |> Map.new()

    %{
      options: options,
      theme_previews: theme_previews(),
      keybindings: keybinding_entries(keymap_server)
    }
  end

  @spec settings_option?(atom()) :: boolean()
  def settings_option?(name), do: name in @settings_options

  @spec theme_previews() :: [theme_preview()]
  defp theme_previews do
    MingaEditor.UI.Theme.available()
    |> Enum.map(&theme_preview/1)
    |> Enum.reject(&is_nil/1)
  end

  @spec theme_preview(atom()) :: theme_preview() | nil
  defp theme_preview(name) do
    case MingaEditor.UI.Theme.get(name) do
      {:ok, theme} ->
        %{
          name: humanize_theme_name(name),
          atom: Atom.to_string(name),
          editor_bg: theme.editor.bg,
          editor_fg: theme.editor.fg,
          accent: theme_accent(theme)
        }

      :error ->
        nil
    end
  end

  @spec humanize_theme_name(atom()) :: String.t()
  defp humanize_theme_name(name) do
    name
    |> Atom.to_string()
    |> String.replace("_", " ")
    |> String.split(" ")
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  @spec theme_accent(MingaEditor.UI.Theme.t()) :: non_neg_integer()
  defp theme_accent(%{modeline: %{filetype_fg: accent}}), do: accent

  @spec keybinding_entries(Minga.Keymap.server()) :: [keybinding_entry()]
  defp keybinding_entries(keymap_server) do
    [
      normal_keybinding_entries(keymap_server),
      leader_keybinding_entries(keymap_server),
      mode_keybinding_entries(keymap_server),
      scope_keybinding_entries(keymap_server)
    ]
    |> List.flatten()
    |> Enum.uniq_by(fn %{mode: mode, key: key, command: command} -> {mode, key, command} end)
    |> Enum.sort_by(fn %{mode: mode, key: key} -> {mode, key} end)
  end

  @spec normal_keybinding_entries(Minga.Keymap.server()) :: [keybinding_entry()]
  defp normal_keybinding_entries(keymap_server) do
    keymap_server
    |> safe_normal_bindings()
    |> Enum.map(fn {key, {command, description}} ->
      keybinding_entry("normal", [key], command, description)
    end)
  end

  @spec leader_keybinding_entries(Minga.Keymap.server()) :: [keybinding_entry()]
  defp leader_keybinding_entries(keymap_server) do
    keymap_server
    |> safe_leader_trie()
    |> trie_keybinding_entries("normal", [Minga.Keymap.Defaults.leader_key()])
  end

  @spec mode_keybinding_entries(Minga.Keymap.server()) :: [keybinding_entry()]
  defp mode_keybinding_entries(keymap_server) do
    [:insert, :visual, :operator_pending, :command]
    |> Enum.flat_map(fn mode ->
      keymap_server
      |> safe_mode_trie(mode)
      |> trie_keybinding_entries(Atom.to_string(mode), [])
    end)
  end

  @spec scope_keybinding_entries(Minga.Keymap.server()) :: [keybinding_entry()]
  defp scope_keybinding_entries(keymap_server) do
    keymap_server
    |> safe_scope_declarations()
    |> Enum.flat_map(fn {scope, module} ->
      scope_keybinding_entries(keymap_server, scope, module)
    end)
  end

  @spec scope_keybinding_entries(Minga.Keymap.server(), Minga.Keymap.Scope.scope_name(), module()) ::
          [keybinding_entry()]
  defp scope_keybinding_entries(keymap_server, scope, mod) do
    Enum.flat_map([:normal, :insert, :input_normal, :cua], fn vim_state ->
      scope_vim_keybinding_entries(keymap_server, scope, mod, vim_state)
    end)
  end

  @spec scope_vim_keybinding_entries(
          Minga.Keymap.server(),
          Minga.Keymap.Scope.scope_name(),
          module(),
          atom()
        ) :: [keybinding_entry()]
  defp scope_vim_keybinding_entries(keymap_server, scope, mod, vim_state) do
    mode = "#{scope}/#{vim_state}"

    [
      mod.keymap(vim_state, []),
      mod.shared_keymap(),
      safe_scope_trie(keymap_server, scope, vim_state)
    ]
    |> Enum.flat_map(&trie_keybinding_entries(&1, mode, []))
  end

  # Compatibility for an unavailable keymap owner uses global/default declarations.
  # It cannot preserve a fixed authority whose owner no longer exists.
  @spec safe_scope_declarations(Minga.Keymap.server()) ::
          %{Minga.Keymap.Scope.scope_name() => module()}
  defp safe_scope_declarations(keymap_server) do
    KeymapActive.scope_declarations(keymap_server)
  rescue
    ArgumentError -> Minga.Keymap.Scope.registered_declarations()
  catch
    :exit, _ -> Minga.Keymap.Scope.registered_declarations()
  end

  @spec safe_normal_bindings(Minga.Keymap.server()) :: %{Bindings.key() => {atom(), String.t()}}
  defp safe_normal_bindings(keymap_server) do
    KeymapActive.normal_bindings(keymap_server)
  rescue
    ArgumentError -> Minga.Keymap.Defaults.normal_bindings()
  catch
    :exit, _ -> Minga.Keymap.Defaults.normal_bindings()
  end

  @spec safe_leader_trie(Minga.Keymap.server()) :: Bindings.node_t()
  defp safe_leader_trie(keymap_server) do
    KeymapActive.leader_trie(keymap_server)
  rescue
    ArgumentError -> Minga.Keymap.Defaults.leader_trie()
  catch
    :exit, _ -> Minga.Keymap.Defaults.leader_trie()
  end

  @spec safe_mode_trie(Minga.Keymap.server(), atom()) :: Bindings.node_t()
  defp safe_mode_trie(keymap_server, mode) do
    KeymapActive.mode_trie(keymap_server, mode)
  rescue
    ArgumentError -> Bindings.new()
  catch
    :exit, _ -> Bindings.new()
  end

  @spec safe_scope_trie(Minga.Keymap.server(), Minga.Keymap.Scope.scope_name(), atom()) ::
          Bindings.node_t()
  defp safe_scope_trie(keymap_server, scope, vim_state) do
    KeymapActive.scope_trie(keymap_server, scope, vim_state)
  rescue
    ArgumentError -> Bindings.new()
  catch
    :exit, _ -> Bindings.new()
  end

  @spec trie_keybinding_entries(Bindings.node_t(), String.t(), [Bindings.key()]) ::
          [keybinding_entry()]
  defp trie_keybinding_entries(%Bindings.Node{} = node, mode, prefix) do
    node.children
    |> Enum.flat_map(fn {key, child} ->
      sequence = Enum.concat(prefix, [key])
      child_entries = trie_keybinding_entries(child, mode, sequence)

      case child.command do
        nil ->
          child_entries

        command ->
          [keybinding_entry(mode, sequence, command, child.description || "") | child_entries]
      end
    end)
  end

  @spec keybinding_entry(String.t(), [Bindings.key()], atom() | tuple(), String.t()) ::
          keybinding_entry()
  defp keybinding_entry(mode, sequence, command, description) do
    %{
      mode: mode,
      key: format_key_sequence(sequence),
      command: command_to_string(command),
      description: description
    }
  end

  @spec format_key_sequence([Bindings.key()]) :: String.t()
  defp format_key_sequence(sequence) do
    Enum.map_join(sequence, " ", &Bindings.format_key/1)
  end

  @spec command_to_string(atom() | tuple()) :: String.t()
  defp command_to_string(command) when is_atom(command), do: Atom.to_string(command)
  defp command_to_string(command), do: inspect(command)

  # ── Completion ──
  #
  # The gui_completion parity oracle (encode_gui_completion/encode_completion_kind)
  # was removed once the production CompletionEncoder migrated to the
  # schema-generated codec (#2225): the cross-language golden tests now prove
  # byte-exactness, which is the only role this oracle served.

  # ── Picker ──
  #
  # The gui_picker and gui_picker_preview parity oracles (encode_gui_picker/6,
  # encode_gui_picker_preview/1, and their private section/flag/load-status
  # helpers) were removed once the production PickerEncoder migrated to the
  # schema-generated codec (#2225): the cross-language golden tests now prove
  # byte-exactness, which is the only role these oracles served.

  # ═══════════════════════════════════════════════════════════════════════════
  # Decoding (Frontend → BEAM)
  # ═══════════════════════════════════════════════════════════════════════════

  @doc "Unpacks a search flags byte into a keyword list of booleans."
  @spec decode_search_flags(non_neg_integer()) :: [
          replace_mode: boolean(),
          case_sensitive: boolean(),
          whole_word: boolean(),
          regex: boolean()
        ]
  def decode_search_flags(flags) when is_integer(flags) do
    [
      replace_mode: (flags &&& @search_flag_replace_mode) != 0,
      case_sensitive: (flags &&& @search_flag_case_sensitive) != 0,
      whole_word: (flags &&& @search_flag_whole_word) != 0,
      regex: (flags &&& @search_flag_regex) != 0
    ]
  end

  @doc """
  Decodes a GUI action sub-opcode and its payload into a `gui_action()` tuple.

  Called from `Protocol.decode_event/1` when the outer opcode is `0x07` (gui_action).
  """
  @type onboarding_gateway_update ::
          {:set_name, String.t()}
          | {:set_base_url, String.t()}
          | {:set_token, String.t()}
          | {:toggle_model, String.t(), boolean()}
          | {:upsert_manual_model, String.t(), boolean(), non_neg_integer(), non_neg_integer()}
          | {:remove_manual_model, String.t()}

  @spec decode_gui_action(non_neg_integer(), binary()) :: {:ok, gui_action()} | :error
  def decode_gui_action(
        @gui_action_agent_prompt_fit,
        <<65_534::16, generation::64, columns::16, max_rows::16>>
      )
      when generation > 0 and columns > 0 and max_rows > 0,
      do: {:ok, {:agent_prompt_fit, 65_534, generation, columns, max_rows}}

  def decode_gui_action(
        @gui_action_agent_prompt_fit,
        <<65_534::16, generation::64, columns::16, max_rows::16, 1::8, width_dpt::16,
          fallback_narrow_dpt::16, fallback_wide_dpt::16, ascii_advances::binary-size(190)>>
      )
      when generation > 0 and columns > 0 and max_rows > 0 do
    case Minga.Core.WidthOracle.Proportional.from_wire(
           width_dpt,
           fallback_narrow_dpt,
           fallback_wide_dpt,
           ascii_advances
         ) do
      {:ok, metrics} ->
        {:ok, {:agent_prompt_fit, 65_534, generation, columns, max_rows, metrics}}

      :error ->
        :error
    end
  end

  def decode_gui_action(
        @gui_action_agent_prompt_scroll,
        <<65_534::16, generation::64, delta_rows::signed-32>>
      )
      when generation > 0,
      do: {:ok, {:agent_prompt_scroll, 65_534, generation, delta_rows}}

  def decode_gui_action(@gui_action_empty_state_activate, <<len::8, id::binary-size(len)>>),
    do: {:ok, {:empty_state_activate, id}}

  def decode_gui_action(@gui_action_empty_state_composer_focus, <<focused::8>>),
    do: {:ok, {:empty_state_composer_focus, focused != 0}}

  def decode_gui_action(
        @gui_action_empty_state_composer_change,
        <<len::16, text::binary-size(len)>>
      ),
      do: {:ok, {:empty_state_composer_change, text}}

  def decode_gui_action(@gui_action_empty_state_composer_submit, <<>>),
    do: {:ok, :empty_state_composer_submit}

  def decode_gui_action(@gui_action_empty_state_composer_insert_newline, <<>>),
    do: {:ok, :empty_state_composer_insert_newline}

  def decode_gui_action(@gui_action_empty_state_pick_model, <<>>),
    do: {:ok, :empty_state_pick_model}

  def decode_gui_action(@gui_action_empty_state_review, <<>>),
    do: {:ok, :empty_state_review}

  def decode_gui_action(
        @gui_action_new_project_modal_change,
        <<len::16, path_text::binary-size(len)>>
      ),
      do: {:ok, {:new_project_modal_change, path_text}}

  def decode_gui_action(@gui_action_new_project_modal_submit, <<>>),
    do: {:ok, :new_project_modal_submit}

  def decode_gui_action(@gui_action_new_project_modal_cancel, <<>>),
    do: {:ok, :new_project_modal_cancel}

  def decode_gui_action(
        @gui_action_onboarding_select_step,
        <<len::8, step_id::binary-size(len)>>
      ),
      do: {:ok, {:onboarding_select_step, step_id}}

  def decode_gui_action(@gui_action_onboarding_next, <<>>), do: {:ok, :onboarding_next}
  def decode_gui_action(@gui_action_onboarding_back, <<>>), do: {:ok, :onboarding_back}
  def decode_gui_action(@gui_action_onboarding_finish, <<>>), do: {:ok, :onboarding_finish}
  def decode_gui_action(@gui_action_onboarding_skip, <<>>), do: {:ok, :onboarding_skip}
  def decode_gui_action(@gui_action_onboarding_cancel, <<>>), do: {:ok, :onboarding_cancel}

  def decode_gui_action(@gui_action_onboarding_set_editing_model, <<0::8>>),
    do: {:ok, {:onboarding_set_editing_model, :vim}}

  def decode_gui_action(@gui_action_onboarding_set_editing_model, <<1::8>>),
    do: {:ok, {:onboarding_set_editing_model, :cua}}

  def decode_gui_action(
        @gui_action_onboarding_set_theme,
        <<len::16, theme_id::binary-size(len)>>
      ),
      do: {:ok, {:onboarding_set_theme, theme_id}}

  def decode_gui_action(
        @gui_action_onboarding_set_font_family,
        <<len::16, font_family::binary-size(len)>>
      ),
      do: {:ok, {:onboarding_set_font_family, font_family}}

  def decode_gui_action(@gui_action_onboarding_custom_font_focus, <<0::8>>),
    do: {:ok, {:onboarding_custom_font_focus, false}}

  def decode_gui_action(@gui_action_onboarding_custom_font_focus, <<_nonzero::8>>),
    do: {:ok, {:onboarding_custom_font_focus, true}}

  def decode_gui_action(
        @gui_action_onboarding_custom_font_change,
        <<len::16, text::binary-size(len)>>
      ),
      do: {:ok, {:onboarding_custom_font_change, text}}

  def decode_gui_action(@gui_action_onboarding_set_font_size, <<font_size::8>>),
    do: {:ok, {:onboarding_set_font_size, font_size}}

  def decode_gui_action(@gui_action_onboarding_set_font_ligatures, <<0::8>>),
    do: {:ok, {:onboarding_set_font_ligatures, false}}

  def decode_gui_action(@gui_action_onboarding_set_font_ligatures, <<_nonzero::8>>),
    do: {:ok, {:onboarding_set_font_ligatures, true}}

  def decode_gui_action(@gui_action_onboarding_copy_config_preview, <<>>),
    do: {:ok, :onboarding_copy_config_preview}

  def decode_gui_action(
        @gui_action_onboarding_set_available_fonts,
        <<len::16, families::binary-size(len)>>
      ) do
    parsed =
      families
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    {:ok, {:onboarding_set_available_fonts, parsed}}
  end

  def decode_gui_action(
        @gui_action_onboarding_toggle_ai_plugin,
        <<len::8, plugin_id::binary-size(len), selected::8>>
      ),
      do: {:ok, {:onboarding_toggle_ai_plugin, plugin_id, selected != 0}}

  def decode_gui_action(@gui_action_onboarding_set_apple_intelligence, <<selected::8>>),
    do: {:ok, {:onboarding_set_apple_intelligence, selected != 0}}

  def decode_gui_action(@gui_action_onboarding_oauth_start, <<>>),
    do: {:ok, :onboarding_oauth_start}

  def decode_gui_action(@gui_action_onboarding_oauth_cancel, <<>>),
    do: {:ok, :onboarding_oauth_cancel}

  def decode_gui_action(@gui_action_onboarding_oauth_sign_out, <<>>),
    do: {:ok, :onboarding_oauth_sign_out}

  def decode_gui_action(
        @gui_action_onboarding_api_key_save,
        <<provider_len::8, provider_id::binary-size(provider_len), key_len::16,
          api_key::binary-size(key_len)>>
      ),
      do: {:ok, {:onboarding_api_key_save, provider_id, api_key}}

  def decode_gui_action(
        @gui_action_onboarding_api_key_delete,
        <<len::8, provider_id::binary-size(len)>>
      ),
      do: {:ok, {:onboarding_api_key_delete, provider_id}}

  def decode_gui_action(@gui_action_onboarding_gateway_toggle, <<expanded::8>>),
    do: {:ok, {:onboarding_gateway_toggle, expanded != 0}}

  def decode_gui_action(
        @gui_action_onboarding_gateway_update,
        <<0::8, len::16, name::binary-size(len)>>
      ),
      do: {:ok, {:onboarding_gateway_update, {:set_name, name}}}

  def decode_gui_action(
        @gui_action_onboarding_gateway_update,
        <<1::8, len::16, base_url::binary-size(len)>>
      ),
      do: {:ok, {:onboarding_gateway_update, {:set_base_url, base_url}}}

  def decode_gui_action(
        @gui_action_onboarding_gateway_update,
        <<2::8, len::16, token::binary-size(len)>>
      ),
      do: {:ok, {:onboarding_gateway_update, {:set_token, token}}}

  def decode_gui_action(
        @gui_action_onboarding_gateway_update,
        <<3::8, len::16, model_id::binary-size(len), selected::8>>
      ),
      do: {:ok, {:onboarding_gateway_update, {:toggle_model, model_id, selected != 0}}}

  def decode_gui_action(
        @gui_action_onboarding_gateway_update,
        <<4::8, len::16, model_id::binary-size(len), tools::8, ctx::32, max_out::32>>
      ),
      do:
        {:ok,
         {:onboarding_gateway_update, {:upsert_manual_model, model_id, tools != 0, ctx, max_out}}}

  def decode_gui_action(
        @gui_action_onboarding_gateway_update,
        <<5::8, len::16, model_id::binary-size(len)>>
      ),
      do: {:ok, {:onboarding_gateway_update, {:remove_manual_model, model_id}}}

  def decode_gui_action(@gui_action_onboarding_gateway_verify, <<>>),
    do: {:ok, :onboarding_gateway_verify}

  def decode_gui_action(@gui_action_onboarding_gateway_discard_draft, <<>>),
    do: {:ok, :onboarding_gateway_discard_draft}

  def decode_gui_action(@gui_action_onboarding_ai_input_focus, <<focused::8>>),
    do: {:ok, {:onboarding_ai_input_focus, focused != 0}}

  def decode_gui_action(@gui_action_onboarding_retry_failed, <<>>),
    do: {:ok, :onboarding_retry_failed}

  def decode_gui_action(@gui_action_onboarding_open_home, <<>>),
    do: {:ok, :onboarding_open_home}

  def decode_gui_action(@gui_action_hover_open_action, <<offer::64, 0::16>>) when offer > 0,
    do: {:ok, {:hover_open_action, offer, :open}}

  def decode_gui_action(@gui_action_hover_open_action, <<offer::64, 1::16>>) when offer > 0,
    do: {:ok, {:hover_open_action, offer, :actions}}

  def decode_gui_action(@gui_action_hover_open_action, <<offer::64, 65_533::16>>) when offer > 0,
    do: {:ok, {:hover_open_action, offer, :focus}}

  def decode_gui_action(@gui_action_hover_open_action, <<offer::64, 65_534::16>>) when offer > 0,
    do: {:ok, {:hover_open_action, offer, :copy}}

  def decode_gui_action(@gui_action_hover_open_action, <<offer::64, 65_535::16>>) when offer > 0,
    do: {:ok, {:hover_open_action, offer, :close}}

  def decode_gui_action(@gui_action_hover_open_action, <<offer::64, id::16>>) when offer > 0,
    do: {:ok, {:hover_open_action, offer, {:link, id}}}

  def decode_gui_action(@gui_action_hover_focus, <<offer::64>>) when offer > 0,
    do: {:ok, {:hover_focus, offer}}

  def decode_gui_action(@gui_action_toggle_panel, <<panel::8>>),
    do: {:ok, {:toggle_panel, panel}}

  def decode_gui_action(
        @gui_action_output_drawer_action,
        <<offer::64, stream::32, payload::binary>>
      )
      when offer > 0 and stream > 0 do
    with {:ok, action} <- decode_output_action(payload) do
      {:ok, {:output_drawer_action, offer, stream, action}}
    end
  end

  def decode_gui_action(@gui_action_open_file, <<path_len::16, path::binary-size(path_len)>>),
    do: {:ok, {:open_file, path}}

  def decode_gui_action(
        @gui_action_file_tree_edit_confirm,
        <<token::32, text_len::16, text::binary-size(text_len)>>
      ),
      do: {:ok, {:file_tree_edit_confirm, token, text}}

  def decode_gui_action(@gui_action_file_tree_edit_cancel, <<>>),
    do: {:ok, :file_tree_edit_cancel}

  def decode_gui_action(@gui_action_file_tree_collapse_all, <<>>),
    do: {:ok, :file_tree_collapse_all}

  def decode_gui_action(@gui_action_file_tree_refresh, <<>>), do: {:ok, :file_tree_refresh}

  def decode_gui_action(@gui_action_agent_tool_toggle, <<message_id::32>>),
    do: {:ok, {:agent_tool_toggle, message_id}}

  def decode_gui_action(@gui_action_agent_composer_submit, <<generation::64, offer::64>>)
      when generation > 0,
      do: {:ok, {:agent_composer_submit, generation, if(offer == 0, do: nil, else: offer)}}

  def decode_gui_action(
        @gui_action_agent_composer_queue,
        <<generation::64, offer::64, kind::8, session_length::16,
          session_id::binary-size(session_length), request_length::16,
          request_id::binary-size(request_length), sequence::64>>
      )
      when generation > 0 and kind in [0, 1] and session_length > 0 and request_length > 0 and
             sequence > 0 do
    {:ok,
     {:agent_composer_queue, generation, if(offer == 0, do: nil, else: offer),
      if(kind == 0, do: :steering, else: :follow_up), {session_id, request_id, sequence}}}
  end

  def decode_gui_action(@gui_action_agent_question_action, <<offer::64, step, action, index>>)
      when offer > 0 and step <= 4 and action <= 8 and index <= 8,
      do: {:ok, {:agent_question_action, offer, step, action, index}}

  def decode_gui_action(
        @gui_action_tasks_drawer_action,
        <<flags, offer::64, id_length::8, row_id::binary-size(id_length), action_length::8,
          action::binary-size(action_length)>>
      )
      when flags in [0, 2] and action_length > 0,
      do: {:ok, {:tasks_drawer_action, {:click, row_id, action}, {offer, flags == 2}}}

  def decode_gui_action(
        @gui_action_tasks_drawer_action,
        <<flags, offer::64, codepoint::32, modifiers::8>>
      )
      when flags in [1, 3],
      do: {:ok, {:tasks_drawer_action, {:key, codepoint, modifiers}, {offer, flags == 3}}}

  # A close or a retry carries no line, and a select names a line by its id; any other shape is malformed. A close is
  # honoured whatever its offer, so it decodes for every offer.
  def decode_gui_action(@gui_action_install_output_drawer_action, <<offer::64, kind, 0::32>>)
      when kind in [0, 1],
      do: {:ok, {:install_output_drawer_action, offer, elem({:close, :retry}, kind)}}

  def decode_gui_action(@gui_action_install_output_drawer_action, <<offer::64, 2, line::32>>)
      when line > 0,
      do: {:ok, {:install_output_drawer_action, offer, {:select, line}}}

  def decode_gui_action(
        @gui_action_surface_action,
        <<surface_id::8, offer::64, action_len::8, action_id::binary-size(action_len),
          row_id::64>>
      )
      when surface_id in [0, 1] and offer > 0 and action_len > 0 do
    cond do
      action_id in ["close", "lsp_restart", "lsp_info", "tool_manage"] and row_id != 0 ->
        :error

      action_id == "visit" and row_id == 0 ->
        :error

      true ->
        {:ok, {:surface_action, surface_id, offer, action_id, row_id}}
    end
  end

  def decode_gui_action(
        @gui_action_surface_action,
        <<surface_id::8, offer::64, action_len::8, action_id::binary-size(action_len),
          row_id::64>>
      )
      when surface_id == 2 and offer > 0 and action_len > 0 do
    if valid_output_surface_action?(action_id, row_id) do
      {:ok, {:surface_action, surface_id, offer, action_id, row_id}}
    else
      :error
    end
  end

  def decode_gui_action(
        @gui_action_surface_action,
        <<surface_id::8, offer::64, action_len::8, action_id::binary-size(action_len),
          row_id::64>>
      )
      when surface_id == 3 and offer > 0 and action_len > 0 do
    cond do
      action_id in ["close", "retry"] and row_id != 0 ->
        :error

      action_id == "select" and row_id == 0 ->
        :error

      true ->
        {:ok, {:surface_action, surface_id, offer, action_id, row_id}}
    end
  end

  def decode_gui_action(
        @gui_action_surface_action,
        <<surface_id::8, offer::64, action_len::8, action_id::binary-size(action_len),
          row_id::64>>
      )
      when surface_id == 4 and offer > 0 and action_len > 0 do
    cond do
      action_id == "close" and row_id != 0 ->
        :error

      action_id in ["inspect", "toggle", "visit"] and row_id == 0 ->
        :error

      true ->
        {:ok, {:surface_action, surface_id, offer, action_id, row_id}}
    end
  end

  def decode_gui_action(
        @gui_action_surface_action,
        <<surface_id::8, offer::64, action_len::8, action_id::binary-size(action_len),
          row_id::64>>
      )
      when surface_id == 5 and offer > 0 and action_len > 0 do
    cond do
      action_id == "browse_files" and row_id != 0 ->
        :error

      action_id in ["visit", "review_file", "navigate"] and row_id == 0 ->
        :error

      true ->
        {:ok, {:surface_action, surface_id, offer, action_id, row_id}}
    end
  end

  def decode_gui_action(
        @gui_action_surface_action,
        <<surface_id::8, offer::64, action_len::8, action_id::binary-size(action_len),
          row_id::64>>
      )
      when surface_id == 7 and offer > 0 and action_len > 0 do
    {:ok, {:surface_action, surface_id, offer, action_id, row_id}}
  end

  def decode_gui_action(
        @gui_action_surface_action,
        <<surface_id::8, offer::64, action_len::8, action_id::binary-size(action_len),
          row_id::64>>
      )
      when surface_id in [128, 129, 130, 131] and offer > 0 and action_len > 0 do
    cond do
      action_id in ["open", "actions", "focus", "copy", "close"] and row_id != 0 ->
        :error

      action_id == "link" and row_id == 0 ->
        :error

      true ->
        {:ok, {:surface_action, surface_id, offer, action_id, row_id}}
    end
  end

  def decode_gui_action(
        @gui_action_surface_action,
        <<surface_id::8, offer::64, action_len::8, action_id::binary-size(action_len),
          row_id::64>>
      )
      when surface_id in [192, 193, 194] and offer == 1 and action_len > 0 do
    if valid_singleton_surface_action?(surface_id, action_id, row_id) do
      {:ok, {:surface_action, surface_id, offer, action_id, row_id}}
    else
      :error
    end
  end

  def decode_gui_action(
        @gui_action_surface_action_payload,
        <<surface_id::8, offer::64, action_len::8, action_id::binary-size(action_len), row_id::64,
          aux_id::64, payload_len::16, payload::binary-size(payload_len)>>
      )
      when (surface_id in 0..7 or surface_id in 128..131) and offer > 0 and action_len > 0 do
    if valid_surface_action_payload?(surface_id, action_id, row_id, aux_id, payload) do
      {:ok, {:surface_action_payload, surface_id, offer, action_id, row_id, aux_id, payload}}
    else
      :error
    end
  end

  def decode_gui_action(
        @gui_action_surface_action_payload,
        <<surface_id::8, offer::64, action_len::8, action_id::binary-size(action_len), row_id::64,
          aux_id::64, payload_len::16, payload::binary-size(payload_len)>>
      )
      when surface_id in [192, 193, 194] and offer == 1 and action_len > 0 do
    if valid_surface_action_payload?(surface_id, action_id, row_id, aux_id, payload) do
      {:ok, {:surface_action_payload, surface_id, offer, action_id, row_id, aux_id, payload}}
    else
      :error
    end
  end

  def decode_gui_action(
        @gui_action_task_review_action,
        <<window::16, generation::64, offer::64, 0, line::32, field::16>>
      )
      when generation > 0,
      do: {:ok, {:task_review_action, window, generation, offer, {:press, line, field}}}

  def decode_gui_action(
        @gui_action_task_review_action,
        <<window::16, generation::64, offer::64, kind>>
      )
      when generation > 0 and offer > 0 and kind in [1, 2, 3, 5] do
    command =
      case kind do
        1 -> :task_review_keep
        2 -> :task_review_reject
        3 -> :task_review_keep_all
        5 -> :task_review_diff
      end

    {:ok, {:task_review_action, window, generation, offer, {:decision, command}}}
  end

  def decode_gui_action(
        @gui_action_task_review_action,
        <<window::16, generation::64, 0::64, 4, columns::16, rows::16>>
      )
      when generation > 0 and columns > 0 and rows > 0,
      do: {:ok, {:task_review_action, window, generation, 0, {:fit, columns, rows}}}

  def decode_gui_action(@gui_action_agent_notification_open, <<alert::binary-size(16)>>),
    do: {:ok, {:agent_notification_open, alert}}

  def decode_gui_action(@gui_action_agent_start_remedy, <<1::8>>),
    do: {:ok, {:agent_start_remedy, :retry}}

  def decode_gui_action(@gui_action_agent_start_remedy, <<2::8>>),
    do: {:ok, {:agent_start_remedy, :set_up_provider}}

  def decode_gui_action(
        @gui_action_agent_stop_turn,
        <<session_length::16, session_id::binary-size(session_length), request_length::16,
          request_id::binary-size(request_length)>>
      )
      when session_length > 0 and request_length > 0,
      do: {:ok, {:agent_stop_turn, {session_id, request_id}}}

  def decode_gui_action(
        @gui_action_agent_continue_turn,
        <<session_length::16, session_id::binary-size(session_length), request_length::16,
          request_id::binary-size(request_length)>>
      )
      when session_length > 0 and request_length > 0,
      do: {:ok, {:agent_continue_turn, {session_id, request_id}}}

  def decode_gui_action(
        @gui_action_agent_queue_action,
        <<action, workspace::32, size::16, record::binary-size(size), id::64, revision::64,
          removed_id::64, removed_revision::64>>
      )
      when size > 0 do
    with {:ok, name, row, source} <-
           decode_queue_intent(action, {id, revision}, {removed_id, removed_revision}) do
      {:ok, {:agent_queue_action, {workspace, record}, name, row, source}}
    end
  end

  def decode_gui_action(
        @gui_action_subagent_peek_action,
        <<kind, window::16, item_id_len::16, item_id::binary-size(item_id_len), target_len::16,
          target::binary-size(target_len), row::32, column::32>>
      )
      when window > 0 do
    position = {row, column}

    case decode_peek_intent(kind, item_id, target, position) do
      :error -> :error
      action -> {:ok, {:subagent_peek_action, action, window, item_id, target, position}}
    end
  end

  def decode_gui_action(@gui_action_act_menu_action, <<offer::64, id::16>>) when offer > 0,
    do: {:ok, {:act_menu_action, offer, id}}

  def decode_gui_action(@gui_action_act_menu_action, <<offer::64, id::16, visible>>)
      when offer > 0 and visible in [0, 1],
      do: {:ok, {:act_menu_action, offer, id, visible == 1}}

  def decode_gui_action(@gui_action_act_menu_action, <<offer::64, cp::32, mods, visible>>)
      when offer > 0 and cp <= 0x10FFFF and visible in [0, 1],
      do: {:ok, {:act_menu_key, offer, cp, mods, visible == 1}}

  def decode_gui_action(
        @gui_action_act_menu_action,
        <<offer::64, 0xFF, size::32, text::binary-size(size)>>
      )
      when offer > 0 and size > 0 do
    if String.valid?(text), do: {:ok, {:act_menu_filter_text, offer, text}}, else: :error
  end

  def decode_gui_action(
        @gui_action_review_ribbon_act,
        <<window::16, revision::64, kind, unit::64, row::32, column::32, y::16, x::16>>
      )
      when window > 0 and revision > 0 and kind in [0, 1] and unit > 0 do
    type = if kind == 0, do: :text, else: :gap
    {:ok, {:review_ribbon_act, window, revision, {type, unit, {row, column}}, {y, x}}}
  end

  def decode_gui_action(@gui_action_act_menu_target, <<0, generation::32, item::32>>)
      when item > 0,
      do: {:ok, {:act_menu_target, {:picker, generation, item}}}

  def decode_gui_action(@gui_action_act_menu_target, <<1, window::16, generation::64, line::32>>)
      when window > 0 and generation > 0,
      do: {:ok, {:act_menu_target, {:fold, window, generation, line}}}

  def decode_gui_action(
        @gui_action_act_menu_target,
        <<2, generation::64, length::16, item::binary-size(length)>>
      )
      when length > 0,
      do: {:ok, {:act_menu_target, {:file_tree, generation, item}}}

  def decode_gui_action(
        @gui_action_act_menu_target,
        <<3, session_length::16, session::binary-size(session_length), request_length::16,
          request::binary-size(request_length), call_length::16, call::binary-size(call_length)>>
      )
      when session_length > 0 and request_length > 0 and call_length > 0,
      do: {:ok, {:act_menu_target, {:approval, ApprovalTarget.new(session, request, call)}}}

  def decode_gui_action(
        @gui_action_act_menu_target,
        <<4, length::16, id::binary-size(length), offer::64>>
      )
      when length > 0,
      do: {:ok, {:act_menu_target, {:task, id, offer}}}

  def decode_gui_action(
        @gui_action_agent_read_retained_output,
        <<message_id::32, offer::binary-size(16)>>
      )
      when message_id > 0,
      do:
        {:ok,
         {:agent_read_retained_output,
          MingaEditor.Agent.RetainedOutputTarget.new(offer, message_id)}}

  def decode_gui_action(
        @gui_action_agent_open_transcript_source,
        <<message_id::32, offer::binary-size(16)>>
      )
      when message_id > 0 and offer != <<0::128>>,
      do:
        {:ok,
         {:agent_open_transcript_source,
          MingaEditor.Agent.TranscriptSourceTarget.new(offer, message_id)}}

  def decode_gui_action(
        @gui_action_agent_folder_recovery,
        <<message_id::32, offer::binary-size(16)>>
      )
      when message_id > 0 and offer != <<0::128>>,
      do: {:ok, {:agent_folder_recovery, MingaEditor.Agent.FolderRecovery.new(offer, message_id)}}

  def decode_gui_action(
        @gui_action_execute_command,
        <<name_len::16, name::binary-size(name_len)>>
      ),
      do: {:ok, {:execute_command, name}}

  def decode_gui_action(
        @gui_action_git_stage_file,
        <<panel_id::64, path_len::16, path::binary-size(path_len), section::8>>
      )
      when panel_id > 0 and section in 0..3,
      do: {:ok, {:git_stage_file, panel_id, path, section}}

  def decode_gui_action(
        @gui_action_git_unstage_file,
        <<panel_id::64, path_len::16, path::binary-size(path_len), section::8>>
      )
      when panel_id > 0 and section in 0..3,
      do: {:ok, {:git_unstage_file, panel_id, path, section}}

  def decode_gui_action(
        @gui_action_git_discard_file,
        <<panel_id::64, path_len::16, path::binary-size(path_len), section::8>>
      )
      when panel_id > 0 and section in 0..3,
      do: {:ok, {:git_discard_file, panel_id, path, section}}

  def decode_gui_action(@gui_action_git_stage_all, <<panel_id::64>>) when panel_id > 0,
    do: {:ok, {:git_stage_all, panel_id}}

  def decode_gui_action(@gui_action_git_unstage_all, <<panel_id::64>>) when panel_id > 0,
    do: {:ok, {:git_unstage_all, panel_id}}

  def decode_gui_action(
        @gui_action_git_commit,
        <<panel_id::64, amend_byte::8, msg_len::16, message::binary-size(msg_len)>>
      )
      when panel_id > 0 and amend_byte in [0, 1],
      do: {:ok, {:git_commit, panel_id, message, amend_byte == 1}}

  def decode_gui_action(
        @gui_action_git_open_file,
        <<panel_id::64, path_len::16, path::binary-size(path_len), section::8>>
      )
      when panel_id > 0 and section in 0..3,
      do: {:ok, {:git_open_file, panel_id, path, section}}

  def decode_gui_action(
        @gui_action_git_open_diff,
        <<panel_id::64, path_len::16, path::binary-size(path_len), section::8>>
      )
      when panel_id > 0 and section in 0..3,
      do: {:ok, {:git_open_diff, panel_id, path, section}}

  def decode_gui_action(@gui_action_git_push, <<panel_id::64>>) when panel_id > 0,
    do: {:ok, {:git_push, panel_id}}

  def decode_gui_action(@gui_action_git_pull, <<panel_id::64>>) when panel_id > 0,
    do: {:ok, {:git_pull, panel_id}}

  def decode_gui_action(@gui_action_git_fetch, <<panel_id::64>>) when panel_id > 0,
    do: {:ok, {:git_fetch, panel_id}}

  def decode_gui_action(
        @gui_action_git_commit_amend,
        <<panel_id::64, msg_len::16, message::binary-size(msg_len)>>
      )
      when panel_id > 0,
      do: {:ok, {:git_commit, panel_id, message, true}}

  def decode_gui_action(@gui_action_space_leader_gesture, <<0>>),
    do: {:ok, {:space_leader_gesture, :begin}}

  def decode_gui_action(@gui_action_space_leader_gesture, <<1>>),
    do: {:ok, {:space_leader_gesture, :tap}}

  def decode_gui_action(@gui_action_space_leader_gesture, <<2>>),
    do: {:ok, {:space_leader_gesture, :repeat_initial}}

  def decode_gui_action(@gui_action_space_leader_gesture, <<3>>),
    do: {:ok, {:space_leader_gesture, :repeat_next}}

  def decode_gui_action(@gui_action_space_leader_gesture, <<4, codepoint::32, modifiers::8>>),
    do: {:ok, {:space_leader_gesture, {:chord, codepoint, modifiers}}}

  def decode_gui_action(@gui_action_space_leader_gesture, <<5>>),
    do: {:ok, {:space_leader_gesture, :cancel}}

  def decode_gui_action(@gui_action_text_commit, <<0, length::16, text::binary-size(length)>>) do
    if String.valid?(text), do: {:ok, {:text_commit, :ordered, text}}, else: :error
  end

  def decode_gui_action(
        @gui_action_text_commit,
        <<1, window_id::16, presentation_id::64, length::16, text::binary-size(length)>>
      )
      when window_id > 0 and presentation_id > 0 do
    if String.valid?(text),
      do: {:ok, {:text_commit, {:document, window_id, presentation_id}, text}},
      else: :error
  end

  def decode_gui_action(
        @gui_action_which_key_press,
        <<path_len::16, path::binary-size(path_len), codepoint::32, modifiers::8>>
      ),
      do: {:ok, {:which_key_press, path, codepoint, modifiers}}

  def decode_gui_action(
        @gui_action_which_key_back,
        <<path_len::16, path::binary-size(path_len)>>
      ),
      do: {:ok, {:which_key_back, path}}

  def decode_gui_action(
        @gui_action_find_pasteboard_search,
        <<direction::8, text_len::16, text::binary-size(text_len)>>
      ),
      do: {:ok, {:find_pasteboard_search, text, direction}}

  def decode_gui_action(
        @gui_action_scroll_to_line,
        <<window_id::16, generation::64, line::32>>
      ),
      do: {:ok, {:scroll_to_line, window_id, generation, line}}

  def decode_gui_action(
        @gui_action_scroll_to_visual_rank,
        <<window_id::16, presentation_id::64, rank::32>>
      ),
      do: {:ok, {:scroll_to_visual_rank, window_id, presentation_id, rank}}

  def decode_gui_action(@gui_action_file_tree_drop, payload), do: decode_file_tree_drop(payload)

  def decode_gui_action(
        @gui_action_fold_toggle_at_line,
        <<window_id::16, generation::64, buffer_line::32>>
      ),
      do: {:ok, {:fold_toggle_at_line, window_id, generation, buffer_line}}

  def decode_gui_action(@gui_action_focus_window, <<window_id::16, generation::64>>),
    do: {:ok, {:focus_window, window_id, generation}}

  def decode_gui_action(@gui_action_pane_row_fit, <<window_id::16, generation::64, rows::16>>)
      when window_id > 0 and rows > 0,
      do: {:ok, {:pane_row_fit, window_id, generation, rows}}

  def decode_gui_action(
        @gui_action_semantic_item_activate,
        <<surface::8, intent::8, generation::32, item_id_len::16,
          item_id::binary-size(item_id_len)>>
      ) do
    with {:ok, surface_name} <- decode_semantic_surface(surface),
         {:ok, intent_name} <- decode_semantic_intent(surface_name, intent) do
      {:ok,
       %Target{
         surface: surface_name,
         intent: intent_name,
         generation: generation,
         item_id: item_id
       }}
    end
  end

  def decode_gui_action(@gui_action_system_will_sleep, <<>>),
    do: {:ok, :system_will_sleep}

  def decode_gui_action(@gui_action_system_did_wake, <<>>),
    do: {:ok, :system_did_wake}

  def decode_gui_action(
        @gui_action_system_will_unmount,
        <<path_len::16, path::binary-size(path_len)>>
      ),
      do: {:ok, {:system_will_unmount, path}}

  def decode_gui_action(@gui_action_power_thermal_state, <<low_power::8, thermal_state::8>>) do
    with {:ok, low_power?} <- decode_bool_byte(low_power) do
      {:ok, {:power_thermal_state, low_power?, decode_thermal_state(thermal_state)}}
    end
  end

  def decode_gui_action(@gui_action_cmd_copy, <<>>),
    do: {:ok, :cmd_copy}

  def decode_gui_action(@gui_action_cmd_cut, <<>>),
    do: {:ok, :cmd_cut}

  def decode_gui_action(@gui_action_git_pull_and_retry, <<id::unsigned-big-64>>) when id > 0,
    do: {:ok, {:git_pull_and_retry, id}}

  def decode_gui_action(@gui_action_config_query, <<>>), do: {:ok, :config_query}

  def decode_gui_action(
        @gui_action_config_update,
        <<key_len::8, key::binary-size(key_len), value_payload::binary>>
      ) do
    with {:ok, name} <- decode_existing_option_name(key),
         true <- settings_option?(name),
         {:ok, value, <<>>} <- decode_config_value(value_payload) do
      {:ok, {:config_update, name, value}}
    else
      _ -> :error
    end
  end

  def decode_gui_action(
        @gui_action_notification_dismiss,
        <<id_len::16, id::binary-size(id_len)>>
      ) do
    {:ok, {:notification_dismiss, id}}
  end

  def decode_gui_action(
        @gui_action_notification_action,
        <<id_len::16, id::binary-size(id_len), action_len::16, action::binary-size(action_len)>>
      ) do
    {:ok, {:notification_action, id, action}}
  end

  def decode_gui_action(
        @gui_action_observatory_inspect,
        <<pid_len::16, pid_string::binary-size(pid_len)>>
      ) do
    {:ok, {:observatory_inspect, pid_string}}
  end

  def decode_gui_action(@gui_action_font_size_adjust, <<0x00>>),
    do: {:ok, {:font_size_adjust, :decrease}}

  def decode_gui_action(@gui_action_font_size_adjust, <<0x01>>),
    do: {:ok, {:font_size_adjust, :increase}}

  def decode_gui_action(@gui_action_font_size_adjust, <<0x02>>),
    do: {:ok, {:font_size_adjust, :reset}}

  def decode_gui_action(
        @gui_action_extension_panel_action,
        <<ext_len::8, ext_name::binary-size(ext_len), action_len::8,
          action_name::binary-size(action_len), context_rest::binary>>
      ) do
    context = decode_panel_action_context(context_rest)
    {:ok, {:extension_panel_action, ext_name, action_name, context}}
  end

  def decode_gui_action(
        @gui_action_picker_query_changed,
        <<generation::32, edit_seq::32, query_len::16, query::binary-size(query_len)>>
      ) do
    {:ok, {:picker_query_changed, generation, edit_seq, query}}
  end

  def decode_gui_action(
        @gui_action_picker_item_activate,
        <<generation::32, activation_id::32>>
      ),
      do: {:ok, {:picker_item_activate, generation, activation_id}}

  # The generation names the picker the frontend drew; rows is a measurement of its list, not an item position.
  def decode_gui_action(@gui_action_picker_fit, <<generation::32, rows::16>>)
      when generation > 0 and rows > 0,
      do: {:ok, {:picker_fit, generation, rows}}

  def decode_gui_action(
        @gui_action_search_query,
        <<session_id::32, edit_seq::32, query_len::16, query::binary-size(query_len), flags::8>>
      ) do
    {:ok, {:search_query, session_id, edit_seq, query, flags}}
  end

  def decode_gui_action(@gui_action_search_focus, <<replace_mode::8>>) do
    with {:ok, replace_mode?} <- decode_bool_byte(replace_mode) do
      {:ok, {:search_focus, replace_mode?}}
    end
  end

  def decode_gui_action(@gui_action_search_next, <<>>), do: {:ok, :search_next}

  def decode_gui_action(@gui_action_search_prev, <<>>), do: {:ok, :search_prev}

  def decode_gui_action(
        @gui_action_search_replace,
        <<replacement_len::16, replacement::binary-size(replacement_len)>>
      ) do
    {:ok, {:search_replace, replacement}}
  end

  def decode_gui_action(
        @gui_action_search_replace_all,
        <<replacement_len::16, replacement::binary-size(replacement_len)>>
      ) do
    {:ok, {:search_replace_all, replacement}}
  end

  def decode_gui_action(@gui_action_search_dismiss, <<>>), do: {:ok, :search_dismiss}

  def decode_gui_action(@gui_action_extension_action, payload),
    do: decode_extension_action(payload)

  def decode_gui_action(@gui_action_float_popup_dismiss, <<>>), do: {:ok, :float_popup_dismiss}

  def decode_gui_action(@gui_action_chat_scrolled_away_from_bottom, <<>>),
    do: {:ok, :chat_scrolled_away_from_bottom}

  def decode_gui_action(@gui_action_chat_returned_to_bottom, <<>>),
    do: {:ok, :chat_returned_to_bottom}

  def decode_gui_action(
        @gui_action_chat_visible_anchor,
        <<epoch::32, entry_id::32, block_index::32-signed>>
      )
      when block_index >= -1,
      do: {:ok, {:chat_visible_anchor, epoch, entry_id, block_index}}

  def decode_gui_action(
        @gui_action_file_dialog_result,
        <<request_id::32, outcome::8, path_count::16, paths::binary>>
      ) do
    decode_file_dialog_result(request_id, outcome, path_count, paths)
  end

  def decode_gui_action(
        @gui_action_drop_files,
        <<drop_id::32, target_kind::8, rest::binary>>
      ) do
    with {:ok, target, <<path_count::16, paths::binary>>} when path_count > 0 <-
           decode_drop_target(target_kind, rest),
         {:ok, decoded, <<>>} <- decode_string16_list(paths, path_count),
         {:ok, decoded} <- dropped_paths(decoded) do
      {:ok, {:drop_files, drop_id, target, decoded}}
    else
      _malformed -> :error
    end
  end

  def decode_gui_action(@gui_action_inline_object_action, <<object_id::32, 0>>)
      when object_id > 0,
      do: {:ok, {:inline_object_action, object_id, :open}}

  def decode_gui_action(@gui_action_inline_object_action, <<object_id::32, 1>>)
      when object_id > 0,
      do: {:ok, {:inline_object_action, object_id, :remove}}

  def decode_gui_action(@gui_action_inline_object_action, <<object_id::32, 2>>)
      when object_id > 0,
      do: {:ok, {:inline_object_action, object_id, :menu}}

  def decode_gui_action(@gui_action_inline_object_action, <<object_id::32, 3, position::binary>>)
      when object_id > 0 do
    case decode_text_position(position) do
      {:ok, landing, <<>>} -> {:ok, {:inline_object_action, object_id, {:move, landing}}}
      _malformed -> :error
    end
  end

  def decode_gui_action(
        @gui_action_agent_tool_approval,
        <<session_length::16, session_id::binary-size(session_length), request_length::16,
          request_id::binary-size(request_length), tool_length::16,
          tool_call_id::binary-size(tool_length), decision::8>>
      )
      when session_length > 0 and request_length > 0 and tool_length > 0 do
    with {:ok, decision} <- decode_approval_decision(decision) do
      {:ok,
       {:agent_tool_approval, ApprovalTarget.new(session_id, request_id, tool_call_id), decision}}
    end
  end

  def decode_gui_action(_, _), do: :error

  @spec decode_output_action(binary()) :: {:ok, output_action()} | :error
  defp decode_output_action(<<0>>), do: {:ok, :close}
  defp decode_output_action(<<1, id::32>>) when id > 0, do: {:ok, {:visit, id}}
  defp decode_output_action(<<2, level>>) when level in 0..3, do: {:ok, {:toggle_level, level}}

  defp decode_output_action(<<3, subsystem>>) when subsystem in 0..7,
    do: {:ok, {:toggle_subsystem, subsystem}}

  defp decode_output_action(<<4, size::16, query::binary-size(size)>>) do
    if String.valid?(query), do: {:ok, {:query, query}}, else: :error
  end

  defp decode_output_action(<<5>>), do: {:ok, :reset_filters}

  defp decode_output_action(<<6, id::32, sequence::32>>) when id > 0 and sequence > 0,
    do: {:ok, {:scrolled_away, id, sequence}}

  defp decode_output_action(<<7>>), do: {:ok, :latest}
  defp decode_output_action(<<8, percent>>) when percent in 10..60, do: {:ok, {:resize, percent}}
  defp decode_output_action(<<9, id::32>>) when id > 0, do: {:ok, {:select, id}}
  defp decode_output_action(<<10>>), do: {:ok, :open_query}
  defp decode_output_action(<<11>>), do: {:ok, :open_levels}
  defp decode_output_action(<<12>>), do: {:ok, :open_subsystems}

  defp decode_output_action(<<13, id::32, generation::32>>) when id > 0,
    do: {:ok, {:viewport, id, generation}}

  defp decode_output_action(_), do: :error

  @spec decode_peek_intent(byte(), binary(), binary(), {non_neg_integer(), non_neg_integer()}) ::
          MingaEditor.Agent.SubagentPeekWorkflow.click() | :error
  defp decode_peek_intent(0, "", target, {0, 0}) when byte_size(target) > 0, do: :started

  defp decode_peek_intent(1, displayed, target, {0, 0})
       when byte_size(displayed) > 0 and byte_size(target) > 0,
       do: :sibling

  defp decode_peek_intent(2, displayed, "", {0, 0}) when byte_size(displayed) > 0, do: :brief
  defp decode_peek_intent(3, displayed, "", _position) when byte_size(displayed) > 0, do: :compose
  defp decode_peek_intent(4, displayed, "", {0, 0}) when byte_size(displayed) > 0, do: :submit
  defp decode_peek_intent(5, displayed, "", {0, 0}) when byte_size(displayed) > 0, do: :close
  defp decode_peek_intent(6, displayed, "", {0, 0}) when byte_size(displayed) > 0, do: :inspect

  defp decode_peek_intent(7, displayed, target, {0, 0})
       when byte_size(displayed) <= 20 and byte_size(target) > 0,
       do: :started_key

  defp decode_peek_intent(8, displayed, text, {0, 0}) when displayed != "" and text != "" do
    if String.valid?(text), do: :insert_text, else: :error
  end

  defp decode_peek_intent(_, _, _, _), do: :error

  @spec decode_queue_intent(
          byte(),
          {non_neg_integer(), non_neg_integer()},
          {non_neg_integer(), non_neg_integer()}
        ) ::
          {:ok, Minga.RenderModel.UI.Queue.action(), {pos_integer(), pos_integer()} | nil,
           {pos_integer(), pos_integer()} | nil}
          | :error
  defp decode_queue_intent(0, {id, revision} = row, {0, 0}) when id > 0 and revision > 0,
    do: {:ok, :select, row, nil}

  defp decode_queue_intent(1, {id, revision} = row, {0, 0}) when id > 0 and revision > 0,
    do: {:ok, :remove, row, nil}

  defp decode_queue_intent(4, {id, revision} = row, {0, 0}) when id > 0 and revision > 0,
    do: {:ok, :edit, row, nil}

  defp decode_queue_intent(7, {id, revision} = row, {0, 0}) when id > 0 and revision > 0,
    do: {:ok, :send_now, row, nil}

  defp decode_queue_intent(action, {id, revision} = row, {removed, removed_revision} = source)
       when action in [2, 3] and id > 0 and revision > 0 and removed > 0 and removed_revision > 0,
       do: {:ok, if(action == 2, do: :paste_after, else: :paste_before), row, source}

  # With nothing waiting there is no row to place beside, so put back names only the removed message.
  defp decode_queue_intent(action, {0, 0}, {removed, removed_revision} = source)
       when action in [2, 3] and removed > 0 and removed_revision > 0,
       do: {:ok, if(action == 2, do: :paste_after, else: :paste_before), nil, source}

  defp decode_queue_intent(5, {0, 0}, {0, 0}), do: {:ok, :close, nil, nil}
  defp decode_queue_intent(6, {0, 0}, {0, 0}), do: {:ok, :composer, nil, nil}
  defp decode_queue_intent(_, _, _), do: :error

  @spec decode_approval_decision(byte()) :: {:ok, MingaAgent.Session.approval_decision()} | :error
  defp decode_approval_decision(1), do: {:ok, :approve}
  defp decode_approval_decision(2), do: {:ok, :approve_session}
  defp decode_approval_decision(3), do: {:ok, :approve_turn}
  defp decode_approval_decision(4), do: {:ok, :reject}
  defp decode_approval_decision(5), do: {:ok, :approve_rule_session}
  defp decode_approval_decision(6), do: {:ok, :approve_rule_project}
  defp decode_approval_decision(_unknown), do: :error

  @spec decode_semantic_surface(non_neg_integer()) :: {:ok, atom()} | :error
  defp decode_semantic_surface(1), do: {:ok, :completion}
  defp decode_semantic_surface(2), do: {:ok, :picker}
  defp decode_semantic_surface(3), do: {:ok, :file_tree}
  defp decode_semantic_surface(4), do: {:ok, :command_completion}
  defp decode_semantic_surface(5), do: {:ok, :timeline}
  defp decode_semantic_surface(6), do: {:ok, :review}
  defp decode_semantic_surface(7), do: {:ok, :agent_prompt_completion}
  defp decode_semantic_surface(_surface), do: :error

  @spec decode_semantic_intent(atom(), non_neg_integer()) :: {:ok, atom()} | :error
  defp decode_semantic_intent(:completion, 1), do: {:ok, :accept}
  defp decode_semantic_intent(:picker, 1), do: {:ok, :activate_item}
  defp decode_semantic_intent(:picker, 3), do: {:ok, :dismiss}
  defp decode_semantic_intent(:file_tree, 1), do: {:ok, :primary}
  defp decode_semantic_intent(:file_tree, 2), do: {:ok, :toggle}
  defp decode_semantic_intent(:file_tree, 3), do: {:ok, :open_in_split}
  defp decode_semantic_intent(:file_tree, 4), do: {:ok, :delete}
  defp decode_semantic_intent(:file_tree, 5), do: {:ok, :rename}
  defp decode_semantic_intent(:file_tree, 6), do: {:ok, :duplicate}
  defp decode_semantic_intent(:file_tree, 7), do: {:ok, :new_file}
  defp decode_semantic_intent(:file_tree, 8), do: {:ok, :new_folder}
  defp decode_semantic_intent(:command_completion, 1), do: {:ok, :accept}
  defp decode_semantic_intent(:timeline, 1), do: {:ok, :navigate}
  defp decode_semantic_intent(:timeline, 2), do: {:ok, :review_file}
  defp decode_semantic_intent(:review, 1), do: {:ok, :back_to_chat}
  defp decode_semantic_intent(:review, 2), do: {:ok, :review_file}
  defp decode_semantic_intent(:review, 3), do: {:ok, :keep_mine}
  defp decode_semantic_intent(:review, 4), do: {:ok, :use_agent_version}
  defp decode_semantic_intent(:agent_prompt_completion, 1), do: {:ok, :accept}
  defp decode_semantic_intent(_surface, _intent), do: :error

  @spec decode_file_dialog_result(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          binary()
        ) ::
          {:ok, gui_action()} | :error
  defp decode_file_dialog_result(request_id, 0, 0, <<>>),
    do: {:ok, {:file_dialog_result, request_id, :cancel}}

  defp decode_file_dialog_result(request_id, 1, path_count, paths) when path_count > 0 do
    with {:ok, decoded_paths, <<>>} <- decode_string16_list(paths, path_count) do
      {:ok, {:file_dialog_result, request_id, {:open, decoded_paths}}}
    end
  end

  defp decode_file_dialog_result(request_id, 2, 1, paths) do
    with {:ok, [path], <<>>} <- decode_string16_list(paths, 1) do
      {:ok, {:file_dialog_result, request_id, {:save_as, path}}}
    end
  end

  defp decode_file_dialog_result(_request_id, _outcome, _path_count, _paths), do: :error

  # Every dropped path is a non-empty UTF-8 string.
  @spec dropped_paths([binary()]) :: {:ok, [String.t()]} | :error
  defp dropped_paths(paths) do
    if Enum.all?(paths, &(&1 != "" and String.valid?(&1))), do: {:ok, paths}, else: :error
  end

  @spec decode_drop_target(non_neg_integer(), binary()) ::
          {:ok, drop_target(), binary()} | :error
  defp decode_drop_target(0, position) do
    case decode_text_position(position) do
      {:ok, position, rest} -> {:ok, {:text, position}, rest}
      :error -> :error
    end
  end

  defp decode_drop_target(1, rest), do: {:ok, :transcript, rest}
  defp decode_drop_target(_kind, _rest), do: :error

  @spec decode_text_position(binary()) :: {:ok, text_position(), binary()} | :error
  defp decode_text_position(
         <<window_id::16, presentation_id::64, row_index::32, row_id::64, utf16_offset::32,
           rest::binary>>
       ) do
    {:ok,
     %{
       window_id: window_id,
       presentation_id: presentation_id,
       row_index: row_index,
       row_id: row_id,
       utf16_offset: utf16_offset
     }, rest}
  end

  defp decode_text_position(_payload), do: :error

  @spec decode_extension_action(binary()) :: {:ok, gui_action()} | :error
  defp decode_extension_action(
         <<extension_len::16, extension_id::binary-size(extension_len), action_len::16,
           action::binary-size(action_len), payload::binary>>
       ) do
    {:ok, {:extension_action, extension_id, action, payload}}
  end

  defp decode_extension_action(_payload), do: :error

  @spec valid_surface_action_payload?(
          byte(),
          binary(),
          non_neg_integer(),
          non_neg_integer(),
          binary()
        ) :: boolean()
  @output_unit_actions [
    "close",
    "reset_filters",
    "follow_latest",
    "open_query",
    "open_levels",
    "open_subsystems"
  ]

  @spec valid_output_surface_action?(binary(), non_neg_integer()) :: boolean()
  defp valid_output_surface_action?(action_id, row_id) when action_id in @output_unit_actions,
    do: row_id == 0

  defp valid_output_surface_action?(action_id, row_id) when action_id in ["visit", "select"],
    do: row_id > 0

  defp valid_output_surface_action?("toggle_level", row_id), do: row_id in 0..3
  defp valid_output_surface_action?("toggle_subsystem", row_id), do: row_id in 0..7
  defp valid_output_surface_action?("resize", row_id), do: row_id in 10..60
  defp valid_output_surface_action?(_action_id, _row_id), do: true

  @home_unit_actions [
    "composer_submit",
    "composer_insert_newline",
    "pick_model",
    "review"
  ]

  @onboarding_unit_actions [
    "next",
    "back",
    "finish",
    "skip",
    "cancel",
    "copy_config_preview"
  ]

  @onboarding_bool_actions [
    "set_editing_model",
    "custom_font_focus",
    "set_font_ligatures"
  ]

  @spec valid_singleton_surface_action?(192 | 193 | 194, binary(), non_neg_integer()) :: boolean()
  defp valid_singleton_surface_action?(192, "composer_focus", row_id), do: row_id in 0..1

  defp valid_singleton_surface_action?(192, action_id, row_id)
       when action_id in @home_unit_actions,
       do: row_id == 0

  defp valid_singleton_surface_action?(193, action_id, row_id)
       when action_id in ["submit", "cancel"],
       do: row_id == 0

  defp valid_singleton_surface_action?(194, action_id, row_id)
       when action_id in @onboarding_unit_actions,
       do: row_id == 0

  defp valid_singleton_surface_action?(194, action_id, row_id)
       when action_id in @onboarding_bool_actions,
       do: row_id in 0..1

  defp valid_singleton_surface_action?(194, "set_font_size", row_id), do: row_id in 0..255
  defp valid_singleton_surface_action?(_surface_id, _action_id, _row_id), do: true

  defp valid_surface_action_payload?(2, "set_query", row_id, aux_id, _payload),
    do: row_id == 0 and aux_id == 0

  defp valid_surface_action_payload?(2, "scroll_away", row_id, aux_id, payload),
    do: row_id > 0 and aux_id in 1..0xFFFF_FFFF and payload == ""

  defp valid_surface_action_payload?(2, "observe_viewport", row_id, aux_id, payload),
    do: row_id > 0 and aux_id in 0..0xFFFF_FFFF and payload == ""

  defp valid_surface_action_payload?(192, "composer_change", row_id, aux_id, _payload),
    do: row_id == 0 and aux_id in 0..0xFFFF_FFFF

  defp valid_surface_action_payload?(193, "change", row_id, aux_id, _payload),
    do: row_id == 0 and aux_id in 0..0xFFFF_FFFF

  defp valid_surface_action_payload?(194, "select_step", row_id, aux_id, payload),
    do: row_id == 0 and aux_id == 0 and byte_size(payload) in 1..255

  defp valid_surface_action_payload?(194, "set_font_family", row_id, aux_id, _payload),
    do: row_id == 0 and aux_id in 0..0xFFFF_FFFF

  defp valid_surface_action_payload?(194, action_id, row_id, aux_id, _payload)
       when action_id in [
              "set_theme",
              "custom_font_change",
              "set_available_fonts"
            ],
       do: row_id == 0 and aux_id == 0

  defp valid_surface_action_payload?(_surface_id, _action_id, _row_id, _aux_id, _payload),
    do: true

  @spec decode_panel_action_context(binary()) :: map()
  defp decode_panel_action_context(<<0x01, index::16, _rest::binary>>), do: %{index: index}

  defp decode_panel_action_context(<<0x02, id_len::8, id::binary-size(id_len), _rest::binary>>),
    do: %{node_id: id}

  defp decode_panel_action_context(_), do: %{}

  @spec decode_bool_byte(non_neg_integer()) :: {:ok, boolean()} | :error
  defp decode_bool_byte(0), do: {:ok, false}
  defp decode_bool_byte(1), do: {:ok, true}
  defp decode_bool_byte(_), do: :error

  @spec decode_thermal_state(non_neg_integer()) :: thermal_state()
  defp decode_thermal_state(0), do: :nominal
  defp decode_thermal_state(1), do: :fair
  defp decode_thermal_state(2), do: :serious
  defp decode_thermal_state(3), do: :critical
  defp decode_thermal_state(value), do: {:unknown, value}

  @spec decode_existing_option_name(String.t()) :: {:ok, Options.option_name()} | :error
  defp decode_existing_option_name(key) do
    name = String.to_existing_atom(key)

    if name in Options.valid_names() do
      {:ok, name}
    else
      :error
    end
  rescue
    ArgumentError -> :error
  end

  @spec decode_config_value(binary()) :: {:ok, term(), binary()} | :error
  defp decode_config_value(<<@value_boolean, 0, rest::binary>>), do: {:ok, false, rest}
  defp decode_config_value(<<@value_boolean, 1, rest::binary>>), do: {:ok, true, rest}

  defp decode_config_value(<<@value_integer, value::32-signed, rest::binary>>),
    do: {:ok, value, rest}

  defp decode_config_value(<<@value_float, value::float-64, rest::binary>>),
    do: {:ok, value, rest}

  defp decode_config_value(<<@value_string, len::16, value::binary-size(len), rest::binary>>),
    do: {:ok, value, rest}

  defp decode_config_value(<<@value_atom, len::16, value::binary-size(len), rest::binary>>) do
    atom = String.to_existing_atom(value)
    {:ok, atom, rest}
  rescue
    ArgumentError -> :error
  end

  defp decode_config_value(_payload), do: :error

  @spec decode_file_tree_drop(binary()) :: {:ok, {:file_tree_drop, DropIntent.t()}} | :error
  defp decode_file_tree_drop(
         <<target_index::16, target_path_hash::32, target_kind::8, modifiers::8, rest::binary>>
       ) do
    with {:ok, target_dir?} <- decode_drop_target_kind(target_kind),
         {:ok, target_id, rest} <- decode_string16(rest),
         {:ok, target_path, rest} <- decode_string16(rest),
         <<source_count::16, sources_binary::binary>> <- rest,
         {:ok, source_paths, <<generation::32>>} <-
           decode_string16_list(sources_binary, source_count) do
      {:ok,
       {:file_tree_drop,
        DropIntent.new(
          source_paths: source_paths,
          target_index: target_index,
          target_id: target_id,
          generation: generation,
          target_path_hash: target_path_hash,
          target_path: target_path,
          target_dir?: target_dir?,
          modifiers: modifiers
        )}}
    else
      _ -> :error
    end
  end

  defp decode_file_tree_drop(_payload), do: :error

  @spec decode_drop_target_kind(non_neg_integer()) :: {:ok, boolean()} | :error
  defp decode_drop_target_kind(1), do: {:ok, true}
  defp decode_drop_target_kind(0), do: {:ok, false}
  defp decode_drop_target_kind(_kind), do: :error

  @spec decode_string16(binary()) :: {:ok, String.t(), binary()} | :error

  defp decode_string16(<<len::16, value::binary-size(len), rest::binary>>) do
    if String.valid?(value), do: {:ok, value, rest}, else: :error
  end

  defp decode_string16(_payload), do: :error

  @spec decode_string16_list(binary(), non_neg_integer()) ::
          {:ok, [String.t()], binary()} | :error
  defp decode_string16_list(rest, 0), do: {:ok, [], rest}

  defp decode_string16_list(payload, count) when count > 0 do
    with {:ok, value, rest} <- decode_string16(payload),
         {:ok, values, rest} <- decode_string16_list(rest, count - 1) do
      {:ok, [value | values], rest}
    else
      _ -> :error
    end
  end

  # ── Git status panel (0x85) ──
  #
  # The gui_git_status parity oracle (encode_gui_git_status/1, its repo-state/
  # section/status/toast encode helpers, and the encode-only git_status_data/
  # git_status_panel_data types) was removed once the production GitStatusEncoder
  # migrated to the schema-generated codec (#2225): the cross-language golden
  # tests now prove byte-exactness, which is the only role this oracle served.
  # The git_status decode path (decode_gui_action) is unrelated and remains.
  #
  # The git_toast/git_toast_action types stay: they are the canonical shape for
  # git toast data carried by the production emit context and traditional shell
  # state, not an artifact of the deleted oracle.

  @typedoc "Git toast action for error recovery."
  @type git_toast_action :: :pull_and_retry | nil

  @typedoc "Git toast data shown after a remote operation completes."
  @type git_toast :: %{
          required(:message) => String.t(),
          required(:level) => :success | :error,
          required(:action) => git_toast_action(),
          optional(:dismiss_ref) => reference()
        }
end
