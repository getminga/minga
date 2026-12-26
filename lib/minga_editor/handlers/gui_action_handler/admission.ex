defmodule MingaEditor.Handlers.GuiActionHandler.Admission do
  @moduledoc """
  Fail-closed modal admission gate for GUI actions.

  Classifies every incoming GUI action into its owning scope and checks it against `MingaEditor.FocusOwner.exclusive_modal/1`. When an exclusive modal is active, any action not explicitly admitted for that modal (or global/service/keyboard input) is rejected.
  """

  alias MingaEditor.FocusOwner
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.Target

  @type scope ::
          :service
          | :global
          | :keyboard_input
          | :document_open
          | :quit_command
          | :picker_background
          | :tasks_drawer
          | {:modal, :act_menu | :picker | :new_project | :onboarding | :minibuffer_choice}
          | :scope_which_key
          | :surface

  @doc "Classifies frontend observations and service replies, not user commands."
  defguard is_service_action(action)
           when action in [
                  :chat_scrolled_away_from_bottom,
                  :chat_returned_to_bottom,
                  :system_will_sleep,
                  :system_did_wake,
                  :config_query
                ] or
                  (is_tuple(action) and
                     (elem(action, 0) in [
                        :chat_visible_anchor,
                        :pane_row_fit,
                        :agent_prompt_fit,
                        :picker_fit,
                        :file_dialog_result,
                        :system_will_unmount,
                        :power_thermal_state
                      ] or
                        (elem(action, 0) == :task_review_action and tuple_size(action) == 5 and
                           is_tuple(elem(action, 4)) and elem(elem(action, 4), 0) == :fit)))

  @doc "Returns the admission scope for a GUI action. Unrecognized actions default to `:surface`."
  @spec action_scope(term()) :: scope()
  def action_scope(action) when is_service_action(action), do: :service

  def action_scope({:config_update, _, _}), do: :global
  def action_scope({:font_size_adjust, _}), do: :global
  def action_scope({:notification_dismiss, _}), do: :global

  def action_scope({:text_commit, :ordered, _}), do: :keyboard_input
  def action_scope({:space_leader_gesture, _}), do: :keyboard_input

  def action_scope({:act_menu_action, _, _}), do: {:modal, :act_menu}
  def action_scope({:act_menu_action, _, _, _}), do: {:modal, :act_menu}
  def action_scope({:act_menu_key, _, _, _, _}), do: {:modal, :act_menu}
  def action_scope({:act_menu_filter_text, _, _}), do: {:modal, :act_menu}

  def action_scope({:picker_query_changed, _, _, _}), do: {:modal, :picker}
  def action_scope({:picker_item_activate, _, _}), do: {:modal, :picker}
  def action_scope(%Target{surface: :picker}), do: {:modal, :picker}
  def action_scope({:act_menu_target, {:picker, _, _}}), do: {:modal, :picker}

  def action_scope({:new_project_modal_change, _}), do: {:modal, :new_project}
  def action_scope(:new_project_modal_submit), do: {:modal, :new_project}
  def action_scope(:new_project_modal_cancel), do: {:modal, :new_project}

  def action_scope({:surface_action, 193, 1, action_id, 0})
      when action_id in ["submit", "cancel"],
      do: {:modal, :new_project}

  def action_scope({:surface_action_payload, 193, 1, "change", 0, aux_id, _})
      when aux_id in 0..0xFFFF_FFFF,
      do: {:modal, :new_project}

  def action_scope({:onboarding_select_step, _}), do: {:modal, :onboarding}
  def action_scope(:onboarding_next), do: {:modal, :onboarding}
  def action_scope(:onboarding_back), do: {:modal, :onboarding}
  def action_scope(:onboarding_finish), do: {:modal, :onboarding}
  def action_scope(:onboarding_skip), do: {:modal, :onboarding}
  def action_scope(:onboarding_cancel), do: {:modal, :onboarding}
  def action_scope({:onboarding_set_editing_model, _}), do: {:modal, :onboarding}
  def action_scope({:onboarding_set_theme, _}), do: {:modal, :onboarding}
  def action_scope({:onboarding_set_font_family, _}), do: {:modal, :onboarding}
  def action_scope({:onboarding_custom_font_focus, _}), do: {:modal, :onboarding}
  def action_scope({:onboarding_custom_font_change, _}), do: {:modal, :onboarding}
  def action_scope({:onboarding_set_font_size, _}), do: {:modal, :onboarding}
  def action_scope({:onboarding_set_font_ligatures, _}), do: {:modal, :onboarding}
  def action_scope(:onboarding_copy_config_preview), do: {:modal, :onboarding}
  def action_scope({:onboarding_set_available_fonts, _}), do: {:modal, :onboarding}
  def action_scope({:onboarding_toggle_ai_plugin, _, _}), do: {:modal, :onboarding}
  def action_scope({:onboarding_set_apple_intelligence, _}), do: {:modal, :onboarding}
  def action_scope(:onboarding_oauth_start), do: {:modal, :onboarding}
  def action_scope(:onboarding_oauth_cancel), do: {:modal, :onboarding}
  def action_scope(:onboarding_oauth_sign_out), do: {:modal, :onboarding}
  def action_scope({:onboarding_api_key_save, _, _}), do: {:modal, :onboarding}
  def action_scope({:onboarding_api_key_delete, _}), do: {:modal, :onboarding}
  def action_scope({:onboarding_gateway_toggle, _}), do: {:modal, :onboarding}
  def action_scope({:onboarding_gateway_update, _}), do: {:modal, :onboarding}
  def action_scope(:onboarding_gateway_verify), do: {:modal, :onboarding}
  def action_scope(:onboarding_gateway_discard_draft), do: {:modal, :onboarding}
  def action_scope({:onboarding_ai_input_focus, _}), do: {:modal, :onboarding}
  def action_scope(:onboarding_retry_failed), do: {:modal, :onboarding}
  def action_scope(:onboarding_open_home), do: {:modal, :onboarding}
  def action_scope({:surface_action, 194, 1, _, _}), do: {:modal, :onboarding}
  def action_scope({:surface_action_payload, 194, 1, _, _, _, _}), do: {:modal, :onboarding}

  def action_scope(%Target{surface: :command_completion}), do: {:modal, :minibuffer_choice}

  def action_scope({:open_file, _path}), do: :document_open
  def action_scope({:execute_command, "open_file_dialog"}), do: :document_open

  def action_scope({:execute_command, cmd})
      when cmd in ["quit_all", "quit", "force_quit", "restart_editor"],
      do: :quit_command

  def action_scope({:focus_window, _, _}), do: :picker_background
  def action_scope({:scroll_to_line, _, _, _}), do: :picker_background
  def action_scope({:scroll_to_visual_rank, _, _, _}), do: :picker_background

  def action_scope({:execute_command, cmd})
      when cmd in [
             "half_page_down",
             "half_page_up",
             "page_down",
             "page_up",
             "scroll_down",
             "scroll_up"
           ],
      do: :picker_background

  def action_scope({:tasks_drawer_action, _, _}), do: :tasks_drawer

  def action_scope({:execute_command, "which_key_open"}), do: :scope_which_key
  def action_scope({:which_key_press, _, _, _}), do: :scope_which_key
  def action_scope({:which_key_back, _}), do: :scope_which_key

  def action_scope(_action), do: :surface

  @doc "Returns true when `action` is admitted under the current exclusive modal."
  @spec admits?(EditorState.t(), term()) :: boolean()
  def admits?(%EditorState{} = state, action) do
    case FocusOwner.exclusive_modal(state) do
      :none ->
        true

      modal ->
        admits_modal?(modal, action_scope(action))
    end
  end

  @spec admits_modal?(FocusOwner.exclusive_modal(), scope()) :: boolean()
  defp admits_modal?(_modal, scope) when scope in [:service, :global, :keyboard_input], do: true
  defp admits_modal?(modal, {:modal, modal}), do: true

  defp admits_modal?(modal, {:modal, :minibuffer_choice})
       when modal in [:quit_prompt, :prompt, :mode_prompt],
       do: true

  defp admits_modal?(modal, :document_open) when modal not in [:new_project, :conflict], do: true
  defp admits_modal?(modal, :quit_command) when modal not in [:new_project, :conflict], do: true
  defp admits_modal?(:picker, :picker_background), do: true
  defp admits_modal?(:act_menu, :tasks_drawer), do: true

  defp admits_modal?(modal, :scope_which_key)
       when modal in [:picker, :prompt, :mode_prompt],
       do: true

  defp admits_modal?(_modal, _scope), do: false
end
