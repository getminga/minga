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
  alias MingaEditor.Shell.Traditional.SnapshotDrawer
  alias MingaEditor.Shell.Traditional.HoverPopupWorkflow
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.InstallOutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.McpPopoverWorkflow
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.QuickfixDrawerWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.ModelineInspection
  alias MingaEditor.Shell.Traditional.Observatory, as: ObservatoryState
  alias MingaEditor.Shell.Traditional.SidebarWorkflow
  alias MingaEditor.Shell.Traditional.SignatureHelpWorkflow
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias Minga.FileWatcher
  alias Minga.LSP.SyncServer, as: LspSyncServer

  alias MingaEditor.Extension.PanelOffers
  alias MingaEditor.Agent.UIState
  alias MingaEditor.CompletionHandling
  alias MingaEditor.GuiSearchWorkflow
  alias MingaEditor.FileTree.EmptyFolder
  alias MingaEditor.FileTree.Freshness, as: FileTreeFreshness
  alias MingaEditor.Commands
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Commands.AgentSubStates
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
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.Launchpad
  alias MingaEditor.State.Onboarding
  alias MingaEditor.State.Search, as: SearchData
  alias MingaEditor.State.Windows

  alias MingaEditor.Handlers.GuiActionHandler.Admission
  alias MingaEditor.Input.CUA.SpaceLeader
  alias MingaEditor.Input.SnapshotDrawer, as: InputSnapshotDrawer
  alias MingaEditor.Input.SnapshotDrawer.KeyBinding

  alias MingaAgent.Session, as: AgentSession

  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Frontend.Protocol.GUI, as: ProtocolGUI
  alias MingaEditor.Startup

  @typedoc "Editor state (re-exported for brevity)."
  @type state :: EditorState.t()

  # ── Public entry point ───────────────────────────────────────────────

  require Admission

  @doc "Classifies frontend observations and service replies, not user commands."
  defguard is_service_action(action) when Admission.is_service_action(action)

  @doc """
  Dispatches a GUI action to the appropriate handler clause.

  Returns the updated editor state. Unrecognized actions are logged and
  the state is returned unchanged.
  """
  @spec dispatch(
          state(),
          Protocol.GUI.gui_action()
          | {:space_leader_gesture, SpaceLeader.admitted_gesture()}
          | {:witnessed, KeyBinding.displayed(), Protocol.GUI.gui_action()},
          keyword()
        ) :: state()
  def dispatch(state, action, opts \\ [])

  def dispatch(state, action, _opts) do
    if Admission.admits?(state, action) do
      dispatch_witnessed_action(state, action)
    else
      refuse_covered_drop(state, action)
    end
  end

  @spec dispatch_witnessed_action(state(), term()) :: state()
  defp dispatch_witnessed_action(state, {:witnessed, witness, action})
       when witness in [:legacy, :unowned] do
    dispatch_action(state, action)
  end

  defp dispatch_witnessed_action(state, {:witnessed, :unknown, {:space_leader_gesture, :cancel}}) do
    SpaceLeader.clear_held_space(state)
  end

  defp dispatch_witnessed_action(state, {:witnessed, :unknown, {:space_leader_gesture, _gesture}}) do
    state
    |> SpaceLeader.clear_held_space()
    |> NoticeWorkflow.publish("Key not accepted yet; waiting for display focus after restart")
  end

  defp dispatch_witnessed_action(state, {:witnessed, :unknown, _action}) do
    NoticeWorkflow.publish(
      state,
      "Key not accepted yet; waiting for display focus after restart"
    )
  end

  defp dispatch_witnessed_action(
         state,
         {:witnessed, %KeyBinding{offer: offer}, {:space_leader_gesture, gesture} = action}
       ) do
    cond do
      InputSnapshotDrawer.focused_offer?(state, offer) ->
        dispatch_action(state, action)

      gesture == :cancel ->
        SpaceLeader.clear_held_space(state)

      true ->
        state
        |> SpaceLeader.clear_held_space()
        |> NoticeWorkflow.publish("Key not accepted; its drawer is no longer open")
    end
  end

  defp dispatch_witnessed_action(
         state,
         {:witnessed, %KeyBinding{},
          {:surface_action_payload, 8, filter_offer, "set_query", 0, 0, _text} = action}
       ) do
    if InputSnapshotDrawer.focused_filter_offer?(state, filter_offer) do
      dispatch_action(state, action)
    else
      NoticeWorkflow.publish(state, "Key not accepted; its drawer is no longer open")
    end
  end

  defp dispatch_witnessed_action(state, {:witnessed, %KeyBinding{} = witness, action}) do
    if InputSnapshotDrawer.admits_gui_action?(state, witness) do
      dispatch_action(state, action)
    else
      NoticeWorkflow.publish(state, "Key not accepted; its drawer is no longer open")
    end
  end

  defp dispatch_witnessed_action(state, action), do: dispatch_action(state, action)

  @spec refuse_covered_drop(state(), ProtocolGUI.gui_action()) :: state()
  defp refuse_covered_drop(state, {:drop_files, drop_id, {:home, offer}, _paths}) do
    # The native window uses the answer to release any files received from a promise.
    :ok =
      MingaEditor.Frontend.send_drop_result(
        state.frontend,
        drop_id,
        :refused,
        "Home is covered by another panel. Drop the files again after closing it."
      )

    Commands.Launchpad.cancel_composer_image(state, offer, drop_id)
  end

  defp refuse_covered_drop(state, {:drop_image_data, drop_id, {:home, offer}, image_data}) do
    announcement = "Home is covered by another panel. Drop the image again after closing it."

    _ =
      log_raw_image_refusal(
        image_data,
        "Home is covered by another panel. Drop the image again after closing it"
      )

    :ok = MingaEditor.Frontend.send_drop_result(state.frontend, drop_id, :refused, announcement)
    Commands.Launchpad.cancel_composer_image(state, offer, drop_id)
  end

  defp refuse_covered_drop(state, {:drop_image_data, drop_id, _target, image_data}) do
    announcement = "Close the active panel before dropping an image."

    _ =
      log_raw_image_refusal(
        image_data,
        "another panel is open. Close the active panel before dropping an image"
      )

    :ok = MingaEditor.Frontend.send_drop_result(state.frontend, drop_id, :refused, announcement)
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, announcement)
  end

  defp refuse_covered_drop(state, _action), do: state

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

  def execute_modeline_target(state, :mcp_popover_toggle), do: McpPopoverWorkflow.toggle(state)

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

  defp dispatch_action(state, {:surface_action, 0, offer, action_id, row_id}) do
    case {action_id, row_id} do
      {"close", 0} ->
        DiagnosticsDrawerWorkflow.click(state, offer, :close)

      {"visit", row} when row > 0 ->
        DiagnosticsDrawerWorkflow.click(state, offer, {:visit, row})

      {"act_menu", row} when row > 0 ->
        DiagnosticsDrawerWorkflow.click(state, offer, {:act_menu, row})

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
        QuickfixDrawerWorkflow.click(state, offer, :close)

      {"visit", row} when row > 0 ->
        QuickfixDrawerWorkflow.click(state, offer, {:visit, row - 1})

      {"act_menu", row} when row > 0 ->
        QuickfixDrawerWorkflow.click(state, offer, {:act_menu, row - 1})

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

  defp dispatch_action(state, {:surface_action, 196, offer, "activate_remote", 0}),
    do: MingaEditor.Commands.RemoteHosts.click_session(state, offer)

  defp dispatch_action(state, {:surface_action, 198, offer, action_id, row_id}),
    do: AgentCommands.run_send_error_recovery(state, offer, action_id, row_id)

  defp dispatch_action(state, {:surface_action, 201, offer, "remove_snapshot", row_id})
       when offer > 0 and row_id > 0,
       do: MingaEditor.Agent.DraftWorkflow.remove_snapshot_by_offer(state, offer, row_id)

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

  defp dispatch_action(state, {:surface_action, 8, offer, action_id, row_id}),
    do: SnapshotDrawer.click(state, offer, action_id, row_id)

  defp dispatch_action(
         state,
         {:surface_action_payload, 8, offer, action_id, row_id, aux_id, payload}
       ),
       do: SnapshotDrawer.payload(state, offer, action_id, row_id, aux_id, payload)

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

  defp dispatch_action(state, {:surface_action, 7, offer, action_id, row_id}),
    do: Sidebar.Offers.dispatch(state, {:simple, offer, action_id, row_id})

  defp dispatch_action(
         state,
         {:surface_action_payload, 7, offer, action_id, row_id, aux_id, payload}
       ),
       do: Sidebar.Offers.dispatch(state, {:payload, offer, action_id, row_id, aux_id, payload})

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

  defp dispatch_action(state, {:surface_action, 131, offer, action_id, row_id}),
    do: PanelOffers.dispatch(state, {:simple, offer, action_id, row_id})

  defp dispatch_action(
         state,
         {:surface_action_payload, 131, offer, action_id, row_id, aux_id, payload}
       ),
       do: PanelOffers.dispatch(state, {:payload, offer, action_id, row_id, aux_id, payload})

  defp dispatch_action(state, {:surface_action, 132, offer, action_id, row_id}),
    do: McpPopoverWorkflow.handle_surface_action(state, offer, action_id, row_id)

  defp dispatch_action(state, {:surface_action, 192, 1, "composer_remove_image", id}),
    do: Commands.Launchpad.remove_composer_image(state, id)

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
         {:surface_action_payload, 192, 1, "composer_image_promise", drop_id, offer, ""}
       )
       when drop_id in 1..0xFFFF_FFFF and offer > 0,
       do: Commands.Launchpad.reserve_composer_image(state, offer, drop_id)

  defp dispatch_action(
         state,
         {:surface_action_payload, 192, 1, "composer_image_cancel", drop_id, offer, ""}
       )
       when drop_id in 1..0xFFFF_FFFF and offer > 0,
       do: Commands.Launchpad.cancel_composer_image(state, offer, drop_id)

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

  defp dispatch_action(
         state,
         {:surface_action_payload, 192, 1, "act_menu", 0, 0, item_id}
       )
       when byte_size(item_id) > 0 do
    if EmptyStateBuilder.home_actionable?(state) do
      Commands.Launchpad.open_act_menu(state, item_id)
    else
      state
    end
  end

  defp dispatch_action(state, {:surface_action_payload, 192, 1, "activate_item", 0, 0, item_id}) do
    if EmptyStateBuilder.home_actionable?(state) do
      activate_offered_home_item(state, item_id)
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
         {:surface_action_payload, 194, 1, "set_ai_plugin_selected", selected, 0, plugin_id}
       )
       when selected in 0..1 do
    with_onboarding_step(state, :ai, fn _onboarding ->
      Commands.Onboarding.toggle_ai_plugin(state, plugin_id, selected == 1)
    end)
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

      "toggle_extension" ->
        Commands.Onboarding.toggle_extension(state, payload)

      _unknown ->
        state
    end
  end

  defp dispatch_action(
         state,
         {:surface_action_payload, 195, 1, "open_image", row_id, aux_id, sha256}
       )
       when aux_id in [0, 1] and byte_size(sha256) == 64 do
    MingaEditor.Agent.InlineObjects.open_message_image(state, aux_id, row_id, sha256)
  end

  defp dispatch_action(state, {:surface_action, surface_id, _offer, _action_id, _row_id})
       when surface_id in [192, 193, 194, 195],
       do: state

  defp dispatch_action(
         state,
         {:surface_action_payload, surface_id, _offer, _action, _row, _aux, _payload}
       )
       when surface_id in [192, 193, 194, 195],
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

  defp dispatch_action(state, {:empty_state_activate, "recent-" <> _ = item_id}),
    do: Commands.Launchpad.activate(state, item_id)

  defp dispatch_action(state, {:empty_state_activate, "project-" <> _ = item_id}),
    do: Commands.Launchpad.activate(state, item_id)

  defp dispatch_action(state, {:empty_state_activate, _item_id}), do: state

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

  defp dispatch_action(state, {:onboarding_gateway_update, update}),
    do: Commands.Onboarding.gateway_update(state, update)

  defp dispatch_action(state, :onboarding_gateway_verify),
    do: Commands.Onboarding.gateway_verify(state)

  defp dispatch_action(state, :onboarding_gateway_discard_draft),
    do: Commands.Onboarding.gateway_discard_draft(state)

  defp dispatch_action(state, {:onboarding_ai_input_focus, focused?}),
    do: Commands.Onboarding.set_ai_input_focus(state, focused?)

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

  defp dispatch_action(state, {:toggle_panel, 2}) do
    state
    |> Commands.execute(:git_status_toggle)
    |> normalize_command_result()
  end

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

  defp dispatch_action(state, {:drop_image_data, drop_id, target, image_data}),
    do: drop_image_data(state, drop_id, target, image_data)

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

  defp dispatch_action(state, {:execute_command, "agent_copy_code_block:" <> target}) do
    with [epoch_text, entry_text, block_text] <- String.split(target, ":", parts: 3),
         {:ok, epoch} <- parse_strict_u32(epoch_text, 0),
         {:ok, entry_id} <- parse_strict_u32(entry_text, 1),
         {:ok, block_index} <- parse_strict_u32(block_text, 0) do
      AgentCommands.copy_code_block_at(state, epoch, entry_id, block_index)
    else
      _malformed -> state
    end
  end

  defp dispatch_action(state, {:execute_command, "agent_apply_code_block:" <> target}) do
    with [epoch_text, entry_text, block_text] <- String.split(target, ":", parts: 3),
         {:ok, epoch} <- parse_strict_u32(epoch_text, 0),
         {:ok, entry_id} <- parse_strict_u32(entry_text, 1),
         {:ok, block_index} <- parse_strict_u32(block_text, 0) do
      AgentCommands.apply_code_block_at(state, epoch, entry_id, block_index)
    else
      _malformed -> state
    end
  end

  defp dispatch_action(state, {:execute_command, "agent_copy_message:" <> target}) do
    with [epoch_text, entry_text] <- String.split(target, ":", parts: 2),
         {:ok, epoch} <- parse_strict_u32(epoch_text, 0),
         {:ok, entry_id} <- parse_strict_u32(entry_text, 1) do
      AgentCommands.copy_message_at(state, epoch, entry_id)
    else
      _malformed -> state
    end
  end

  defp dispatch_action(state, {:execute_command, name_str}) do
    execute_modeline_target(state, String.to_existing_atom(name_str))
  rescue
    ArgumentError ->
      Minga.Log.warning(:editor, "[execute_command] unrecognized command: #{name_str}")
      state
  end

  defp dispatch_action(state, {:which_key_press, path, codepoint, modifiers}),
    do: MingaEditor.Input.WhichKey.press(state, path, codepoint, modifiers)

  defp dispatch_action(state, {:which_key_back, path}),
    do: MingaEditor.Input.WhichKey.back(state, path)

  defp dispatch_action(state, {:space_leader_gesture, gesture}),
    do: SpaceLeader.handle_gesture(state, gesture)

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
          |> MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.release()

        {:error, _reason} ->
          reject_target(state, {:window, window_id, generation}, :target_mismatch)
      end
    end)
  end

  defp dispatch_action(state, {:pane_row_fit, window_id, generation, rows}) when rows > 0 do
    with_target(state, {:window, window_id, generation}, fn {:window, window} ->
      apply_pane_row_fit(state, window, rows)
    end)
  end

  defp dispatch_action(state, :cmd_copy) do
    execute_clipboard_edit(state, :cmd_copy)
  end

  defp dispatch_action(state, :cmd_cut) do
    execute_clipboard_edit(state, :cmd_cut)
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

  # Catch-all for unrecognized actions: log and return state unchanged.
  defp dispatch_action(state, action) do
    Minga.Log.warning(:editor, "[gui_action] unrecognized action: #{inspect(action)}")
    state
  end

  @spec apply_pane_row_fit(state(), Window.t(), pos_integer()) :: state()
  defp apply_pane_row_fit(state, window, rows) do
    case Map.get(Layout.get(state).window_layouts, window.id) do
      %{content: {_r, _c, cols, allocated_rows}} = win_layout
      when cols > 0 and allocated_rows > 0 ->
        label_visible? = Layout.pane_header_visible?(win_layout)
        measured_rows = min(rows, allocated_rows)

        updated =
          Window.report_row_fit(window, cols, allocated_rows, label_visible?, measured_rows)

        if updated == window do
          state
        else
          windows = Windows.replace_window(state.workspace.windows, window.id, updated)
          %{state | workspace: State.set_windows(state.workspace, windows)}
        end

      _unlaid ->
        state
    end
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

  defp apply_semantic_target(state, %Target{}, :accept, {:conflict_prompt, conflict, request}),
    do: MingaEditor.Input.ConflictPrompt.activate(state, conflict, request)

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
  defp drop_files(state, drop_id, {:home, offer}, paths),
    do: Commands.Launchpad.drop_composer_images(state, offer, drop_id, paths)

  defp drop_files(state, drop_id, :transcript, paths),
    do: MingaEditor.Agent.ImageAttach.drop(state, drop_id, paths, :cursor)

  defp drop_files(state, drop_id, {:text, %{window_id: 65_534} = position}, paths) do
    case MingaEditor.Agent.PromptInput.composer_drop_position(state, position) do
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

  @spec drop_image_data(
          state(),
          non_neg_integer(),
          ProtocolGUI.drop_target(),
          MingaAgent.ImageInput.drop_or_paste_payload()
        ) :: state()
  defp drop_image_data(state, drop_id, {:home, offer}, image_data),
    do: Commands.Launchpad.drop_composer_image_data(state, offer, drop_id, image_data)

  defp drop_image_data(state, drop_id, :transcript, %{source_label: "clipboard"} = image_data) do
    if MingaEditor.FocusOwner.buffer_edit_target(state) == :composer do
      MingaEditor.Agent.ImageAttach.drop_data(state, drop_id, image_data, :cursor)
    else
      :ok = MingaEditor.Frontend.send_drop_result(state.frontend, drop_id, :refused, "")
      state
    end
  end

  defp drop_image_data(state, drop_id, :transcript, image_data),
    do: MingaEditor.Agent.ImageAttach.drop_data(state, drop_id, image_data, :cursor)

  defp drop_image_data(
         state,
         drop_id,
         {:text, %{window_id: 65_534}} = target,
         %{source_label: "clipboard"} = image_data
       ) do
    if MingaEditor.FocusOwner.buffer_edit_target(state) == :composer do
      drop_composer_image_data(state, drop_id, target, image_data)
    else
      :ok = MingaEditor.Frontend.send_drop_result(state.frontend, drop_id, :refused, "")
      state
    end
  end

  defp drop_image_data(state, drop_id, {:text, %{window_id: 65_534}} = target, image_data),
    do: drop_composer_image_data(state, drop_id, target, image_data)

  defp drop_image_data(state, drop_id, {:text, _position}, image_data) do
    why = "dropped image data can only be attached to an agent conversation"
    display_name = log_raw_image_refusal(image_data, why)
    announcement = "Not attached: #{display_name}, because #{why}"
    :ok = MingaEditor.Frontend.send_drop_result(state.frontend, drop_id, :refused, announcement)
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, announcement)
  end

  @spec drop_composer_image_data(
          state(),
          non_neg_integer(),
          ProtocolGUI.drop_target(),
          MingaAgent.ImageInput.drop_or_paste_payload()
        ) :: state()
  defp drop_composer_image_data(state, drop_id, {:text, position}, image_data) do
    case MingaEditor.Agent.PromptInput.composer_drop_position(state, position) do
      {:ok, _buffer, at} ->
        MingaEditor.Agent.ImageAttach.drop_data(state, drop_id, image_data, at)

      :error ->
        announcement = "The draft position changed. Drop the image again."
        _ = log_raw_image_refusal(image_data, "the draft position changed. Drop the image again")

        :ok =
          MingaEditor.Frontend.send_drop_result(state.frontend, drop_id, :refused, announcement)

        MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, announcement)
    end
  end

  @spec log_raw_image_refusal(MingaAgent.ImageInput.drop_or_paste_payload(), String.t()) ::
          String.t()
  defp log_raw_image_refusal(image_data, why) do
    display_name = MingaAgent.ImageInput.raw_display_name(image_data)

    provenance =
      MingaAgent.ImageInput.raw_provenance_name(display_name, image_data.source_label)

    Minga.Log.message(:warning, :agent, "Not attached: #{provenance}, because #{why}")
    display_name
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
      %{visible: true} = insp -> Map.get(insp, :offer_id) || 1
      _hidden -> session_details_or_float_popup_offer(state)
    end
  end

  @spec session_details_or_float_popup_offer(state()) :: pos_integer() | nil
  defp session_details_or_float_popup_offer(%{
         workspace: %{
           agent_ui: %{
             panel: %{session_details: %MingaEditor.Agent.SessionDetails{offer_id: id}}
           }
         }
       }),
       do: id

  defp session_details_or_float_popup_offer(state) do
    case find_float_popup_window_meta(state) do
      nil -> nil
      meta -> Map.get(meta, :offer_id) || 1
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

  @spec dismiss_float_popup(state()) :: state()
  defp dismiss_float_popup(state) do
    case SidebarWorkflow.observatory(state) do
      %ObservatoryState{} = observatory ->
        dismiss_float_popup(state, ObservatoryState.inspection(observatory))

      nil ->
        dismiss_float_popup(state, nil)
    end
  end

  @spec dismiss_float_popup(state(), MingaEditor.Observatory.Inspection.t() | nil) :: state()
  defp dismiss_float_popup(state, %{visible: true}), do: Observatory.inspect_process(state, "")

  defp dismiss_float_popup(
         %{
           workspace: %{
             agent_ui: %{panel: %{session_details: %MingaEditor.Agent.SessionDetails{}}}
           }
         } = state,
         _inspection
       ),
       do: MingaEditor.Commands.Agent.close_session_details(state)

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

  defp dispatch_onboarding_surface_action(state, "adjust_font_size", direction)
       when direction in 0..1 do
    with_onboarding_step(state, :appearance, fn onboarding ->
      delta = if direction == 0, do: -1, else: 1
      Commands.Onboarding.set_font_size(state, onboarding.font_size + delta)
    end)
  end

  defp dispatch_onboarding_surface_action(state, "set_apple_intelligence", selected)
       when selected in 0..1 do
    with_onboarding_step(state, :ai, fn onboarding ->
      if Onboarding.apple_can_toggle?(onboarding) do
        Commands.Onboarding.set_apple_intelligence(state, selected == 1)
      else
        state
      end
    end)
  end

  defp dispatch_onboarding_surface_action(state, "set_gateway_expanded", expanded)
       when expanded in 0..1 do
    with_onboarding_step(state, :ai, fn _onboarding ->
      Commands.Onboarding.gateway_toggle(state, expanded == 1)
    end)
  end

  defp dispatch_onboarding_surface_action(state, "retry_failed", 0),
    do: Commands.Onboarding.retry_failed(state, async?: true)

  defp dispatch_onboarding_surface_action(state, "open_home", 0),
    do: Commands.Onboarding.open_home(state)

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

  defp dispatch_onboarding_surface_action(state, "set_install_cli", enabled)
       when enabled in 0..1,
       do: Commands.Onboarding.set_install_cli(state, enabled)

  defp dispatch_onboarding_surface_action(state, "set_agent_approval", mode)
       when mode in 0..2,
       do: Commands.Onboarding.set_agent_approval(state, mode)

  defp dispatch_onboarding_surface_action(state, "set_sandbox_enabled", enabled)
       when enabled in 0..1,
       do: Commands.Onboarding.set_sandbox_enabled(state, enabled)

  defp dispatch_onboarding_surface_action(state, "set_extension_source", source)
       when source in 0..1,
       do: Commands.Onboarding.set_extension_source(state, source)

  defp dispatch_onboarding_surface_action(state, _action_id, _row_id), do: state

  @spec with_onboarding_step(state(), Onboarding.step_id(), (Onboarding.t() -> state())) ::
          state()
  defp with_onboarding_step(state, step, action) do
    case state.shell_runtime.state.modal do
      {:onboarding, %Onboarding{active_step: ^step} = onboarding} ->
        if Onboarding.saving?(onboarding), do: state, else: action.(onboarding)

      _other ->
        state
    end
  end

  @spec activate_offered_home_item(state(), String.t()) :: state()
  defp activate_offered_home_item(state, "action-agent_session_history" = item_id),
    do: Commands.Launchpad.activate(state, item_id)

  defp activate_offered_home_item(state, "action-" <> _ = item_id) do
    home =
      Launchpad.put_git_status_available(
        state.workspace.launchpad,
        Launchpad.git_status_available?(state)
      )

    if Enum.any?(Launchpad.actions(home), &(Launchpad.action_id(&1) == item_id)) do
      Commands.Launchpad.activate(state, item_id)
    else
      state
    end
  end

  # Launchpad.activate already rejects task IDs absent from the retained Home rows.
  defp activate_offered_home_item(state, "task-" <> _ = item_id),
    do: Commands.Launchpad.activate(state, item_id)

  defp activate_offered_home_item(state, _item_id), do: state

  defp output_surface_action(action_id, 0), do: Map.get(@output_unit_actions, action_id)
  defp output_surface_action("visit", row) when row > 0, do: {:visit, row}
  defp output_surface_action("select", row) when row > 0, do: {:select, row}
  defp output_surface_action("act_menu", row) when row > 0, do: {:act_menu, row}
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
      %{path: path} -> Commands.EditTimeline.open_or_review_file(state, path)
      nil -> state
    end
  end

  defp handle_edit_timeline_surface_action(state, _timeline, _action_id, _row_id), do: state

  @spec parse_strict_u32(String.t(), non_neg_integer()) :: {:ok, non_neg_integer()} | :error
  defp parse_strict_u32(text, min) when byte_size(text) in 1..10 do
    case Integer.parse(text) do
      {value, ""} when value >= min and value <= 0xFFFF_FFFF ->
        if Integer.to_string(value) == text, do: {:ok, value}, else: :error

      _other ->
        :error
    end
  end

  defp parse_strict_u32(_text, _min), do: :error
end
