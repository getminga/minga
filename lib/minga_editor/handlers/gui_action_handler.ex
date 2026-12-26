defmodule MingaEditor.Handlers.GuiActionHandler do
  @moduledoc """
  Handler for GUI frontend semantic actions (SwiftUI chrome commands).

  Each action maps to existing editor operations. The `dispatch/2` entry
  point replaces the old `handle_gui_action/2` clauses from the Editor
  GenServer, converting SwiftUI chrome events into state transitions.

  Unlike the other handler modules that return `{state, [effect]}`, this
  handler returns `state` directly because GUI actions apply their action-specific
  side effects inline while outer input housekeeping owns rendering.
  """

  alias Minga.Buffer
  alias Minga.Mode.CommandState
  alias MingaEditor.Shell.Traditional.DiagnosticsDrawerWorkflow
  alias MingaEditor.Shell.Traditional.HoverPopupWorkflow
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.InstallOutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.ModelineInspection
  alias MingaEditor.Shell.Traditional.Observatory, as: ObservatoryState
  alias MingaEditor.Shell.Traditional.SidebarWorkflow
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.Shell.Traditional.SignatureHelpWorkflow
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias Minga.FileWatcher
  alias Minga.Git
  alias Minga.LSP.SyncServer, as: LspSyncServer

  alias MingaEditor.Agent.SemanticUI.Registry, as: SemanticUIRegistry
  alias MingaEditor.Agent.UIState
  alias MingaEditor.CompletionHandling
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Effects.GitMutation
  alias MingaEditor.Effects.GitMutationAdmission
  alias MingaEditor.GitRepositoryResolver
  alias MingaEditor.GitStatus.Panel, as: GitStatusPanel
  alias MingaEditor.GitStatus.CleanTree
  alias MingaEditor.GitStatus.TUIState
  alias MingaEditor.UI.Prompt.GitDiscardConfirm
  alias MingaEditor.GuiSearchWorkflow
  alias MingaEditor.FileTree.EmptyFolder
  alias MingaEditor.FileTree.Freshness, as: FileTreeFreshness
  alias MingaEditor.Commands
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Commands.AgentSubStates
  alias MingaEditor.Extension.EventWorkflow, as: ExtensionEventWorkflow
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Layout
  alias MingaEditor.Input.Observatory
  alias MingaEditor.Mouse.BufferScroll
  alias MingaEditor.UI.Popup.Lifecycle, as: PopupLifecycle
  alias MingaEditor.PickerUI
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.Session.State
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Target
  alias MingaEditor.VimState
  alias MingaEditor.Window
  alias MingaEditor.WindowFocus

  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Feedback
  alias MingaEditor.State.Operation
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.ModalOverlay.NewProject, as: NewProjectPayload
  alias MingaEditor.State.Search, as: SearchData
  alias MingaEditor.State.Windows

  alias MingaAgent.Session, as: AgentSession

  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Frontend.Protocol.GUI, as: ProtocolGUI
  alias MingaEditor.Startup

  @typedoc "Editor state (re-exported for brevity)."
  @type state :: EditorState.t()

  # ── Public entry point ───────────────────────────────────────────────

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

  defguardp is_new_project_modal_surface_action(action)
            when is_tuple(action) and
                   ((tuple_size(action) == 5 and elem(action, 0) == :surface_action and
                       elem(action, 1) == 193 and elem(action, 2) == 1 and
                       elem(action, 3) in ["submit", "cancel"] and elem(action, 4) == 0) or
                      (tuple_size(action) == 7 and elem(action, 0) == :surface_action_payload and
                         elem(action, 1) == 193 and elem(action, 2) == 1 and
                         elem(action, 3) == "change" and elem(action, 4) == 0 and
                         elem(action, 5) in 0..0xFFFF_FFFF))

  @doc """
  Dispatches a GUI action to the appropriate handler clause.

  Returns the updated editor state. Unrecognized actions are logged and
  the state is returned unchanged.
  """
  @spec dispatch(state(), Protocol.GUI.gui_action(), keyword()) :: state()
  def dispatch(state, action, opts \\ [])

  def dispatch(
        %{
          shell_runtime: %{
            state: %{modal: {:prompt, %{prompt_ui: %{handler: GitDiscardConfirm}}}}
          }
        } = state,
        action,
        _opts
      )
      when is_tuple(action) and
             elem(action, 0) in [
               :git_stage_file,
               :git_unstage_file,
               :git_discard_file,
               :git_stage_all,
               :git_unstage_all,
               :git_open_file,
               :git_open_diff,
               :git_commit,
               :git_push,
               :git_pull,
               :git_fetch,
               :git_pull_and_retry,
               :execute_command,
               :focus_window,
               :fold_toggle_at_line,
               :scroll_to_line,
               :scroll_to_visual_rank
             ],
      do: state

  def dispatch(
        %{shell_runtime: %{state: %{modal: {:new_project, %NewProjectPayload{}}}}} = state,
        action,
        _opts
      )
      when not is_service_action(action) and
             not (is_new_project_modal_surface_action(action) or
                    action in [:new_project_modal_submit, :new_project_modal_cancel] or
                    (is_tuple(action) and
                       elem(action, 0) in [
                         :config_update,
                         :new_project_modal_change,
                         :space_leader_gesture,
                         :text_commit,
                         :font_size_adjust,
                         :notification_dismiss
                       ])),
      do: state

  def dispatch(state, {:git_stage_all, panel_id}, opts) do
    git_panel_mutation(
      state,
      panel_id,
      :stage_all,
      "Staging all changes…",
      "Staged all changes",
      opts
    )
  end

  def dispatch(state, {:git_unstage_all, panel_id}, opts) do
    git_panel_mutation(state, panel_id, :unstage_all, "Unstaging all…", "Unstaged all", opts)
  end

  def dispatch(state, {:git_commit, panel_id, message, amend?}, opts) do
    pending_msg = commit_pending_msg(amend?)
    opts = Keyword.merge(opts, message: message, amend?: amend?)
    git_panel_mutation(state, panel_id, :commit, pending_msg, pending_msg, opts)
  end

  def dispatch(state, action, _opts), do: dispatch_action(state, action)

  @doc "Executes a typed modeline target, shared by direct chrome clicks and inspected actions."
  @spec execute_modeline_target(
          state(),
          Minga.RenderModel.UI.StatusBar.Segment.target()
        ) :: state()
  def execute_modeline_target(state, :undo), do: execute_history_command(state, :undo)
  def execute_modeline_target(state, :redo), do: execute_history_command(state, :redo)

  def execute_modeline_target(state, :select_all),
    do: execute_text_command(state, &normalize_command_result(Commands.execute(&1, :select_all)))

  def execute_modeline_target(state, :agent_toggle_help),
    do: AgentCommands.scope_toggle_help(state)

  def execute_modeline_target(state, :agent_close), do: AgentCommands.scope_close(state)

  def execute_modeline_target(
        state,
        {:next_minga_change, window, buffer, version, sequence, review, point}
      ) do
    Commands.execute(
      state,
      {:next_presented_review_change, {window, buffer, version, sequence, review, point}}
    )
  end

  def execute_modeline_target(
        state,
        {:in_file_review, action, window, buffer, version, sequence, review, point}
      ) do
    MingaEditor.Shell.Traditional.InFileReview.activate_presented(
      state,
      action,
      {window, buffer, version, sequence, review, point}
    )
  end

  def execute_modeline_target(state, {:task_review_selection, command, target}) do
    TaskReviewWorkflow.activate_modeline_selection(state, command, target)
  end

  def execute_modeline_target(state, {:toggle_agent_conversation, id}) do
    AgentCommands.toggle_presented_conversation(state, id)
  end

  def execute_modeline_target(state, {:open_agent_conversation, id}) do
    AgentCommands.open_presented_conversation(state, id)
  end

  def execute_modeline_target(state, command) when is_atom(command) and command != nil do
    # Chrome actions are not Vim editing operations (dot repeat, replay macro).
    state |> Commands.execute(command) |> normalize_command_result()
  end

  # ── Internal dispatch clauses ────────────────────────────────────────

  @spec dispatch_action(state(), Protocol.GUI.gui_action()) :: state()

  defp dispatch_action(
         state,
         {:agent_tool_approval, %MingaAgent.ToolApproval.Target{} = target, decision}
       ),
       do: AgentSubStates.respond_to_tool_approval(state, target, decision)

  defp dispatch_action(
         state,
         {:agent_read_retained_output, %MingaEditor.Agent.RetainedOutputTarget{} = target}
       ),
       do: MingaEditor.Agent.RetainedOutputTarget.open(state, target)

  defp dispatch_action(
         state,
         {:agent_open_transcript_source, %MingaEditor.Agent.TranscriptSourceTarget{} = target}
       ),
       do: MingaEditor.Agent.TranscriptSourceTarget.open(state, target)

  defp dispatch_action(
         state,
         {:agent_folder_recovery, %MingaEditor.Agent.FolderRecovery{}}
       ),
       do: state

  defp dispatch_action(state, {:agent_prompt_fit, window_id, generation, columns, rows}),
    do: MingaEditor.Agent.PromptInput.fit(state, window_id, generation, columns, rows, nil)

  defp dispatch_action(
         state,
         {:agent_prompt_fit, window_id, generation, columns, rows, wrap_metrics}
       ),
       do:
         MingaEditor.Agent.PromptInput.fit(
           state,
           window_id,
           generation,
           columns,
           rows,
           wrap_metrics
         )

  defp dispatch_action(state, {:agent_prompt_scroll, window_id, generation, delta}),
    do: MingaEditor.Agent.PromptInput.scroll(state, window_id, generation, delta)

  defp dispatch_action(state, {:agent_composer_submit, generation, offer}),
    do:
      MingaEditor.Agent.PromptInput.submit_displayed(
        state,
        generation,
        offer,
        &AgentCommands.submit_prompt/1
      )

  defp dispatch_action(state, {:agent_continue_turn, target}),
    do: AgentCommands.continue_displayed_turn(state, target)

  defp dispatch_action(state, {:agent_queue_action, origin, action, row, source}),
    do: MingaEditor.Agent.QueueWorkflow.click(state, origin, action, row, source)

  defp dispatch_action(
         state,
         {:subagent_peek_action, action, window, displayed, target, position}
       ),
       do:
         MingaEditor.Agent.SubagentPeekWorkflow.click(
           state,
           action,
           window,
           displayed,
           target,
           position
         )

  defp dispatch_action(state, {:agent_composer_queue, generation, offer, kind, target}),
    do:
      MingaEditor.Agent.PromptInput.queue_displayed(
        state,
        generation,
        offer,
        &AgentCommands.queue_displayed_prompt(&1, kind, target)
      )

  defp dispatch_action(state, {:agent_question_action, offer, step, action, index}),
    do: MingaEditor.Agent.QuestionResponse.action(state, offer, step, action, index)

  # A click runs the remedy only while the active tab still offers it; a click
  # on a notice that has since changed does nothing.
  defp dispatch_action(state, {:agent_start_remedy, remedy}) do
    if MingaEditor.Agent.UIState.start_remedy(state.workspace.agent_ui) == remedy do
      case MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.read_only_peek_notice(state) do
        {:read_only, message} ->
          state
          |> MingaEditor.Handlers.Notifications.conversation_read_only(message)
          |> NoticeWorkflow.publish(message)

        :writable ->
          MingaEditor.Commands.execute(state, :agent_start_remedy)
      end
    else
      state
    end
  end

  defp dispatch_action(state, {:tasks_drawer_action, {:click, row_id, action}, offer}),
    do: MingaEditor.Shell.Traditional.TasksDrawerWorkflow.click(state, row_id, action, offer)

  defp dispatch_action(state, {:tasks_drawer_action, {:key, codepoint, modifiers}, offer}) do
    case MingaEditor.FocusOwner.derive(state) do
      %{surface: :tasks} ->
        MingaEditor.Input.Router.route_key(state, codepoint, modifiers, offer)

      _other_owner ->
        state
    end
  end

  defp dispatch_action(state, {:install_output_drawer_action, offer, action}),
    do: MingaEditor.Shell.Traditional.InstallOutputDrawerWorkflow.click(state, offer, action)

  defp dispatch_action(state, {:surface_action, 0, offer, action_id, row_id}) do
    case {action_id, row_id} do
      {"close", 0} ->
        DiagnosticsDrawerWorkflow.click(state, offer, :close)

      {"visit", row} when row > 0 ->
        DiagnosticsDrawerWorkflow.click(state, offer, {:visit, row})

      {"lsp_restart", 0} ->
        DiagnosticsDrawerWorkflow.click(state, offer, {:remedy, :lsp_restart})

      {"lsp_info", 0} ->
        DiagnosticsDrawerWorkflow.click(state, offer, {:remedy, :lsp_info})

      {"tool_manage", 0} ->
        DiagnosticsDrawerWorkflow.click(state, offer, {:remedy, :tool_manage})

      _unknown ->
        state
    end
  end

  defp dispatch_action(state, {:surface_action, 1, offer, action_id, row_id}) do
    case {action_id, row_id} do
      {"close", 0} ->
        MingaEditor.Shell.Traditional.QuickfixDrawerWorkflow.click(state, offer, :close)

      {"visit", row} when row > 0 ->
        MingaEditor.Shell.Traditional.QuickfixDrawerWorkflow.click(
          state,
          offer,
          {:visit, row - 1}
        )

      _unknown ->
        state
    end
  end

  defp dispatch_action(state, {:surface_action, 2, offer, action_id, row_id}) do
    case output_surface_action(action_id, row_id) do
      nil -> state
      action -> OutputDrawerWorkflow.click(state, offer, action)
    end
  end

  defp dispatch_action(
         state,
         {:surface_action_payload, 2, offer, action_id, row_id, aux_id, payload}
       ) do
    case {action_id, row_id, aux_id, payload} do
      {"set_query", 0, 0, query} ->
        OutputDrawerWorkflow.click(state, offer, {:query, query})

      {"scroll_away", row, seq, ""} when row > 0 and seq in 1..0xFFFF_FFFF ->
        OutputDrawerWorkflow.click(state, offer, {:scrolled_away, row, seq})

      {"observe_viewport", row, gen, ""} when row > 0 and gen in 0..0xFFFF_FFFF ->
        OutputDrawerWorkflow.click(state, offer, {:viewport, row, gen})

      _unknown ->
        state
    end
  end

  defp dispatch_action(state, {:surface_action, 3, offer, action_id, row_id}) do
    case {action_id, row_id} do
      {"close", 0} ->
        InstallOutputDrawerWorkflow.click(state, offer, :close)

      {"retry", 0} ->
        InstallOutputDrawerWorkflow.click(state, offer, :retry)

      {"select", row} when row > 0 ->
        InstallOutputDrawerWorkflow.click(state, offer, {:select, row})

      _unknown ->
        state
    end
  end

  defp dispatch_action(state, {:surface_action, 4, offer, action_id, row_id}) do
    MingaEditor.Input.Observatory.handle_surface_action(state, offer, action_id, row_id)
  end

  defp dispatch_action(state, {:surface_action, 5, offer, action_id, row_id}) do
    timeline = state.workspace.agent_ui.edit_timeline

    if MingaEditor.RenderModel.UI.StructuredListBuilder.edit_timeline_visible?(
         state.workspace.windows,
         timeline
       ) and timeline.generation == offer do
      handle_edit_timeline_surface_action(state, timeline, action_id, row_id)
    else
      state
    end
  end

  defp dispatch_action(
         state,
         {:surface_action_payload, 5, offer, "navigate", _row_id, _aux_id, entry_id}
       ) do
    timeline = state.workspace.agent_ui.edit_timeline

    if MingaEditor.RenderModel.UI.StructuredListBuilder.edit_timeline_visible?(
         state.workspace.windows,
         timeline
       ) do
      with_target(state, {:timeline_entry, offer, entry_id}, fn {:timeline_entry, path, entry} ->
        Commands.EditTimeline.navigate_to_entry(state, path, entry)
      end)
    else
      state
    end
  end

  defp dispatch_action(
         state,
         {:surface_action_payload, 5, _offer, _action_id, _row_id, _aux_id, _payload}
       ),
       do: state

  defp dispatch_action(state, {:surface_action, 7, offer, action_id, row_id}) do
    sessions = SessionsSidebarWorkflow.state(state)

    if SessionsSidebarWorkflow.matches_surface_offer?(
         sessions,
         offer,
         action_id,
         row_id
       ) do
      SessionsSidebarWorkflow.handle_surface_action(
        state,
        offer,
        action_id,
        row_id
      )
    else
      dispatch_extension_sidebar_action(state, offer, action_id, row_id, %{})
    end
  end

  defp dispatch_action(
         state,
         {:surface_action_payload, 7, offer, action_id, row_id, aux_id, payload}
       ) do
    sessions = SessionsSidebarWorkflow.state(state)

    if SessionsSidebarWorkflow.matches_surface_offer?(
         sessions,
         offer,
         action_id,
         row_id
       ) do
      SessionsSidebarWorkflow.handle_surface_action_payload(
        state,
        offer,
        action_id,
        row_id,
        aux_id,
        payload
      )
    else
      dispatch_extension_sidebar_action(state, offer, action_id, row_id, %{
        aux_id: aux_id,
        payload: payload
      })
    end
  end

  defp dispatch_action(state, {:surface_action, 128, offer, action_id, row_id}) do
    case {action_id, row_id} do
      {"open", 0} ->
        HoverPopupWorkflow.activate_offer(state, offer, :open)

      {"actions", 0} ->
        HoverPopupWorkflow.activate_offer(state, offer, :actions)

      {"focus", 0} ->
        HoverPopupWorkflow.activate_offer(state, offer, :focus)

      {"copy", 0} ->
        HoverPopupWorkflow.activate_offer(state, offer, :copy)

      {"close", 0} ->
        HoverPopupWorkflow.activate_offer(state, offer, :close)

      {"link", link_id} when link_id > 0 ->
        HoverPopupWorkflow.activate_offer(
          state,
          offer,
          {:link, link_id}
        )

      _unknown ->
        state
    end
  end

  defp dispatch_action(state, {:surface_action, 129, offer, "close", 0}) do
    case state.shell_runtime do
      %MingaEditor.Shell.Runtime{
        state: %MingaEditor.Shell.Traditional.State{signature_help: sh}
      }
      when sh != nil ->
        if (Map.get(sh, :offer_id) || 1) == offer do
          MingaEditor.Shell.Traditional.SignatureHelpWorkflow.dismiss(state)
        else
          state
        end

      _ ->
        state
    end
  end

  defp dispatch_action(state, {:surface_action, 129, _offer, _action_id, _row_id}), do: state

  defp dispatch_action(state, {:surface_action, 130, offer, "close", 0}) do
    if current_float_popup_offer(state) == offer do
      dismiss_float_popup(state)
    else
      state
    end
  end

  defp dispatch_action(state, {:surface_action, 130, _offer, _action_id, _row_id}), do: state

  defp dispatch_action(state, {:surface_action, 131, offer, action_id, row_id}) do
    case find_extension_panel_by_offer(state, offer) do
      nil ->
        state

      ext_name ->
        route_panel_action_to_extension(state, ext_name, action_id, %{row_id: row_id})
    end
  end

  defp dispatch_action(state, {:surface_action, 192, 1, action_id, row_id}) do
    if EmptyStateBuilder.home_actionable?(state) do
      case {action_id, row_id} do
        {"composer_focus", 1} -> Commands.Launchpad.focus_composer(state)
        {"composer_focus", 0} -> Commands.Launchpad.blur_composer(state)
        {"composer_submit", 0} -> Commands.Launchpad.submit_composer(state)
        {"composer_insert_newline", 0} -> Commands.Launchpad.insert_composer_newline(state)
        {"pick_model", 0} -> Commands.Launchpad.pick_model(state)
        {"review", 0} -> Commands.Launchpad.review(state)
        _unknown -> state
      end
    else
      state
    end
  end

  defp dispatch_action(
         state,
         {:surface_action_payload, 192, 1, "composer_change", 0, aux_id, text}
       )
       when aux_id in 0..0xFFFF_FFFF do
    if EmptyStateBuilder.home_actionable?(state) do
      Commands.Launchpad.change_composer(state, text, aux_id)
    else
      state
    end
  end

  defp dispatch_action(state, {:surface_action, 193, 1, action_id, row_id}) do
    case {action_id, row_id} do
      {"submit", 0} -> Commands.Launchpad.new_project_modal_submit(state)
      {"cancel", 0} -> Commands.Launchpad.new_project_modal_cancel(state)
      _unknown -> state
    end
  end

  defp dispatch_action(
         state,
         {:surface_action_payload, 193, 1, "change", 0, aux_id, path_text}
       )
       when aux_id in 0..0xFFFF_FFFF,
       do: Commands.Launchpad.new_project_modal_change(state, path_text, aux_id)

  defp dispatch_action(state, {:surface_action, 194, 1, action_id, row_id}),
    do: dispatch_onboarding_surface_action(state, action_id, row_id)

  defp dispatch_action(
         state,
         {:surface_action_payload, 194, 1, "set_font_family", 0, aux_id, payload}
       )
       when aux_id in 0..0xFFFF_FFFF do
    if aux_id == 0 do
      Commands.Onboarding.set_font_family(state, payload)
    else
      Commands.Onboarding.set_font_family(state, payload, aux_id)
    end
  end

  defp dispatch_action(
         state,
         {:surface_action_payload, 194, 1, action_id, 0, 0, payload}
       ) do
    case action_id do
      "select_step" when byte_size(payload) in 1..255 ->
        Commands.Onboarding.select_step(state, payload)

      "set_theme" ->
        Commands.Onboarding.set_theme(state, payload)

      "custom_font_change" ->
        Commands.Onboarding.set_custom_font_change(state, payload)

      "set_available_fonts" ->
        Commands.Onboarding.set_available_fonts(state, payload)

      "toggle_mcp_harness" ->
        Commands.Onboarding.toggle_mcp_harness(state, payload)

      "remote_host_change" ->
        Commands.Onboarding.remote_host_change(state, payload)

      "remote_host_remove" ->
        Commands.Onboarding.remote_host_remove(state, payload)

      _unknown ->
        state
    end
  end

  defp dispatch_action(state, {:surface_action, surface_id, _offer, _action_id, _row_id})
       when surface_id in [192, 193, 194],
       do: state

  defp dispatch_action(
         state,
         {:surface_action_payload, surface_id, _offer, _action, _row, _aux, _payload}
       )
       when surface_id in [192, 193, 194],
       do: state

  defp dispatch_action(
         state,
         {:task_review_action, window, generation, offer, {:press, line, field}}
       ),
       do: TaskReviewWorkflow.press(state, window, generation, line, field, offer)

  defp dispatch_action(
         state,
         {:task_review_action, window, generation, offer, {:decision, command}}
       ),
       do: TaskReviewWorkflow.decide_presented(state, window, generation, offer, command)

  defp dispatch_action(
         state,
         {:task_review_action, window, generation, 0, {:fit, columns, rows}}
       ),
       do: TaskReviewWorkflow.fit(state, window, generation, columns, rows)

  defp dispatch_action(state, {:output_drawer_action, offer, stream, action}),
    do: OutputDrawerWorkflow.click(state, offer, stream, action)

  defp dispatch_action(state, {:agent_notification_open, alert}),
    do: MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.open_alert(state, alert)

  defp dispatch_action(state, {:agent_stop_turn, target}),
    do: AgentCommands.stop_displayed_turn(state, target)

  defp dispatch_action(state, {:file_dialog_result, request_id, result}),
    do: BufferManagement.handle_file_dialog_result(state, request_id, result)

  defp dispatch_action(state, :system_will_sleep) do
    Minga.Log.info(:editor, "System will sleep")
    state
  end

  defp dispatch_action(state, :system_did_wake) do
    Minga.Log.info(:editor, "System did wake; refreshing files, LSP, and git")
    FileWatcher.check_all()
    refresh_current_git_repo()
    LspSyncServer.restart_running_clients()

    Layout.invalidate(state)
  end

  defp dispatch_action(state, {:system_will_unmount, volume_path}) do
    handle_volume_will_unmount(state, volume_path)
  end

  defp dispatch_action(state, {:power_thermal_state, low_power?, thermal_state}) do
    Minga.Log.info(
      :editor,
      "Power/thermal state: low_power=#{low_power?}, thermal=#{inspect(thermal_state)}"
    )

    state = %{
      state
      | frontend:
          MingaEditor.State.Frontend.report_resource_pressure(
            state.frontend,
            low_power?,
            thermal_state
          )
    }

    Minga.Events.broadcast(
      :power_thermal_state_changed,
      %Minga.Events.PowerThermalStateEvent{
        low_power?: low_power?,
        thermal_state: thermal_state
      },
      state.extension_surfaces.events_registry
    )

    state
  end

  defp dispatch_action(state, :config_query) do
    # The settings panel queries the full config snapshot when it opens (#2119).
    # config_state is emitted in-frame and the adapter fingerprint-caches it, so an
    # unchanged snapshot would be suppressed. config_query is an explicit "re-send
    # the current state" pull, so reset the frontend render state to drop the
    # adapter caches and force the next frame to re-emit config_state (and every
    # other surface), then render.
    state
    |> MingaEditor.refresh_gui_config_state()
    |> EditorState.reset_frontend_render_state()
  end

  defp dispatch_action(state, {:config_update, name, value}) do
    if MingaEditor.Frontend.Protocol.GUI.settings_option?(name) do
      case Minga.Config.Options.set(state.interaction.options_server, name, value) do
        {:ok, persisted_value} ->
          Minga.Config.Options.mark_explicit(state.interaction.options_server, name)
          Minga.Config.Writer.persist(name, persisted_value)

          state
          |> MingaEditor.apply_runtime_config_option(name, persisted_value)
          |> MingaEditor.refresh_gui_config_state()

        {:error, reason} ->
          Minga.Log.warning(:config, "Ignored GUI config update for #{inspect(name)}: #{reason}")
          state
      end
    else
      Minga.Log.warning(
        :config,
        "Ignored GUI config update outside settings panel for #{inspect(name)}"
      )

      state
    end
  end

  defp dispatch_action(state, {:notification_dismiss, id}) do
    %{state | feedback: MingaEditor.State.Feedback.dismiss_notification(state.feedback, id)}
  end

  defp dispatch_action(state, {:notification_action, notification_id, action_id}) do
    case MingaEditor.UI.NotificationCenter.action(
           state.feedback.notifications,
           notification_id,
           action_id
         ) do
      %{dispatch: {:command, command}} ->
        %{
          state
          | feedback:
              MingaEditor.State.Feedback.dismiss_notification(state.feedback, notification_id)
        }
        |> Commands.execute(command)
        |> normalize_command_result()

      %{dispatch: {:event, event, payload}} ->
        Minga.Events.broadcast(event, payload, state.extension_surfaces.events_registry)
        state

      %{dispatch: {:job, {source, job}}} ->
        %{
          state
          | feedback:
              MingaEditor.State.Feedback.dismiss_notification(state.feedback, notification_id)
        }
        |> MingaEditor.Extension.AsyncJob.submit(source, job)

      _ ->
        state
    end
  end

  @min_font_size 8
  @max_font_size 72

  defp dispatch_action(
         %{
           shell_runtime: %{
             state: %{modal: {:onboarding, %MingaEditor.State.Onboarding{} = onboarding}}
           }
         } = state,
         {:font_size_adjust, direction}
       ) do
    target =
      case direction do
        :increase -> onboarding.font_size + 1
        :decrease -> onboarding.font_size - 1
        :reset -> onboarding.rollback_snapshot.font_size
      end

    Commands.Onboarding.set_font_size(state, target)
  end

  defp dispatch_action(%MingaEditor.State{} = state, {:font_size_adjust, direction}) do
    options_server = state.interaction.options_server
    config_size = Minga.Config.Options.get(options_server, :font_size)

    new_size =
      case direction do
        :increase -> min((state.appearance.font_size_override || config_size) + 1, @max_font_size)
        :decrease -> max((state.appearance.font_size_override || config_size) - 1, @min_font_size)
        :reset -> nil
      end

    state = %{
      state
      | appearance: MingaEditor.State.Appearance.override_font_size(state.appearance, new_size)
    }

    Startup.send_font_config(state)
    EditorState.reset_frontend_render_state(state)
  end

  defp dispatch_action(
         %{shell_runtime: %{state: %MingaEditor.Shell.Traditional.State{}}} = state,
         {:observatory_inspect, pid_string}
       ),
       do: Observatory.inspect_process(state, pid_string)

  defp dispatch_action(state, {:observatory_inspect, _pid_string}), do: state

  defp dispatch_action(state, {:extension_panel_action, ext_name, action_name, context}) do
    route_panel_action_to_extension(state, ext_name, action_name, context)
  end

  # Agent-chat pin intents (#2654 slice 2). A frontend that owns its transcript
  # scroll locally reports crossing the bottom threshold; the BEAM tracks the
  # pin flag as the authority without moving the offset, so a round-trip
  # frontend's concrete scroll position is untouched. No render is forced: the
  # reporting frontend already reflects the change locally, and the flag only
  # affects the auto-follow decision on the next streaming frame.
  defp dispatch_action(state, :chat_scrolled_away_from_bottom) do
    MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
      state,
      (&UIState.set_pinned(&1, false)).(state.workspace.agent_ui)
    )
  end

  defp dispatch_action(state, :chat_returned_to_bottom) do
    MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
      state,
      (&UIState.set_pinned(&1, true)).(state.workspace.agent_ui)
    )
  end

  defp dispatch_action(state, {:chat_visible_anchor, epoch, entry_id, block_index}) do
    MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
      state,
      UIState.set_viewport_anchor(state.workspace.agent_ui, epoch, entry_id, block_index)
    )
  end

  defp dispatch_action(state, {:hover_open_action, offer, action}),
    do: MingaEditor.Shell.Traditional.HoverPopupWorkflow.activate_offer(state, offer, action)

  defp dispatch_action(state, {:hover_focus, offer}),
    do: MingaEditor.Shell.Traditional.HoverPopupWorkflow.activate_offer(state, offer, :focus)

  defp dispatch_action(state, {:empty_state_activate, item_id}) do
    Commands.Launchpad.activate(state, item_id)
  end

  defp dispatch_action(state, {:empty_state_composer_focus, true}),
    do: Commands.Launchpad.focus_composer(state)

  defp dispatch_action(state, {:empty_state_composer_focus, false}),
    do: Commands.Launchpad.blur_composer(state)

  defp dispatch_action(state, {:empty_state_composer_change, text}),
    do: Commands.Launchpad.change_composer(state, text)

  defp dispatch_action(state, :empty_state_composer_submit),
    do: Commands.Launchpad.submit_composer(state)

  defp dispatch_action(state, :empty_state_composer_insert_newline),
    do: Commands.Launchpad.insert_composer_newline(state)

  defp dispatch_action(state, :empty_state_pick_model),
    do: Commands.Launchpad.pick_model(state)

  defp dispatch_action(state, :empty_state_review),
    do: Commands.Launchpad.review(state)

  defp dispatch_action(state, {:new_project_modal_change, path_text}),
    do: Commands.Launchpad.new_project_modal_change(state, path_text)

  defp dispatch_action(state, :new_project_modal_submit),
    do: Commands.Launchpad.new_project_modal_submit(state)

  defp dispatch_action(state, :new_project_modal_cancel),
    do: Commands.Launchpad.new_project_modal_cancel(state)

  defp dispatch_action(state, {:onboarding_select_step, step_id}),
    do: Commands.Onboarding.select_step(state, step_id)

  defp dispatch_action(state, :onboarding_next),
    do: Commands.Onboarding.next(state)

  defp dispatch_action(state, :onboarding_back),
    do: Commands.Onboarding.back(state)

  defp dispatch_action(state, :onboarding_finish),
    do: Commands.Onboarding.finish(state, async?: true)

  defp dispatch_action(state, :onboarding_skip),
    do: Commands.Onboarding.skip(state)

  defp dispatch_action(state, :onboarding_cancel),
    do: Commands.Onboarding.cancel(state)

  defp dispatch_action(state, {:onboarding_set_editing_model, model}),
    do: Commands.Onboarding.set_editing_model(state, model)

  defp dispatch_action(state, {:onboarding_set_theme, theme_id}),
    do: Commands.Onboarding.set_theme(state, theme_id)

  defp dispatch_action(state, {:onboarding_set_font_family, font_family}),
    do: Commands.Onboarding.set_font_family(state, font_family)

  defp dispatch_action(state, {:onboarding_custom_font_focus, focused?}),
    do: Commands.Onboarding.set_custom_font_focus(state, focused?)

  defp dispatch_action(state, {:onboarding_custom_font_change, text}),
    do: Commands.Onboarding.set_custom_font_change(state, text)

  defp dispatch_action(state, {:onboarding_set_font_size, size}),
    do: Commands.Onboarding.set_font_size(state, size)

  defp dispatch_action(state, {:onboarding_set_font_ligatures, enabled?}),
    do: Commands.Onboarding.set_font_ligatures(state, enabled?)

  defp dispatch_action(state, :onboarding_copy_config_preview),
    do: Commands.Onboarding.copy_config_preview(state)

  defp dispatch_action(state, {:onboarding_set_available_fonts, families}),
    do: Commands.Onboarding.set_available_fonts(state, families)

  defp dispatch_action(state, {:onboarding_toggle_ai_plugin, plugin_id, selected?}),
    do: Commands.Onboarding.toggle_ai_plugin(state, plugin_id, selected?)

  defp dispatch_action(state, {:onboarding_set_apple_intelligence, selected?}),
    do: Commands.Onboarding.set_apple_intelligence(state, selected?)

  defp dispatch_action(state, :onboarding_oauth_start),
    do: Commands.Onboarding.oauth_start(state)

  defp dispatch_action(state, :onboarding_oauth_cancel),
    do: Commands.Onboarding.oauth_cancel(state)

  defp dispatch_action(state, :onboarding_oauth_sign_out),
    do: Commands.Onboarding.oauth_sign_out(state)

  defp dispatch_action(state, {:onboarding_api_key_save, provider_id, api_key}),
    do: Commands.Onboarding.api_key_save(state, provider_id, api_key)

  defp dispatch_action(state, {:onboarding_api_key_delete, provider_id}),
    do: Commands.Onboarding.api_key_delete(state, provider_id)

  defp dispatch_action(state, {:onboarding_gateway_toggle, expanded?}),
    do: Commands.Onboarding.gateway_toggle(state, expanded?)

  defp dispatch_action(state, {:onboarding_gateway_update, update}),
    do: Commands.Onboarding.gateway_update(state, update)

  defp dispatch_action(state, :onboarding_gateway_verify),
    do: Commands.Onboarding.gateway_verify(state)

  defp dispatch_action(state, :onboarding_gateway_discard_draft),
    do: Commands.Onboarding.gateway_discard_draft(state)

  defp dispatch_action(state, {:onboarding_ai_input_focus, focused?}),
    do: Commands.Onboarding.set_ai_input_focus(state, focused?)

  defp dispatch_action(state, :onboarding_retry_failed),
    do: Commands.Onboarding.retry_failed(state, async?: true)

  defp dispatch_action(state, :onboarding_open_home),
    do: Commands.Onboarding.open_home(state)

  defp dispatch_action(state, %Target{intent: intent} = target) do
    with_target(state, target, fn resolved ->
      apply_semantic_target(state, target, intent, resolved)
    end)
  end

  defp dispatch_action(state, {:file_tree_edit_confirm, token, text}),
    do: Commands.FileTree.confirm_editing(state, token, text)

  defp dispatch_action(state, :file_tree_edit_cancel) do
    Commands.FileTree.cancel_editing(state)
  end

  defp dispatch_action(state, {:file_tree_drop, intent}) do
    target = %MingaEditor.Target{
      surface: :file_tree,
      intent: :resolve,
      generation: intent.generation,
      item_id: intent.target_id
    }

    with_target(state, target, fn
      {:file_tree, tree, %{path: path, dir?: dir?} = entry} ->
        if Path.expand(path) == Path.expand(intent.target_path) and dir? == intent.target_dir? and
             :erlang.phash2(Path.expand(path), 0xFFFFFFFF) == intent.target_path_hash do
          Commands.FileTree.drop_at(state, tree, entry, intent)
        else
          reject_target(state, target, :target_mismatch)
        end

      _ ->
        reject_target(state, target, :target_mismatch)
    end)
  end

  defp dispatch_action(state, :file_tree_collapse_all) do
    Commands.FileTree.collapse_all(state)
  end

  defp dispatch_action(state, :file_tree_refresh) do
    Commands.FileTree.refresh(state)
  end

  defp dispatch_action(state, {:toggle_panel, 0}) do
    Commands.FileTree.toggle(state)
  end

  defp dispatch_action(state, {:toggle_panel, 2}), do: SidebarWorkflow.toggle_git_status(state)

  defp dispatch_action(state, {:toggle_panel, 3}) do
    Commands.Agent.toggle_agent_split(state)
  end

  defp dispatch_action(state, {:toggle_panel, 4}) do
    state
    |> Commands.execute(:toggle_beam_observatory)
    |> normalize_command_result()
  end

  defp dispatch_action(state, {:toggle_panel, _panel}) do
    state
  end

  defp dispatch_action(state, {:open_file, path}) do
    if File.dir?(path) do
      open_dropped_directory(state, path)
    else
      BufferRegistry.open_file_by_path(state, path)
    end
  end

  defp dispatch_action(state, {:drop_files, drop_id, target, paths}),
    do: drop_files(state, drop_id, target, paths)

  defp dispatch_action(state, {:inline_object_action, object_id, action}),
    do: MingaEditor.Agent.InlineObjects.run(state, object_id, action)

  defp dispatch_action(state, {:agent_tool_toggle, message_id}) do
    if session = MingaEditor.State.Conversations.session(state) do
      AgentSession.request_toggle_tool_collapse(session, message_id)
    end

    state
  end

  defp dispatch_action(state, {:execute_command, "toggle_agent_conversation:" <> id}),
    do: execute_modeline_target(state, {:toggle_agent_conversation, id})

  defp dispatch_action(state, {:execute_command, "open_agent_conversation:" <> id}),
    do: execute_modeline_target(state, {:open_agent_conversation, id})

  defp dispatch_action(state, {:execute_command, "open_minga_cursor:" <> target}) do
    with [window_text, owner, id] <- String.split(target, ":", parts: 3),
         {window, ""} <- Integer.parse(window_text),
         %Window{content: {:buffer, buffer}} <- Map.get(state.workspace.windows.map, window),
         ^owner <- List.to_string(:erlang.pid_to_list(buffer)),
         %{minga_cursors: cursors} <- Minga.Buffer.render_snapshot(buffer, 0, 0),
         {:ok, _entry} <- MingaEditor.State.Conversations.fetch(state, id) do
      if Enum.any?(cursors, &match?({^id, _}, &1)),
        do: AgentCommands.open_session(state, id),
        else: state
    else
      _stale -> state
    end
  catch
    :exit, _gone -> state
  end

  defp dispatch_action(state, {:execute_command, "next_minga_change_at:" <> target}) do
    with [window_text, owner, version_text, sequence_text, review_text, point_text] <-
           String.split(target, ":", parts: 6),
         {window, ""} <- Integer.parse(window_text),
         {version, ""} when version >= 0 <- Integer.parse(version_text),
         {sequence, ""} when sequence >= 0 <- Integer.parse(sequence_text),
         {review, ""} when review > 0 <- Integer.parse(review_text),
         {point, ""} when point >= 0 <- Integer.parse(point_text),
         %Window{id: ^window, content: {:buffer, buffer}} <-
           State.active_window_struct(state.workspace),
         :ok <- validate_presented_review_owner(state, buffer, owner) do
      execute_modeline_target(
        state,
        {:next_minga_change, window, buffer, version, sequence, review, point}
      )
    else
      _mismatch -> state
    end
  end

  defp dispatch_action(state, {:execute_command, "task_review_open:" <> target}) do
    with [<<window_first, _::binary>> = window, <<generation_first, _::binary>> = generation]
         when window_first in ?1..?9 and generation_first in ?1..?9 and
                byte_size(window) <= 5 and byte_size(generation) <= 20 <-
           :binary.split(target, ":"),
         {window, ""} when window in 1..0xFFFF <- Integer.parse(window),
         {generation, ""} when generation in 1..0xFFFF_FFFF_FFFF_FFFF <-
           Integer.parse(generation) do
      with_target(state, {:window, window, generation}, fn {:window, talk} ->
        TaskReviewWorkflow.open_from_talk(state, talk)
      end)
    else
      _malformed -> state
    end
  end

  defp dispatch_action(state, {:execute_command, "task_review_selection:" <> target}) do
    with [command, window, generation, offer, source, source_generation, version, sequence] <-
           String.split(target, ":", parts: 8),
         action when action != nil <- task_review_modeline_command(command),
         {window, ""} when window > 0 <- Integer.parse(window),
         {generation, ""} when generation > 0 <- Integer.parse(generation),
         {offer, ""} when offer > 0 <- Integer.parse(offer),
         {source, ""} when source > 0 <- Integer.parse(source),
         {source_generation, ""} when source_generation > 0 <- Integer.parse(source_generation),
         {version, ""} when version >= 0 <- Integer.parse(version),
         {sequence, ""} when sequence >= 0 <- Integer.parse(sequence) do
      execute_modeline_target(
        state,
        {:task_review_selection, action,
         {window, generation, offer, source, source_generation, version, sequence}}
      )
    else
      _mismatch -> state
    end
  end

  defp dispatch_action(state, {:execute_command, "copy_git_path:" <> target}) do
    panel = SidebarWorkflow.git_status_panel(state)

    with [panel_text, section_text, path] <- String.split(target, ":", parts: 3),
         {panel_id, ""} when panel_id > 0 <- Integer.parse(panel_text),
         {section, ""} when section in 0..3 <- Integer.parse(section_text),
         %Git.StatusEntry{path: ^path} <- GitStatusPanel.entry(panel, panel_id, path, section) do
      Commands.Helpers.force_clipboard_sync(state, path)
    else
      _stale -> state
    end
  end

  defp dispatch_action(state, {:execute_command, "tree_close:" <> target}) do
    with {generation, ""} <- Integer.parse(target),
         "file_tree" <- SidebarWorkflow.active_id(state),
         ^generation <- FileTreeState.presentation_generation(state.workspace.file_tree) do
      Commands.FileTree.dismiss(state)
    else
      _stale -> state
    end
  end

  defp dispatch_action(state, {:execute_command, "tree_empty_action:" <> target}) do
    file_tree = state.workspace.file_tree

    with [generation_text, action] <- String.split(target, ":", parts: 2),
         {generation, ""} <- Integer.parse(generation_text),
         "file_tree" <- SidebarWorkflow.active_id(state),
         ^generation <- FileTreeState.presentation_generation(file_tree),
         :empty <- FileTreeState.status(file_tree),
         {:ok, command} <- EmptyFolder.fetch_command(action) do
      Commands.execute(state, command)
    else
      _stale -> state
    end
  end

  defp dispatch_action(state, {:execute_command, "git_status_close:" <> target}) do
    with {panel_id, ""} when panel_id > 0 <- Integer.parse(target),
         %GitStatusPanel{id: ^panel_id} <- SidebarWorkflow.git_status_panel(state),
         "git_status" <- SidebarWorkflow.active_id(state) do
      SidebarWorkflow.close_git_status(state)
    else
      _stale -> state
    end
  end

  defp dispatch_action(state, {:execute_command, "git_status_toggle_section:" <> target}) do
    with %{shell_runtime: %{state: %{modal: :none}}} <- state,
         [panel_text, section_text] <- String.split(target, ":", parts: 2),
         {panel_id, ""} when panel_id > 0 <- Integer.parse(panel_text),
         {section, ""} when section in 0..3 <- Integer.parse(section_text),
         "git_status" <- SidebarWorkflow.active_id(state),
         %GitStatusPanel{entries: entries} <- git_panel_target(state, panel_id) do
      tui = SidebarWorkflow.git_status_tui_state(state) || TUIState.new()
      next = TUIState.toggle_section(tui, entries, section)

      if next == tui, do: state, else: SidebarWorkflow.replace_git_status_tui(state, next)
    else
      _stale -> state
    end
  end

  defp dispatch_action(state, {:execute_command, "git_status_discard_request:" <> target}) do
    with [panel_text, section_text, path] <- String.split(target, ":", parts: 3),
         {panel_id, ""} when panel_id > 0 <- Integer.parse(panel_text),
         {section, ""} when section in 0..3 <- Integer.parse(section_text) do
      GitDiscardConfirm.open(state, panel_id, path, section)
    else
      _stale -> state
    end
  end

  defp dispatch_action(state, {:execute_command, "git_status_clean_action:" <> target}) do
    with %{shell_runtime: %{state: %{modal: :none}}} <- state,
         [panel_text, action] <- String.split(target, ":", parts: 2),
         {panel_id, ""} when panel_id > 0 <- Integer.parse(panel_text),
         "git_status" <- SidebarWorkflow.active_id(state),
         %GitStatusPanel{entries: []} <- git_panel_target(state, panel_id),
         %{} = facts <- SidebarWorkflow.clean_tree_facts(state),
         command when is_atom(command) and not is_nil(command) <-
           Enum.find(CleanTree.commands(facts), &(Atom.to_string(&1) == action)) do
      normalize_command_result(Commands.GitStatus.run_step(state, command))
    else
      _stale -> state
    end
  end

  defp dispatch_action(state, {:execute_command, "notice_action:" <> _ = target}) do
    case NoticeWorkflow.presented_action(state, target) do
      nil -> state
      action -> dispatch_action(NoticeWorkflow.acknowledge(state), {:execute_command, action.id})
    end
  end

  defp dispatch_action(state, {:execute_command, "notice_details:" <> target}),
    do: NoticeWorkflow.inspect_presented(state, target)

  defp dispatch_action(state, {:execute_command, "inspect_modeline_notice:" <> target}),
    do: ModelineInspection.open_with_notice(state, target)

  defp dispatch_action(state, {:execute_command, name_str}) do
    execute_modeline_target(state, String.to_existing_atom(name_str))
  rescue
    ArgumentError ->
      Minga.Log.warning(:editor, "[execute_command] unrecognized command: #{name_str}")
      state
  end

  defp dispatch_action(state, {:git_stage_file, panel_id, path, section}) do
    git_entry_mutation(state, {panel_id, path, section}, false, :stage, "Staging", "Staged")
  end

  defp dispatch_action(state, {:git_unstage_file, panel_id, path, section}) do
    git_entry_mutation(state, {panel_id, path, section}, true, :unstage, "Unstaging", "Unstaged")
  end

  defp dispatch_action(state, {:git_discard_file, panel_id, path, section}) do
    git_entry_mutation(
      state,
      {panel_id, path, section},
      false,
      :discard,
      "Discarding",
      "Discarded"
    )
  end

  defp dispatch_action(state, {:git_push, panel_id}),
    do: remote_from_panel(state, panel_id, :push)

  defp dispatch_action(state, {:git_pull, panel_id}),
    do: remote_from_panel(state, panel_id, :pull)

  defp dispatch_action(state, {:git_fetch, panel_id}),
    do: remote_from_panel(state, panel_id, :fetch)

  defp dispatch_action(state, {:which_key_press, path, codepoint, modifiers}),
    do: MingaEditor.Input.WhichKey.press(state, path, codepoint, modifiers)

  defp dispatch_action(state, {:which_key_back, path}),
    do: MingaEditor.Input.WhichKey.back(state, path)

  defp dispatch_action(state, {:space_leader_gesture, gesture}) do
    MingaEditor.Input.CUA.SpaceLeader.handle_gesture(state, gesture)
  end

  defp dispatch_action(state, {:text_commit, origin, text}),
    do: MingaEditor.Input.TextCommit.handle(state, origin, text)

  defp dispatch_action(
         %{workspace: %{buffers: %{active: buf}}} = state,
         {:find_pasteboard_search, text, direction}
       )
       when is_pid(buf) do
    state =
      %{
        state
        | workspace:
            State.set_search(
              state.workspace,
              (&SearchData.record(&1, text, :forward)).(state.workspace.search)
            )
      }

    cmd = if direction == 1, do: :search_prev, else: :search_next
    MingaEditor.Commands.execute(state, cmd)
  end

  defp dispatch_action(state, {:scroll_to_line, window_id, generation, line}) do
    with_target(state, {:window, window_id, generation}, fn
      {:window, window} ->
        if rejecting_window?(state, window) do
          state
        else
          updated =
            BufferScroll.seek_line(
              state,
              window,
              max(line, 0),
              System.monotonic_time(:millisecond)
            )

          windows = Windows.replace_window(state.workspace.windows, window.id, updated)
          %{state | workspace: State.set_windows(state.workspace, windows)}
        end
    end)
  end

  defp dispatch_action(state, {:scroll_to_visual_rank, window_id, presentation_id, rank}) do
    current = state.workspace.windows

    with %Window{} = window <- Map.get(current.map, window_id),
         false <- rejecting_window?(state, window),
         {:ok, updated} <- BufferScroll.seek_resident(state, window, presentation_id, rank) do
      windows = Windows.set_map(current, Map.put(current.map, window_id, updated))
      %{state | workspace: State.set_windows(state.workspace, windows)}
    else
      _ -> state
    end
  end

  defp dispatch_action(state, {:fold_toggle_at_line, window_id, generation, line}) do
    target = {:window, window_id, generation}

    with_target(state, target, fn
      {:window, %Window{content: {:buffer, buffer}} = window} when is_pid(buffer) ->
        Commands.Folding.execute_at_line(state, window.id, line)

      _ ->
        reject_target(state, target, :target_mismatch)
    end)
  end

  defp dispatch_action(state, {:act_menu_action, offer, action}),
    do: MingaEditor.Shell.Traditional.ActMenuWorkflow.click(state, offer, action)

  defp dispatch_action(state, {:act_menu_action, offer, action, visible?}),
    do: MingaEditor.Shell.Traditional.ActMenuWorkflow.click(state, offer, action, visible?)

  defp dispatch_action(state, {:act_menu_key, offer, cp, mods, visible?}),
    do: MingaEditor.Input.ActMenu.presented_key(state, offer, cp, mods, visible?)

  defp dispatch_action(state, {:act_menu_filter_text, offer, text}),
    do: MingaEditor.Input.ActMenu.presented_text(state, offer, text)

  defp dispatch_action(state, {:review_ribbon_act, window, revision, head, anchor}),
    do:
      MingaEditor.Shell.Traditional.ActMenuWorkflow.open_ribbon(
        state,
        window,
        revision,
        head,
        anchor
      )

  defp dispatch_action(state, {:act_menu_target, target}),
    do: MingaEditor.Shell.Traditional.ActMenuWorkflow.open_target(state, target)

  defp dispatch_action(state, {:focus_window, 65_534, generation}),
    do: MingaEditor.Agent.PromptInput.focus_presentation(state, 65_534, generation)

  defp dispatch_action(state, {:focus_window, window_id, generation}) do
    with_target(state, {:window, window_id, generation}, fn {:window, window} ->
      case state |> Commands.FileTree.leave_focus() |> WindowFocus.focus_result(window.id) do
        {:ok, focused} ->
          focused
          |> SidebarWorkflow.leave_git_status_focus()
          |> MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.release()

        {:error, _reason} ->
          reject_target(state, {:window, window_id, generation}, :target_mismatch)
      end
    end)
  end

  defp dispatch_action(state, {:pane_row_fit, window_id, generation, rows}) when rows > 0 do
    with_target(state, {:window, window_id, generation}, fn {:window, window} ->
      case Map.get(Layout.get(state).window_layouts, window.id) do
        %{content: {_r, _c, cols, allocated_rows}} = win_layout
        when cols > 0 and allocated_rows > 0 ->
          label_visible? = Layout.pane_header_visible?(win_layout)
          measured_rows = min(rows, allocated_rows)

          updated =
            Window.report_row_fit(window, cols, allocated_rows, label_visible?, measured_rows)

          windows = Windows.replace_window(state.workspace.windows, window.id, updated)
          %{state | workspace: State.set_windows(state.workspace, windows)}

        _unlaid ->
          state
      end
    end)
  end

  defp dispatch_action(state, :cmd_copy) do
    execute_clipboard_edit(state, :cmd_copy)
  end

  defp dispatch_action(state, :cmd_cut) do
    execute_clipboard_edit(state, :cmd_cut)
  end

  defp dispatch_action(state, {:git_open_file, panel_id, path, section}) do
    panel = SidebarWorkflow.git_status_panel(state)

    with %Git.StatusEntry{} <- GitStatusPanel.entry(panel, panel_id, path, section),
         {:ok, abs_path} <- GitStatusPanel.absolute_path(panel, path) do
      state
      |> close_terminal_git_status()
      |> BufferRegistry.open_file_by_path(abs_path)
      |> SidebarWorkflow.leave_git_status_focus()
    else
      _ -> NoticeWorkflow.publish(state, "No git status entry for #{path}")
    end
  end

  defp dispatch_action(state, {:git_open_diff, panel_id, path, section}) do
    panel = SidebarWorkflow.git_status_panel(state)

    case GitStatusPanel.entry(panel, panel_id, path, section) do
      %Git.StatusEntry{} = entry -> open_git_diff_for_entry(state, panel, entry)
      nil -> NoticeWorkflow.publish(state, "No git diff entry for #{path}")
    end
  end

  defp dispatch_action(state, {:git_pull_and_retry, id}) do
    MingaEditor.Shell.Traditional.GitToastWorkflow.retry(state, id)
  end

  defp dispatch_action(state, {:picker_query_changed, generation, edit_seq, query}) do
    PickerUI.replace_query(state, generation, edit_seq, query)
  end

  defp dispatch_action(state, {:picker_fit, generation, rows}),
    do: PickerUI.report_fit(state, generation, rows)

  # ── GUI search toolbar actions ──────────────────────────────────────

  defp dispatch_action(state, {:search_focus, replace_mode}) do
    GuiSearchWorkflow.focus(state, replace_mode)
  end

  defp dispatch_action(state, {:search_query, session_id, edit_seq, query, flags}) do
    decoded = ProtocolGUI.decode_search_flags(flags)
    case_sensitive = decoded[:case_sensitive]
    whole_word = decoded[:whole_word]
    regex = decoded[:regex]

    GuiSearchWorkflow.replace_query(
      state,
      session_id,
      edit_seq,
      query,
      case_sensitive,
      whole_word,
      regex
    )
  end

  defp dispatch_action(state, :search_next), do: GuiSearchWorkflow.navigate(state, :forward)
  defp dispatch_action(state, :search_prev), do: GuiSearchWorkflow.navigate(state, :backward)

  defp dispatch_action(state, {:search_replace, replacement}),
    do: GuiSearchWorkflow.replace(state, replacement)

  defp dispatch_action(state, {:search_replace_all, replacement}),
    do: GuiSearchWorkflow.replace_all(state, replacement)

  defp dispatch_action(state, {:picker_item_activate, generation, activation_id}) do
    dispatch_action(
      state,
      %MingaEditor.Target{
        surface: :picker,
        intent: :activate_item,
        generation: generation,
        item_id: <<activation_id::32>>
      }
    )
  end

  defp dispatch_action(state, :search_dismiss) do
    GuiSearchWorkflow.dismiss(state)
  end

  defp dispatch_action(state, {:extension_action, _extension_id, _action, _payload} = action) do
    dispatch_to_active_shell(state, action)
  end

  # Float popup dismiss (#2338). A click outside the rendered float popup but
  # inside its overlay band routes here, the same dismiss intent the keyboard
  # quit key reaches (MingaEditor.Input.Popup). The float popup has two sources
  # (MingaEditor.RenderModel.UI.FloatPopupBuilder), so dismissal mirrors them:
  # an observatory inspection float clears via Observatory.inspect_process("")
  # (set_observatory_inspection nil); a :float popup window closes via the popup
  # lifecycle. Observatory inspection is checked first because it is the higher-
  # priority float source in the builder. With neither present this is a no-op.
  defp dispatch_action(state, :float_popup_dismiss) do
    dismiss_float_popup(state)
  end

  # Catch-all for unrecognized actions: log and return state unchanged.
  defp dispatch_action(state, action) do
    Minga.Log.warning(:editor, "[gui_action] unrecognized action: #{inspect(action)}")
    state
  end

  @spec execute_history_command(state(), :undo | :redo) :: state()
  defp execute_history_command(state, command) do
    execute_text_command(state, fn target ->
      target
      |> Commands.execute(command)
      |> normalize_command_result()
      |> CompletionHandling.dismiss()
      |> SignatureHelpWorkflow.dismiss()
    end)
  end

  @spec rejecting_window?(state(), Window.t()) :: boolean()
  defp rejecting_window?(state, %Window{content: {:buffer, buffer}}),
    do: InFileReview.rejecting_buffer?(state, buffer)

  defp rejecting_window?(_state, _window), do: false

  @spec execute_clipboard_edit(state(), :cmd_copy | :cmd_cut) :: state()
  defp execute_clipboard_edit(state, command) do
    execute_text_command(state, fn scoped ->
      buffer = scoped.workspace.buffers.active

      cond do
        InFileReview.rejecting_buffer?(scoped, buffer) ->
          NoticeWorkflow.publish(
            scoped,
            "Reject is writing this file. Try again when it finishes."
          )

        command == :cmd_cut ->
          execute_ordered_cut(scoped, buffer)

        true ->
          Commands.Editing.execute(scoped, command)
      end
    end)
  end

  @spec execute_ordered_cut(state(), pid() | nil) :: state()
  defp execute_ordered_cut(state, buffer) do
    case InFileReview.defer_reject_input(state, buffer, {:command, buffer, :cmd_cut}) do
      {:held, state} -> state
      :independent -> Commands.Editing.execute(state, :cmd_cut)
    end
  end

  @spec execute_text_command(state(), (state() -> state())) :: state()
  defp execute_text_command(state, operation) do
    case MingaEditor.FocusOwner.buffer_edit_target(state) do
      :document -> operation.(state)
      :composer -> MingaEditor.Input.AgentPanel.with_prompt_buffer(state, operation)
      :none -> state
    end
  end

  @spec dispatch_to_active_shell(EditorState.t(), term()) :: EditorState.t()
  defp dispatch_to_active_shell(state, action) do
    state = MingaEditor.Shell.Workflow.ensure_available(state)
    shell = MingaEditor.Shell.Runtime.module(state.shell_runtime)

    {runtime, workspace} =
      MingaEditor.Shell.Runtime.route_gui_action(
        state.shell_runtime,
        state.workspace,
        action
      )

    state = %{state | shell_runtime: runtime, workspace: workspace}
    after_shell_gui_action(state, shell, action)
  end

  @spec after_shell_gui_action(EditorState.t(), module(), term()) :: EditorState.t()
  defp after_shell_gui_action(state, shell, action) do
    if function_exported?(shell, :after_gui_action, 2) do
      shell.after_gui_action(state, action)
    else
      state
    end
  end

  # ── Git panel action helpers ────────────────────────────────────────

  @spec commit_pending_msg(boolean()) :: String.t()
  defp commit_pending_msg(true), do: "Amending…"
  defp commit_pending_msg(false), do: "Committing…"

  @spec remote_from_panel(state(), GitStatusPanel.id(), :push | :pull | :fetch) :: state()
  defp remote_from_panel(state, panel_id, operation) do
    case git_panel_target(state, panel_id) do
      %GitStatusPanel{git_root: root} ->
        ExtensionEventWorkflow.dispatch(
          state,
          {:editor_action, :git_status_remote, {root, operation}}
        )

      nil ->
        NoticeWorkflow.publish(state, "Git status target is no longer available")
    end
  end

  @spec open_git_diff_for_entry(state(), GitStatusPanel.t(), Git.StatusEntry.t()) :: state()
  defp open_git_diff_for_entry(state, %GitStatusPanel{git_root: git_root} = panel, entry) do
    case GitStatusPanel.absolute_path(panel, entry.path) do
      {:ok, abs_path} ->
        arguments =
          {git_root, Path.relative_to(abs_path, git_root), abs_path, entry.status, entry.staged}

        state
        |> close_terminal_git_status()
        |> SidebarWorkflow.leave_git_status_focus()
        |> ExtensionEventWorkflow.dispatch({:editor_action, :open_git_diff_for_path, arguments})

      :error ->
        NoticeWorkflow.publish(state, "Invalid git diff entry path: #{entry.path}")
    end
  end

  @spec close_terminal_git_status(state()) :: state()
  defp close_terminal_git_status(%{frontend: %{backend: :tui}} = state),
    do: SidebarWorkflow.close_git_status(state)

  defp close_terminal_git_status(state), do: state

  @spec git_entry_mutation(
          state(),
          {GitStatusPanel.id(), String.t(), 0..3},
          boolean(),
          GitMutation.operation(),
          String.t(),
          String.t()
        ) :: state()
  defp git_entry_mutation(state, {panel_id, path, section}, staged?, operation, pending, success) do
    panel = SidebarWorkflow.git_status_panel(state)

    with %GitStatusPanel{git_root: root, entry_base_path: base} when is_binary(root) <- panel,
         %Git.StatusEntry{staged: ^staged?} <-
           GitStatusPanel.entry(panel, panel_id, path, section) do
      identity = MingaEditor.GitRepositoryIdentity.new(root, base || root)

      enqueue_git_action(
        state,
        "#{pending} #{path}…",
        operation,
        "#{success} #{path}",
        [path: path],
        GitRepositoryResolver,
        identity
      )
    else
      _ -> NoticeWorkflow.publish(state, "Git status target is no longer available")
    end
  end

  @spec git_panel_mutation(
          state(),
          GitStatusPanel.id(),
          GitMutation.operation(),
          String.t(),
          String.t(),
          keyword()
        ) :: state()
  defp git_panel_mutation(state, panel_id, operation, pending_msg, success_msg, opts) do
    case git_panel_target(state, panel_id) do
      %GitStatusPanel{git_root: root, entry_base_path: base} ->
        identity = MingaEditor.GitRepositoryIdentity.new(root, base || root)

        {resolver, input} =
          Keyword.get(opts, :git_root_resolver, {GitRepositoryResolver, identity})

        enqueue_git_action(state, pending_msg, operation, success_msg, opts, resolver, input)

      nil ->
        NoticeWorkflow.publish(state, "Git status target is no longer available")
    end
  end

  @spec git_panel_target(state(), GitStatusPanel.id()) :: GitStatusPanel.t() | nil
  defp git_panel_target(state, panel_id) do
    case SidebarWorkflow.git_status_panel(state) do
      %GitStatusPanel{id: ^panel_id, repo_state: :normal, git_root: root} = panel
      when is_binary(root) ->
        panel

      _ ->
        nil
    end
  end

  @spec enqueue_git_action(
          state(),
          String.t(),
          GitMutation.operation(),
          String.t(),
          keyword(),
          module(),
          term()
        ) :: state()
  defp enqueue_git_action(
         state,
         pending_msg,
         operation,
         success_msg,
         opts,
         resolver,
         resolver_input
       ) do
    request_opts =
      opts
      |> Keyword.put(:pending_message, pending_msg)
      |> Keyword.put(:success_message, success_msg)
      |> Keyword.put(:resolver, resolver)
      |> Keyword.put(:resolver_input, resolver_input)

    resource =
      "git:" <>
        Atom.to_string(operation) <> ":" <> to_string(Keyword.get(opts, :path, "repository"))

    {operation_feedback, feedback_operation} =
      OperationFeedback.start(
        state.feedback.operation_feedback,
        git_operation_kind(operation),
        resource,
        pending_msg,
        replace?: false
      )

    state = %{
      state
      | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)
    }

    schedule_git_action(state, operation, feedback_operation.id, request_opts)
  end

  @spec schedule_git_action(state(), GitMutation.operation(), Operation.id(), keyword()) ::
          state()
  defp schedule_git_action(%{effect_scheduler: nil} = state, _operation, operation_id, _opts) do
    %{
      state
      | feedback:
          Feedback.accept_operation_feedback(
            state.feedback,
            OperationFeedback.finish(
              state.feedback.operation_feedback,
              operation_id,
              :error,
              "Git scheduler unavailable"
            )
          )
    }
  end

  defp schedule_git_action(state, operation, operation_id, request_opts) do
    request =
      GitMutationAdmission.request(
        state.effect_scheduler,
        operation,
        operation_id,
        request_opts
      )

    case EffectScheduler.schedule(state.effect_scheduler, request) do
      {:ok, _request_id, _disposition} ->
        state

      {:error, reason} ->
        %{
          state
          | feedback:
              Feedback.accept_operation_feedback(
                state.feedback,
                OperationFeedback.finish(
                  state.feedback.operation_feedback,
                  operation_id,
                  :error,
                  git_admission_error_message(reason)
                )
              )
        }
    end
  end

  @spec git_operation_kind(GitMutation.operation()) :: Operation.kind()
  defp git_operation_kind(:stage), do: :git_stage
  defp git_operation_kind(:unstage), do: :git_unstage
  defp git_operation_kind(:discard), do: :git_discard
  defp git_operation_kind(:stage_all), do: :git_stage_all
  defp git_operation_kind(:unstage_all), do: :git_unstage_all
  defp git_operation_kind(:commit), do: :git_commit

  @spec git_admission_error_message(EffectScheduler.admission_error()) :: String.t()
  defp git_admission_error_message(:queue_full), do: "Git action queue is full"
  defp git_admission_error_message(:scheduler_full), do: "Git effect scheduler is full"
  defp git_admission_error_message(reason), do: "Git action not scheduled: #{reason}"

  # All identity failures share one log and authoritative render reset.
  @spec with_target(state(), Target.target(), (Target.resolved() -> state())) :: state()
  defp with_target(state, target, apply_target) do
    case Target.resolve(state, target) do
      {:ok, resolved} -> apply_target.(resolved)
      {:error, reason} -> reject_target(state, target, reason)
    end
  end

  @spec apply_semantic_target(state(), Target.t(), atom(), Target.resolved()) :: state()
  defp apply_semantic_target(state, %Target{} = _target, :accept, {:completion, completion}) do
    state
    |> MingaEditor.Shell.Traditional.ModalWorkflow.update_completion(fn _ -> completion end)
    |> MingaEditor.do_accept_completion(completion)
  end

  defp apply_semantic_target(
         state,
         %Target{} = _target,
         :activate_item,
         {:picker_item, index, item}
       ) do
    case PickerUI.activate_item(state, index, item) do
      {next, {:execute_command, command}} -> MingaEditor.dispatch_command(next, command)
      next -> next
    end
  end

  defp apply_semantic_target(state, %Target{}, :dismiss, :picker_dismissal),
    do: PickerUI.cancel(state)

  defp apply_semantic_target(state, %Target{}, :accept, {:prompt, generation, id}),
    do: MingaEditor.PromptUI.activate(state, generation, id)

  defp apply_semantic_target(state, %Target{}, :accept, {:quit_prompt, choice}),
    do: Commands.execute(state, MingaEditor.State.QuitPrompt.command(choice))

  defp apply_semantic_target(state, %Target{} = _target, :accept, {:command_completion, label}) do
    mode_state = CommandState.replace_input(state.workspace.editing.mode_state, label)

    state
    |> set_vim_mode_state(mode_state)
    |> MingaEditor.KeyDispatch.refresh_command_completion()
  end

  defp apply_semantic_target(state, %Target{}, :accept, {:agent_prompt_completion, index}),
    do: AgentSubStates.accept_completion_at(state, index)

  defp apply_semantic_target(state, %Target{}, :navigate, {:timeline_entry, path, entry}),
    do: Commands.EditTimeline.navigate_to_entry(state, path, entry)

  defp apply_semantic_target(state, %Target{}, :review_file, {:timeline_file, _generation, path}),
    do: Commands.EditTimeline.review_file(state, path)

  defp apply_semantic_target(state, %Target{}, intent, {:file_tree, tree, entry})
       when intent in [:new_file, :new_folder],
       do: Commands.FileTree.new_entry_at(state, tree, entry, intent)

  defp apply_semantic_target(state, %Target{}, intent, {:file_tree, tree, %{} = entry})
       when intent in [:primary, :toggle],
       do: Commands.FileTree.activate_entry(state, tree, entry, intent)

  defp apply_semantic_target(
         state,
         %Target{} = _target,
         :open_in_split,
         {:file_tree, _tree, %{dir?: false, path: path}}
       ) do
    state
    |> unfocus_file_tree_for_split()
    |> Commands.Movement.execute(:split_vertical)
    |> Commands.Movement.execute(:window_right)
    |> BufferRegistry.open_path_in_focused_window(path)
  end

  defp apply_semantic_target(state, %Target{}, :delete, {:file_tree, _tree, %{} = entry}),
    do: Commands.FileTree.delete_entry(state, entry)

  defp apply_semantic_target(state, %Target{}, :rename, {:file_tree, tree, %{} = entry}),
    do: Commands.FileTree.rename_entry(state, tree, entry)

  defp apply_semantic_target(state, %Target{}, :duplicate, {:file_tree, _tree, %{} = entry}),
    do: Commands.FileTree.duplicate_entry(state, entry)

  defp apply_semantic_target(state, %Target{} = target, _intent, _resolved),
    do: reject_target(state, target, :target_mismatch)

  @spec reject_target(state(), Target.target(), Target.reason()) :: state()
  defp reject_target(state, {:window, id, generation}, reason),
    do: reject_semantic_activation(state, :window, {generation, id}, reason)

  defp reject_target(
         state,
         %Target{surface: surface, generation: generation, item_id: id},
         reason
       ),
       do: reject_semantic_activation(state, surface, {generation, id}, reason)

  @spec reject_semantic_activation(
          state(),
          atom(),
          {non_neg_integer() | nil, term()},
          Target.reason()
        ) :: state()
  defp reject_semantic_activation(state, surface, {generation, id}, reason) do
    Minga.Log.warning(
      :editor,
      "Rejected semantic activation surface=#{surface} generation=#{inspect(generation)} id=#{inspect(id)} reason=#{reason}"
    )

    EditorState.reset_frontend_render_state(state)
  end

  # ── File tree helpers ──────────────────────────────────────────────

  # The frontend says where files landed and the BEAM decides what the drop means: on the
  # conversation it attaches images to the composer, anywhere else it opens the files.
  @spec drop_files(
          state(),
          non_neg_integer(),
          ProtocolGUI.drop_target(),
          [String.t(), ...]
        ) :: state()
  defp drop_files(state, drop_id, :transcript, paths),
    do: MingaEditor.Agent.ImageAttach.drop(state, drop_id, paths, :cursor)

  defp drop_files(state, drop_id, {:text, %{window_id: 65_534} = position}, paths) do
    case MingaEditor.Agent.PromptInput.composer_position(state, position) do
      {:ok, _buffer, at} ->
        MingaEditor.Agent.ImageAttach.drop(state, drop_id, paths, at)

      :error ->
        announcement = "The draft position changed. Drop the files again."

        :ok =
          MingaEditor.Frontend.send_drop_result(state.frontend, drop_id, :refused, announcement)

        MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, announcement)
    end
  end

  # The answer says what actually opened, so VoiceOver never reports a file the notice says failed.
  defp drop_files(state, drop_id, {:text, _position}, paths) do
    {state, opened, failed} =
      Enum.reduce(paths, {state, [], []}, fn path, {state, opened, failed} ->
        case open_dropped_path(state, path) do
          {:ok, state} -> {state, [path | opened], failed}
          :error -> {state, opened, [path | failed]}
        end
      end)

    {outcome, announcement} = dropped_paths_answer(Enum.reverse(opened), Enum.reverse(failed))

    state =
      if failed == [],
        do: state,
        else: MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, announcement)

    :ok = MingaEditor.Frontend.send_drop_result(state.frontend, drop_id, outcome, announcement)
    state
  end

  @spec open_dropped_path(state(), String.t()) :: {:ok, state()} | :error
  defp open_dropped_path(state, path) do
    if File.dir?(path) do
      {:ok, open_dropped_directory(state, path)}
    else
      case BufferRegistry.open_file_by_path_result(state, path) do
        {:ok, state} -> {:ok, state}
        {:error, _reason} -> :error
      end
    end
  end

  @spec dropped_paths_answer([String.t()], [String.t()]) :: {:opened | :refused, String.t()}
  defp dropped_paths_answer([], [path]), do: {:refused, "Could not open #{path}"}
  defp dropped_paths_answer([], failed), do: {:refused, "Could not open #{length(failed)} files"}
  defp dropped_paths_answer([path], []), do: {:opened, "Opened #{Path.basename(path)}"}
  defp dropped_paths_answer(opened, []), do: {:opened, "Opened #{length(opened)} files"}

  defp dropped_paths_answer(opened, failed),
    do:
      {:opened,
       "Opened #{length(opened)} files · could not open #{Enum.map_join(failed, ", ", &Path.basename/1)}"}

  @spec open_dropped_directory(state(), String.t()) :: state()
  defp open_dropped_directory(state, dir_path) do
    case Minga.Project.Root.directory(dir_path) do
      {:ok, root} -> activate_dropped_directory(state, root)
      {:error, _reason} -> state
    end
  end

  @spec activate_dropped_directory(state(), Minga.Project.Root.t()) :: state()
  defp activate_dropped_directory(state, root) do
    case Minga.Project.activate(state.interaction.project_server, root) do
      {:ok, %Minga.Project.WorkspaceSnapshot{root: installed_root}} ->
        state
        |> FileTreeFreshness.update_project_root(installed_root.path)
        |> PickerUI.open(MingaEditor.UI.Picker.FileSource, %{project_root: installed_root})

      {:error, _reason} ->
        state
    end
  end

  @spec unfocus_file_tree_for_split(state()) :: state()
  defp unfocus_file_tree_for_split(state) do
    file_tree = MingaEditor.State.FileTree.unfocus(state.workspace.file_tree)

    workspace =
      state.workspace
      |> State.set_file_tree(file_tree)
      |> State.set_keymap_scope(:editor)

    %{state | workspace: workspace}
  end

  # ── Volume unmount helpers ─────────────────────────────────────────

  # A volume is about to unmount. Protect any open buffers living under that
  # mount point: best-effort save dirty buffers so unsaved work is not lost,
  # then mark every affected buffer read-only so later edits and writes to the
  # now-stale path are rejected instead of failing silently.
  @spec handle_volume_will_unmount(state(), String.t()) :: state()
  defp handle_volume_will_unmount(state, volume_path) do
    prefix = normalize_volume_prefix(volume_path)

    case buffers_under_prefix(prefix) do
      [] ->
        Minga.Log.info(:editor, "Volume will unmount (#{volume_path}); no open buffers affected")
        state

      pids ->
        saved = save_and_disconnect_buffers(pids)

        Minga.Log.info(
          :editor,
          "Volume will unmount (#{volume_path}); disconnected #{Enum.count(pids)} buffer(s), saved #{saved}"
        )

        NoticeWorkflow.publish(
          state,
          "Volume unmounted: saved #{saved} and disconnected #{Enum.count(pids)} buffer(s) under #{volume_path}"
        )
    end
  end

  # Mount paths arrive without a trailing slash (e.g. "/Volumes/USB"). Append one
  # so prefix matching does not treat "/Volumes/USB2" as living under "/Volumes/USB".
  @spec normalize_volume_prefix(String.t()) :: String.t()
  defp normalize_volume_prefix(volume_path) do
    expanded = Path.expand(volume_path)
    if String.ends_with?(expanded, "/"), do: expanded, else: expanded <> "/"
  end

  # All live, file-backed buffer pids whose absolute path lives under the prefix.
  @spec buffers_under_prefix(String.t()) :: [pid()]
  defp buffers_under_prefix(prefix) do
    Minga.Buffer.Registry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.filter(&buffer_under_prefix?(&1, prefix))
  end

  @spec buffer_under_prefix?(pid(), String.t()) :: boolean()
  defp buffer_under_prefix?(pid, prefix) do
    Process.alive?(pid) and
      Buffer.buffer_type(pid) == :file and
      case Buffer.file_path(pid) do
        path when is_binary(path) -> String.starts_with?(path, prefix)
        _ -> false
      end
  catch
    :exit, _ -> false
  end

  # Best-effort save each dirty buffer, then mark every buffer read-only so the
  # stale path can no longer be written. Returns the count of buffers saved.
  @spec save_and_disconnect_buffers([pid()]) :: non_neg_integer()
  defp save_and_disconnect_buffers(pids) do
    Enum.reduce(pids, 0, fn pid, saved -> save_and_disconnect_buffer(pid, saved) end)
  end

  @spec save_and_disconnect_buffer(pid(), non_neg_integer()) :: non_neg_integer()
  defp save_and_disconnect_buffer(pid, saved) do
    saved = if Buffer.dirty?(pid) and Buffer.save(pid) == :ok, do: saved + 1, else: saved
    Buffer.set_read_only(pid, true)
    saved
  catch
    :exit, _ -> saved
  end

  # ── Git repo helpers ───────────────────────────────────────────────

  @spec refresh_current_git_repo() :: :ok
  defp refresh_current_git_repo do
    case MingaEditor.resolve_git_root() do
      nil -> :ok
      git_root -> MingaEditor.refresh_git_repo(git_root)
    end
  end

  # ── Vim mode state helper ──────────────────────────────────────────

  @spec set_vim_mode_state(state(), term()) :: state()
  defp set_vim_mode_state(state, new_ms) do
    %{
      state
      | workspace:
          State.set_editing(
            state.workspace,
            (&VimState.set_mode_state(&1, new_ms)).(state.workspace.editing)
          )
    }
  end

  @spec normalize_command_result(state() | {state(), term()}) :: state()
  defp normalize_command_result({new_state, _action}), do: new_state
  defp normalize_command_result(new_state), do: new_state

  # Dismisses whichever float popup source is live (#2338), mirroring the two
  # sources FloatPopupBuilder reads. Observatory inspection takes precedence
  # (the builder checks it first); otherwise close the :float popup window via
  # the popup lifecycle. Returns state unchanged when neither is present.
  @spec current_float_popup_offer(state()) :: pos_integer() | nil
  defp current_float_popup_offer(state) do
    inspection =
      case SidebarWorkflow.observatory(state) do
        %ObservatoryState{} = observatory -> ObservatoryState.inspection(observatory)
        nil -> nil
      end

    case inspection do
      %{visible: true} = insp ->
        Map.get(insp, :offer_id) || 1

      _hidden ->
        case find_float_popup_window_meta(state) do
          nil -> nil
          meta -> Map.get(meta, :offer_id) || 1
        end
    end
  end

  @spec find_float_popup_window_meta(state()) :: MingaEditor.UI.Popup.Active.t() | nil
  defp find_float_popup_window_meta(%{workspace: %{windows: %{map: map}}}) when is_map(map) do
    Enum.find_value(map, fn
      {_id,
       %{
         popup_meta:
           %MingaEditor.UI.Popup.Active{
             rule: %Minga.Popup.Rule{display: :float}
           } = meta
       }} ->
        meta

      _ ->
        nil
    end)
  end

  defp find_float_popup_window_meta(_state), do: nil

  @spec find_extension_panel_by_offer(state(), pos_integer()) :: String.t() | nil
  defp find_extension_panel_by_offer(state, offer) do
    surfaces = MingaEditor.State.ExtensionSurfaces.of(state)

    MingaEditor.RenderModel.UI.ExtensionPanelBuilder.build(
      surfaces.extension_panel_registry,
      surfaces.agent_semantic_ui_registry
    )
    |> Map.fetch!(:panels)
    |> Enum.find_value(fn panel ->
      card_id =
        Minga.RenderModel.UI.PopoverCard.extension_panel_card_id(panel.extension, panel.panel_id)

      if panel.visible? and card_id == offer, do: panel.extension
    end)
  end

  @spec dismiss_float_popup(state()) :: state()
  defp dismiss_float_popup(state) do
    case SidebarWorkflow.observatory(state) do
      %ObservatoryState{} = observatory ->
        dismiss_float_popup(state, ObservatoryState.inspection(observatory))

      nil ->
        dismiss_window_popup(state)
    end
  end

  @spec dismiss_float_popup(state(), MingaEditor.Observatory.Inspection.t() | nil) :: state()
  defp dismiss_float_popup(state, %{visible: true}), do: Observatory.inspect_process(state, "")
  defp dismiss_float_popup(state, _inspection), do: dismiss_window_popup(state)

  @spec dismiss_window_popup(state()) :: state()
  defp dismiss_window_popup(state) do
    case find_float_popup_window_id(state) do
      nil -> state
      window_id -> PopupLifecycle.close_popup(state, window_id)
    end
  end

  @spec find_float_popup_window_id(state()) :: Window.id() | nil
  defp find_float_popup_window_id(%{workspace: %{windows: %{map: map}}}) when is_map(map) do
    Enum.find_value(map, fn
      {id,
       %{
         popup_meta: %MingaEditor.UI.Popup.Active{
           rule: %Minga.Popup.Rule{display: :float}
         }
       }} ->
        id

      _ ->
        nil
    end)
  end

  defp find_float_popup_window_id(_state), do: nil

  @spec validate_presented_review_owner(state(), pid(), String.t()) :: :ok | :stale
  defp validate_presented_review_owner(%{workspace: %{buffers: %{active: buffer}}}, buffer, owner) do
    if List.to_string(:erlang.pid_to_list(buffer)) == owner, do: :ok, else: :stale
  end

  defp validate_presented_review_owner(_state, _buffer, _owner), do: :stale

  @spec task_review_modeline_command(String.t()) :: :task_review_next | :diagnostics_list | nil
  defp task_review_modeline_command("task_review_next"), do: :task_review_next
  defp task_review_modeline_command("diagnostics_list"), do: :diagnostics_list
  defp task_review_modeline_command(_unknown), do: nil

  @spec route_panel_action_to_extension(state(), String.t(), atom() | String.t(), map()) ::
          state()
  defp route_panel_action_to_extension(state, ext_name, action_name, context) do
    case SemanticUIRegistry.dispatch_panel_action(state, ext_name, action_name, context) do
      {:ok, state} -> state
      :error -> route_legacy_panel_action_to_extension(state, ext_name, action_name, context)
    end
  end

  @spec route_legacy_panel_action_to_extension(state(), String.t(), atom() | String.t(), map()) ::
          state()
  defp route_legacy_panel_action_to_extension(state, ext_name, action_name, context) do
    ext_atom = String.to_existing_atom(ext_name)
    action_atom = legacy_panel_action_name(action_name)

    case Minga.Extension.Registry.get(Minga.Extension.Registry, ext_atom) do
      {:ok, %{pid: pid}} when is_pid(pid) ->
        send(pid, {:panel_action, action_atom, context})
        state

      _ ->
        extension_panel_action_unavailable(state, ext_name, action_name)
    end
  rescue
    ArgumentError -> extension_panel_action_unavailable(state, ext_name, action_name)
  end

  @spec legacy_panel_action_name(atom() | String.t()) :: atom()
  defp legacy_panel_action_name(action_name) when is_atom(action_name), do: action_name

  defp legacy_panel_action_name(action_name) when is_binary(action_name),
    do: String.to_existing_atom(action_name)

  @spec extension_panel_action_unavailable(state(), String.t(), atom() | String.t()) :: state()
  defp extension_panel_action_unavailable(state, ext_name, action_name) do
    Minga.Log.warning(
      :editor,
      "Extension panel action ignored: #{ext_name}/#{action_name} unavailable"
    )

    NoticeWorkflow.publish(
      state,
      "Extension panel action unavailable"
    )
  end

  @output_unit_actions %{
    "close" => :close,
    "reset_filters" => :reset_filters,
    "follow_latest" => :latest,
    "open_query" => :open_query,
    "open_levels" => :open_levels,
    "open_subsystems" => :open_subsystems
  }

  defp dispatch_onboarding_surface_action(state, "next", 0), do: Commands.Onboarding.next(state)
  defp dispatch_onboarding_surface_action(state, "back", 0), do: Commands.Onboarding.back(state)

  defp dispatch_onboarding_surface_action(state, "finish", 0),
    do: Commands.Onboarding.finish(state, async?: true)

  defp dispatch_onboarding_surface_action(state, "skip", 0), do: Commands.Onboarding.skip(state)

  defp dispatch_onboarding_surface_action(state, "cancel", 0),
    do: Commands.Onboarding.cancel(state)

  defp dispatch_onboarding_surface_action(state, "set_editing_model", 0),
    do: Commands.Onboarding.set_editing_model(state, :vim)

  defp dispatch_onboarding_surface_action(state, "set_editing_model", 1),
    do: Commands.Onboarding.set_editing_model(state, :cua)

  defp dispatch_onboarding_surface_action(state, "custom_font_focus", 0),
    do: Commands.Onboarding.set_custom_font_focus(state, false)

  defp dispatch_onboarding_surface_action(state, "custom_font_focus", 1),
    do: Commands.Onboarding.set_custom_font_focus(state, true)

  defp dispatch_onboarding_surface_action(state, "set_font_size", size) when size in 0..255,
    do: Commands.Onboarding.set_font_size(state, size)

  defp dispatch_onboarding_surface_action(state, "set_font_ligatures", 0),
    do: Commands.Onboarding.set_font_ligatures(state, false)

  defp dispatch_onboarding_surface_action(state, "set_font_ligatures", 1),
    do: Commands.Onboarding.set_font_ligatures(state, true)

  defp dispatch_onboarding_surface_action(state, "copy_config_preview", 0),
    do: Commands.Onboarding.copy_config_preview(state)

  defp dispatch_onboarding_surface_action(state, "set_mcp_server", mode) when mode in 0..2,
    do: Commands.Onboarding.set_mcp_server(state, mode)

  defp dispatch_onboarding_surface_action(state, "remote_host_focus", 0),
    do: Commands.Onboarding.remote_host_focus(state, false)

  defp dispatch_onboarding_surface_action(state, "remote_host_focus", 1),
    do: Commands.Onboarding.remote_host_focus(state, true)

  defp dispatch_onboarding_surface_action(state, "remote_host_add", 0),
    do: Commands.Onboarding.remote_host_add(state)

  defp dispatch_onboarding_surface_action(state, _action_id, _row_id), do: state

  defp output_surface_action(action_id, 0), do: Map.get(@output_unit_actions, action_id)
  defp output_surface_action("visit", row) when row > 0, do: {:visit, row}
  defp output_surface_action("select", row) when row > 0, do: {:select, row}
  defp output_surface_action("toggle_level", index) when index in 0..3, do: {:toggle_level, index}

  defp output_surface_action("toggle_subsystem", index) when index in 0..7,
    do: {:toggle_subsystem, index}

  defp output_surface_action("resize", percent) when percent in 10..60, do: {:resize, percent}
  defp output_surface_action(_action_id, _row_id), do: nil

  @spec handle_edit_timeline_surface_action(
          state(),
          MingaEditor.Agent.EditTimeline.t(),
          binary(),
          non_neg_integer()
        ) :: state()
  defp handle_edit_timeline_surface_action(state, _timeline, "browse_files", 0),
    do: Commands.EditTimeline.execute(state, :timeline_browse_files)

  defp handle_edit_timeline_surface_action(state, timeline, action_id, row_id)
       when action_id in ["review_file", "visit"] and row_id > 0 do
    case Enum.at(MingaEditor.Agent.EditTimeline.file_summaries(timeline), row_id - 1) do
      %{path: path} -> Commands.EditTimeline.review_file(state, path)
      nil -> state
    end
  end

  defp handle_edit_timeline_surface_action(state, _timeline, _action_id, _row_id), do: state

  @spec dispatch_extension_sidebar_action(
          state(),
          pos_integer(),
          binary(),
          non_neg_integer(),
          map()
        ) :: state()
  defp dispatch_extension_sidebar_action(state, offer, "close", 0, _extra) do
    table = Sidebar.table_for(state)

    with %{} = entry <- Sidebar.find_by_offer(table, offer),
         :ok <- Sidebar.close_by_offer(table, offer) do
      notify_sidebar_closed(state, entry)
    else
      _ -> state
    end
  end

  defp dispatch_extension_sidebar_action(state, offer, action_id, row_id, extra) do
    table = Sidebar.table_for(state)

    case Sidebar.find_by_offer(table, offer) do
      nil ->
        state

      entry ->
        context =
          extra
          |> Map.put(:row_id, row_id)
          |> put_extension_sidebar_row_key(entry, row_id)

        Sidebar.dispatch_action_for_entry(state, entry, action_id, context)
    end
  end

  @spec notify_sidebar_closed(state(), Sidebar.entry()) :: state()
  defp notify_sidebar_closed(state, %{action_handler: nil}), do: state

  defp notify_sidebar_closed(state, %{notify_on_close?: true} = entry),
    do: Sidebar.dispatch_action_for_entry(state, entry, "close", %{row_id: 0})

  defp notify_sidebar_closed(state, _entry), do: state

  @spec put_extension_sidebar_row_key(
          map(),
          Sidebar.entry(),
          non_neg_integer()
        ) :: map()
  defp put_extension_sidebar_row_key(context, entry, row_id) when row_id > 0 do
    case Enum.at(entry.snapshot.rows, row_id - 1) do
      %{id: key} -> Map.put(context, :item_id, key)
      _ -> context
    end
  end

  defp put_extension_sidebar_row_key(context, _entry, _row_id), do: context
end
