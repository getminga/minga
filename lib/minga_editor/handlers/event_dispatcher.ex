defmodule MingaEditor.Handlers.EventDispatcher do
  @moduledoc """
  Routes `{:minga_event, event, payload}` messages to the owning workflow.

  The editor's `handle_info` delegates here only to choose an origin family.
  Tool and file workflows interpret their own focused actions; this module
  neither defines an action union nor forwards actions between families.
  Inline event branches already return final editor state.
  """

  alias Minga.Distribution.Events.NodeConnectedEvent
  alias Minga.Distribution.Events.NodeDisconnectedEvent
  alias Minga.Distribution.Events.NodeUpgradeRequiredEvent
  alias Minga.Events
  alias Minga.FileWatcher.ReadyEvent
  alias Minga.LSP.DocumentSyncedEvent
  alias Minga.LSP.SyncServer
  alias MingaAgent.InferenceRoute.StatusChangedEvent
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaAgent.ToolApproval.MoveBinding
  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.Agent.SessionEventWorkflow
  alias MingaEditor.Agent.SubagentPeekSession
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Commands.Extensions
  alias MingaEditor.Effects.RemoteStatusCheck
  alias MingaEditor.FileWatcherHelpers
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Handlers.FileEventHandler
  alias MingaEditor.Handlers.Notifications
  alias MingaEditor.Handlers.ToolHandler
  alias MingaEditor.MessageLog
  alias MingaEditor.Remote.HostDrift
  alias MingaEditor.Remote.{Discovery, Operation, Viewer}
  @behaviour Operation
  alias MingaEditor.Renderer
  alias MingaEditor.SemanticTokenSync
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.Feedback
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.Launchpad
  alias MingaEditor.State.Remote
  alias MingaEditor.State.Conversation.RemoteSession
  alias MingaEditor.UI.Picker.AgentHistorySource
  alias MingaEditor.UI.Picker.AgentModelSource
  alias MingaEditor.UI.Face
  alias MingaEditor.UI.Theme.Loader, as: ThemeLoader
  alias MingaAgent.Session, as: AgentSession
  alias MingaAgent.SessionManager
  alias MingaAgent.Subagent

  @tool_events [
    :tool_install_started,
    :tool_install_progress,
    :tool_install_complete,
    :tool_install_failed,
    :tool_uninstall_complete,
    :tool_update_check_complete,
    :tool_missing
  ]

  @file_events [
    :git_status_changed,
    :buffer_saved,
    :buffer_save_conflict,
    :buffer_path_changed,
    :buffer_changed,
    :file_written,
    :project_rebuilt,
    :project_rebuild_failed
  ]

  @spec dispatch(EditorState.t(), atom(), term(), term()) :: EditorState.t()
  def dispatch(state, event, _payload, msg) when event in @tool_events,
    do: ToolHandler.dispatch(state, msg)

  def dispatch(state, event, _payload, msg) when event in @file_events,
    do: FileEventHandler.dispatch(state, msg)

  def dispatch(state, :buffer_syntax_changed, %Events.BufferSyntaxEvent{}, msg),
    do: MingaEditor.Handlers.HighlightHandler.dispatch(state, msg)

  def dispatch(state, :buffer_conceals_changed, %Events.BufferConcealsChangedEvent{}, msg),
    do: MingaEditor.Handlers.HighlightHandler.dispatch(state, msg)

  def dispatch(state, :file_watcher_ready, %ReadyEvent{watcher: watcher}, _msg),
    do: FileWatcherHelpers.restore_authority(state, watcher)

  def dispatch(state, :buffer_opened, %Events.BufferEvent{path: path}, _msg),
    do: FileWatcherHelpers.watch_opened_path(state, path)

  def dispatch(state, :buffer_closed, %Events.BufferClosedEvent{path: path}, _msg),
    do: FileWatcherHelpers.unwatch_closed_path(state, path)

  def dispatch(
        state,
        :buffer_filetype_changed,
        %Events.BufferFiletypeChangedEvent{buffer: buffer},
        _msg
      ) do
    next = MingaEditor.refresh_gui_leader_menu(state, buffer)

    if next.appearance.gui_menu_source == state.appearance.gui_menu_source,
      do: state,
      else: MingaEditor.schedule_render(next, 16)
  end

  # The buffer is still exiting. Its `:DOWN` arrives next and retires it; recovery starts there.
  def dispatch(state, :buffer_crashed, %Events.BufferCrashedEvent{} = crash, _msg),
    do: EditorState.record_buffer_crash(state, crash)

  def dispatch(
        state,
        :lsp_status_changed,
        %Events.LspStatusEvent{} = event,
        _msg
      ) do
    # A fresh crash needs a new offer even if the previous restart failed for the same reason.
    case apply_lsp_status(state, event) do
      new_lsp when new_lsp == state.lsp and event.status != :crashed ->
        state

      new_lsp ->
        %{state | lsp: new_lsp}
        |> Notifications.report_lsp_status(event)
        |> MingaEditor.schedule_render(16)
    end
  end

  def dispatch(state, :lsp_visibility_requested, %{coordinator: coordinator}, _msg) do
    Renderer.resync_lsp_visibility(state, coordinator)
  end

  # A language server's copy of a buffer's document advanced: its semantic tokens can be requested for that text.
  # Dropped tokens need a frame; a request does not.
  def dispatch(state, :lsp_document_synced, %DocumentSyncedEvent{} = event, _msg) do
    next = SemanticTokenSync.document_synced(state, event)

    if next.lsp.semantic_token_revisions == state.lsp.semantic_token_revisions,
      do: next,
      else: MingaEditor.schedule_render(next, 16)
  end

  def dispatch(
        state,
        :diagnostics_updated,
        %Events.DiagnosticsUpdatedEvent{uri: uri},
        msg
      ) do
    :ok = MingaEditor.apply_diagnostic_decorations(state, uri)

    state
    |> FileEventHandler.dispatch(msg)
    |> MingaEditor.schedule_render(16)
  end

  def dispatch(state, :log_message, %Events.LogMessageEvent{stored_by: pid}, _msg)
      when pid == self(),
      do: state

  def dispatch(state, :log_message, %Events.LogMessageEvent{} = event, _msg) do
    state
    |> MessageLog.receive_event(event)
    |> MingaEditor.schedule_render(16)
  end

  # The modeline reads route usage from this record; re-render only when it changed. An open
  # /model chooser lists its rows again, off the Editor, and renders when they land.
  def dispatch(state, :inference_route_status_changed, %StatusChangedEvent{} = event, _msg) do
    next =
      state
      |> EditorState.record_inference_route_status(event)
      |> AgentModelSource.route_status_changed()
      |> Launchpad.refresh_readiness()
      |> MingaEditor.Commands.Launchpad.resume_pending_submit()

    if next.agent_connection.route_usage == state.agent_connection.route_usage and
         is_nil(next.workspace.launchpad),
       do: next,
       else: MingaEditor.schedule_render(next, 16)
  end

  def dispatch(
        state,
        :agent_provider_status_changed,
        %MingaAgent.Provider.StatusChangedEvent{},
        _msg
      ) do
    next =
      state
      |> AgentModelSource.route_status_changed()
      |> MingaEditor.Commands.AgentSubStates.provider_choices_changed()
      |> Launchpad.refresh_readiness()

    if next == state and is_nil(next.workspace.launchpad),
      do: state,
      else: MingaEditor.schedule_render(next, 16)
  end

  def dispatch(state, :agent_model_discovery_changed, %{session: session}, _msg)
      when is_pid(session) do
    next =
      state
      |> AgentModelSource.discovery_changed(session)
      |> MingaEditor.Commands.AgentSubStates.model_discovery_changed(session)

    if next == state, do: state, else: MingaEditor.schedule_render(next, 16)
  end

  def dispatch(state, :agent_shared_model_discovery_changed, _payload, _msg) do
    next =
      state
      |> AgentModelSource.shared_discovery_changed()
      |> Launchpad.refresh_readiness()
      |> MingaEditor.Commands.Launchpad.resume_pending_submit()

    if next == state and is_nil(next.workspace.launchpad),
      do: state,
      else: MingaEditor.schedule_render(next, 16)
  end

  def dispatch(state, :command_done, _payload, _msg), do: state

  def dispatch(
        state,
        :option_changed,
        %Events.OptionChangedEvent{
          source: source,
          name: :cursor_animate,
          value: enabled
        },
        _msg
      )
      when is_boolean(enabled) do
    # cursor_animate rides in-frame as the CursorAnimation semantic model (#2119),
    # so a re-render delivers the new value (no out-of-band push).
    if option_source_matches?(source, state.interaction.options_server) do
      Renderer.render_or_async(state)
    else
      state
    end
  end

  # The modeline's MCP control indicator reads the option live; a change re-renders it at once.
  def dispatch(
        state,
        :option_changed,
        %Events.OptionChangedEvent{source: source, name: :mcp_commands, value: value},
        _msg
      ) do
    if option_source_matches?(source, state.interaction.options_server) do
      words = if value == true, do: "on", else: "off"
      Minga.Log.message(:info, :editor, "MCP commands #{words} (:mcp_commands)")
      MingaEditor.Renderer.render_or_async(state)
    else
      state
    end
  end

  def dispatch(
        state,
        :option_changed,
        %Events.OptionChangedEvent{source: source, name: :remote_auto_upgrade},
        _msg
      ) do
    if option_source_matches?(source, state.interaction.options_server) do
      HostDrift.recheck_auto_upgrade(state)
    else
      state
    end
  end

  def dispatch(
        state,
        :option_changed,
        %Events.OptionChangedEvent{source: source, name: name, value: value},
        _msg
      ) do
    if option_source_matches?(source, state.interaction.options_server) and
         Protocol.GUI.settings_option?(name) do
      # The config_state semantic model is emitted in-frame (#2119): rebuild the
      # cached settings snapshot, apply the runtime change, then re-render so the
      # next frame transaction carries the updated config_state (and theme/font).
      state
      |> MingaEditor.apply_runtime_config_option(name, value)
      |> MingaEditor.refresh_gui_config_state()
      |> Renderer.render_or_async()
    else
      if option_source_matches?(source, state.interaction.options_server) and
           name in [
             :agent_model,
             :agent_thinking_level,
             :agent_provider,
             :agent_thinking_level_model_overrides
           ] and
           not is_nil(state.workspace.launchpad) do
        state
        |> Launchpad.refresh_readiness()
        |> MingaEditor.schedule_render(16)
      else
        state
      end
    end
  end

  def dispatch(
        state,
        :face_overrides_changed,
        %Events.FaceOverridesChangedEvent{buffer: buf_pid, overrides: overrides},
        _msg
      ) do
    # Pre-compute the merged face registry so the render pipeline reads from
    # editor state with zero GenServer calls back into the buffer.
    registry =
      if overrides == %{} do
        nil
      else
        highlight = Map.get(state.parser.highlighting.highlights, buf_pid)

        if highlight do
          Face.Registry.with_overrides(highlight.face_registry, overrides)
        else
          state.appearance.theme
          |> Face.Registry.from_theme()
          |> Face.Registry.with_overrides(overrides)
        end
      end

    %{
      state
      | parser: MingaEditor.State.Parser.reconcile_face_overrides(state.parser, buf_pid, registry)
    }
  end

  def dispatch(
        state,
        :node_connected,
        %NodeConnectedEvent{} = event,
        _msg
      ) do
    handle_node_connected(state, event)
  end

  def dispatch(
        state,
        :node_disconnected,
        %NodeDisconnectedEvent{} = event,
        _msg
      ) do
    handle_node_disconnected(state, event)
  end

  def dispatch(
        state,
        :node_upgrade_required,
        %NodeUpgradeRequiredEvent{} = event,
        _msg
      ) do
    state
    |> HostDrift.handle_upgrade_required(event.server_name, event.reason)
    |> MingaEditor.schedule_render(16)
  end

  def dispatch(
        state,
        :background_subagent_started,
        %Subagent.Handle{} = handle,
        _msg
      ) do
    if node(handle.pid) == node() do
      install_subagent(state, handle, subscribe_to_session(state, handle.pid))
    else
      attach_viewer(state, handle)
    end
  end

  def dispatch(
        state,
        :agent_session_restarted,
        %SessionManager.SessionRestartedEvent{} = event,
        _msg
      ) do
    case handle_agent_session_restarted(state, event) do
      {:ok, state, old_pid, new_pid} ->
        state
        |> MingaEditor.Agent.TaskWorkflow.restarted(old_pid, new_pid)
        |> MingaEditor.schedule_render(16)

      {:stale, state} ->
        state
    end
  end

  def dispatch(
        state,
        :agent_session_stopped,
        %SessionManager.SessionStoppedEvent{session_id: id, pid: pid, reason: reason},
        _msg
      ) do
    if reason in [:normal, :shutdown] do
      Minga.Log.info(:agent, "[Agent] Session #{inspect(pid)} stopped")
    else
      Minga.Log.error(
        :agent,
        "[Agent] Session #{inspect(pid)} crashed: #{inspect(reason, pretty: true, limit: 500)}"
      )
    end

    state
    |> SubagentPeekSession.session_stopped(pid)
    |> MingaEditor.Agent.TaskWorkflow.stopped(pid)
    |> MingaEditor.Control.Sessions.on_session_stopped(id, pid, reason)
    |> MingaEditor.Agent.Arrival.retire(pid)
    |> end_conversation(id, pid, reason)
    |> MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.refresh_after_conversation_change()
    |> MingaEditor.Agent.SubagentPeekWorkflow.resume_in_workspace()
    |> MingaEditor.schedule_render(16)
  end

  def dispatch(state, :load_user_themes, _payload, _msg) do
    {themes, errors} = ThemeLoader.load_all()

    case MingaEditor.UI.Theme.register_user_themes(themes) do
      :ok ->
        :ok

      {:error, reason} ->
        Minga.Log.warning(:editor, "Theme registration failed: #{inspect(reason)}")
    end

    for %{path: path, error: error} <- errors do
      Minga.Log.warning(:editor, "Theme load error: #{path}: #{error}")
    end

    state
  end

  def dispatch(
        state,
        :extension_updates_available,
        %Minga.Extension.UpdatesAvailableEvent{updates: updates},
        _msg
      ) do
    state
    |> Extensions.offer_updates(updates)
    |> MingaEditor.schedule_render(16)
  end

  def dispatch(
        state,
        :extension_install_changed,
        %Minga.Extension.InstallChangedEvent{} = event,
        _msg
      ),
      do: MingaEditor.ExtensionInstallWorkflow.changed(state, event)

  def dispatch(
        state,
        :extension_install_output,
        %Minga.Extension.InstallOutputEvent{} = event,
        _msg
      ),
      do: MingaEditor.Shell.Traditional.InstallOutputDrawerWorkflow.output(state, event)

  def dispatch(state, _event, _payload, _msg), do: state

  @doc "Resolves a Session event's exact registry owner once."
  @spec conversation_event_owner(EditorState.t(), pid()) ::
          :active_agent | :background | :unreachable | {:conversation, String.t()}
  def conversation_event_owner(state, session) do
    id = Conversations.id_for_session(state, session)

    case Conversations.fetch(state, id) do
      {:ok, %Conversation{remote_session: %{connection_status: status}}}
      when status != :connected ->
        :unreachable

      {:ok, %Conversation{id: id}} when id == state.last_conversation ->
        :active_agent

      {:ok, %Conversation{id: id}} ->
        {:conversation, id}

      :error ->
        :background
    end
  end

  @doc "Projects connection, status, move requests and attributed file activity for a background conversation."
  @spec background_conversation_event(EditorState.t(), String.t(), pid(), term()) ::
          EditorState.t()
  def background_conversation_event(
        state,
        id,
        session_pid,
        {:connection_changed,
         %ConnectionSnapshot{target: %{session_id: id, session: session_pid}} = connection}
      ) do
    state
    |> Conversations.update(id, fn
      %Conversation{session: ^session_pid, ui: ui} = entry ->
        Conversation.set_ui(entry, UIState.project_connection(ui, connection))

      replaced ->
        replaced
    end)
    |> MingaEditor.Agent.DraftWorkflow.bind(id)
  end

  def background_conversation_event(state, id, session_pid, {:display_status_changed, status}) do
    state
    |> note_matching_conversation_status(id, session_pid)
    |> Conversations.update(id, fn
      %Conversation{session: ^session_pid} = entry -> Conversation.set_status(entry, status)
      other -> other
    end)
    |> ProjectMove.run_pending_if_idle(session_pid, status)
  end

  def background_conversation_event(state, id, session_pid, {:status_changed, status}) do
    state
    |> note_matching_conversation_status(id, session_pid)
    |> Conversations.update(id, fn
      %Conversation{session: ^session_pid, ui: ui} = entry ->
        activity = MingaEditor.Agent.Activity.apply_status(ui.activity, status)
        updated = Conversation.set_ui(entry, UIState.replace_activity(ui, activity))

        updated =
          if status in [:thinking, :tool_executing],
            do: Conversation.clear_restored_home_draft_error(updated),
            else: updated

        if status in [:idle, :stopped, :error],
          do: Conversation.set_status(updated, status),
          else: updated

      other ->
        other
    end)
    |> ProjectMove.run_pending_if_idle(session_pid, status)
  end

  def background_conversation_event(state, id, session_pid, {:stop_target_changed, nil}) do
    drain_background_pending_move(state, id, session_pid, :idle)
  end

  def background_conversation_event(state, id, session_pid, :compaction_settled) do
    drain_background_pending_move(state, id, session_pid, :idle)
  end

  def background_conversation_event(state, id, session_pid, {:thinking_level_result, payload}) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{session: ^session_pid}} ->
        apply_background_thinking_result(state, id, payload)

      _other ->
        state
    end
  end

  def background_conversation_event(state, id, session_pid, {:context_usage_report, usage})
      when is_map(usage) do
    with {:ok, %Conversation{session: ^session_pid}} <- Conversations.fetch(state, id) do
      MingaEditor.Agent.SlashCommand.deliver_system_message(
        state,
        session_pid,
        MingaEditor.Agent.SlashCommand.context_report(usage),
        :info
      )
    end

    state
  end

  def background_conversation_event(state, id, session_pid, {:compact_error, reason}) do
    with {:ok, %Conversation{session: ^session_pid}} <- Conversations.fetch(state, id) do
      message = if is_binary(reason), do: reason, else: inspect(reason)
      MingaEditor.Agent.SlashCommand.deliver_system_message(state, session_pid, message, :error)
    end

    state
  end

  def background_conversation_event(
        state,
        id,
        session_pid,
        {:move_to_project_requested, id, _canonical_path, _create?, %MoveBinding{} = binding}
      ) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{session: ^session_pid}} ->
        ProjectMove.handle_tool_request(state, id, binding)

      _other ->
        state
    end
  end

  def background_conversation_event(
        state,
        id,
        session_pid,
        {:move_to_project_requested, id, canonical_path, create?}
      )
      when is_binary(canonical_path) and is_boolean(create?) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{session: ^session_pid}} ->
        ProjectMove.handle_tool_request(state, id, canonical_path, create?)

      _other ->
        state
    end
  end

  def background_conversation_event(state, id, session_pid, {:error, message}) do
    case Conversations.fetch(state, id) do
      {:ok,
       %Conversation{
         session: ^session_pid,
         pending_home_draft: draft,
         pending_home_draft_session: ^session_pid
       }}
      when draft not in [nil, ""] ->
        state
        |> Conversations.update(id, &Conversation.set_status(&1, :error))
        |> MingaEditor.Commands.AgentSession.restore_pending_home_draft_with_error(
          session_pid,
          message
        )

      _other ->
        state
    end
  end

  def background_conversation_event(
        state,
        id,
        session_pid,
        {:working_folder_changed, id, folder}
      ) do
    MingaEditor.Agent.ProjectMove.working_folder_changed(state, session_pid, id, folder)
  end

  def background_conversation_event(
        state,
        id,
        session_pid,
        {:file_changed, conversation, path, _before, _after, _tool_call, _tool_name}
      )
      when is_reference(conversation) do
    Conversations.update(state, id, fn
      %Conversation{
        session: ^session_pid,
        ui:
          %{
            connection: %{
              target: %{session: ^session_pid, session_id: ^id},
              conversation: ^conversation
            }
          } = ui
      } = entry ->
        Conversation.set_ui(
          entry,
          MingaEditor.Agent.FileEventWorkflow.project_file_activity(ui, id, path)
        )

      stale ->
        stale
    end)
  end

  def background_conversation_event(state, id, session_pid, event) do
    if MingaEditor.Commands.AgentSession.settles_pending_home_draft?(event) do
      Conversations.update(state, id, fn
        %Conversation{session: ^session_pid} = entry ->
          entry
          |> Conversation.clear_pending_home_draft(session_pid)
          |> Conversation.clear_restored_home_draft_error()

        other ->
          other
      end)
    else
      state
    end
  end

  @spec drain_background_pending_move(EditorState.t(), String.t(), pid(), atom()) ::
          EditorState.t()
  defp drain_background_pending_move(state, id, session_pid, status)
       when is_pid(session_pid) and status in [:idle, :stopped, :error] do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{session: ^session_pid}} ->
        MingaEditor.Agent.ProjectMove.run_pending_if_idle(state, session_pid, status)

      _other ->
        state
    end
  end

  defp drain_background_pending_move(state, _id, _session_pid, _status), do: state

  @spec apply_background_thinking_result(EditorState.t(), String.t(), term()) :: EditorState.t()
  defp apply_background_thinking_result(state, id, {:set, level, :ok}) when is_binary(level),
    do: apply_background_thinking_level(state, id, level)

  defp apply_background_thinking_result(state, id, {:cycle, {:ok, %{"level" => level}}})
       when is_binary(level),
       do: apply_background_thinking_level(state, id, level)

  defp apply_background_thinking_result(state, id, {:set, level, :queued}) when is_binary(level),
    do:
      deliver_background_system_message(
        state,
        id,
        "Thinking: #{level} at the next model request",
        :info
      )

  defp apply_background_thinking_result(state, id, {:cycle, {:queued, %{"level" => level}}})
       when is_binary(level),
       do:
         deliver_background_system_message(
           state,
           id,
           "Thinking: #{level} at the next model request",
           :info
         )

  defp apply_background_thinking_result(state, id, {:cycle, {:ok, nil}}),
    do:
      deliver_background_system_message(
        state,
        id,
        "Model does not support thinking levels",
        :info
      )

  defp apply_background_thinking_result(state, id, {:set, _level, {:error, reason}}),
    do: deliver_background_system_message(state, id, "Error: #{inspect(reason)}", :error)

  defp apply_background_thinking_result(state, id, {:cycle, {:error, reason}}),
    do: deliver_background_system_message(state, id, "Error: #{inspect(reason)}", :error)

  defp apply_background_thinking_result(state, _id, _other), do: state

  @spec apply_background_thinking_level(EditorState.t(), String.t(), String.t()) ::
          EditorState.t()
  defp apply_background_thinking_level(state, id, level) do
    updated =
      Conversations.update(state, id, fn %Conversation{ui: ui} = entry ->
        Conversation.set_ui(entry, UIState.set_thinking_level(ui, level))
      end)

    deliver_background_system_message(updated, id, "Thinking: #{level}", :info)
  end

  @spec deliver_background_system_message(EditorState.t(), String.t(), String.t(), :info | :error) ::
          EditorState.t()
  defp deliver_background_system_message(state, id, message, level) do
    with {:ok, %Conversation{session: session}} when is_pid(session) <-
           Conversations.fetch(state, id) do
      MingaEditor.Agent.SlashCommand.deliver_system_message(state, session, message, level)
    end

    state
  end

  @spec end_conversation(EditorState.t(), String.t(), pid(), term()) :: EditorState.t()
  defp end_conversation(state, id, pid, reason) do
    case Conversations.fetch(state, id) do
      {:ok,
       %Conversation{
         session: ^pid,
         remote_session: %RemoteSession{} = remote,
         remote_driver: driver
       }}
      when reason == :noconnection or
             (is_tuple(reason) and elem(reason, 0) in [:noconnection, :nodedown]) ->
        retire_remote_driver(driver)

        disconnected =
          if remote.connection_status == :connected do
            lost = RemoteSession.set_connection_status(remote, :disconnected)
            %{lost | retry_revision: :awaiting_nodedown}
          else
            remote
          end

        state
        |> Conversations.update(id, fn entry ->
          entry
          |> Conversation.set_remote_driver(nil)
          |> Conversation.set_remote_session(disconnected)
        end)
        |> MingaEditor.Agent.DraftWorkflow.flush_held_image_attaches(id, :disconnected)
        |> SessionEventWorkflow.session_unreachable(pid, :unavailable)

      {:ok, %Conversation{session: ^pid, ui: _ui, remote_driver: driver}} ->
        retire_remote_driver(driver)
        state = MingaEditor.Commands.AgentSession.restore_pending_home_draft(state, pid)
        finish_conversation(state, id, pid, reason)

      {:ok, %Conversation{remote_session: nil, ui: _ui, remote_driver: driver}} ->
        maybe_finish_unattached_restart(state, id, pid, driver, reason)

      :error ->
        MingaEditor.Commands.BufferManagement.handle_agent_session_down(state, pid, reason)

      _detached ->
        MingaEditor.Commands.AgentSession.restore_pending_home_draft(state, pid)
    end
  end

  @spec maybe_finish_unattached_restart(
          EditorState.t(),
          String.t(),
          pid(),
          pid() | nil,
          term()
        ) :: EditorState.t()
  defp maybe_finish_unattached_restart(state, id, pid, driver, reason) do
    if EditorState.unattached_restart_pid?(state, id, pid) do
      retire_remote_driver(driver)
      state = MingaEditor.Commands.AgentSession.restore_pending_home_draft(state, pid)
      finish_conversation(state, id, pid, reason)
    else
      MingaEditor.Commands.AgentSession.restore_pending_home_draft(state, pid)
    end
  end

  @spec retire_remote_driver(pid() | nil) :: :ok
  defp retire_remote_driver(nil), do: :ok

  defp retire_remote_driver(driver) do
    MingaEditor.Remote.SessionClient.Attachment.retire(driver)
    :ok
  end

  @spec finish_conversation(EditorState.t(), String.t(), pid(), term()) ::
          EditorState.t()
  defp finish_conversation(state, id, pid, reason) do
    state = MingaEditor.Agent.DraftWorkflow.flush_held_image_attaches(state, id, :not_ready)

    {status, lifecycle} =
      case reason do
        reason when reason in [:normal, :shutdown] -> {:idle, :unavailable}
        {:shutdown, _} -> {:idle, :unavailable}
        _ -> {:error, {:failed, MingaEditor.Agent.StartFailure.session_crashed(pid)}}
      end

    ui =
      case Conversations.fetch(state, id) do
        {:ok, %Conversation{ui: current_ui}} -> UIState.restore_chat(current_ui, lifecycle)
        :error -> UIState.restore_chat(UIState.new(), lifecycle)
      end

    state = Conversations.ended(state, id, status)
    state = EditorState.note_conversation_status_event(state, id)
    state = EditorState.clear_unattached_restart_pids(state, id)
    state = MingaEditor.Agent.ProjectMove.session_stopped(state, id)

    state =
      if state.last_conversation == id do
        state
        |> Workflow.install_agent_spinner_stop()
        |> Workflow.install_agent_cache_reset()
        |> Workflow.install_agent_ui(ui)
        |> MingaEditor.Agent.ConnectionSetup.retire_prompt()
      else
        Conversations.put_ui(state, id, ui)
      end

    AgentHistorySource.settle_disconnect(
      state,
      id,
      "The original Agent session is unavailable."
    )
  end

  @spec handle_agent_session_restarted(
          EditorState.t(),
          SessionManager.SessionRestartedEvent.t()
        ) :: {:ok, EditorState.t(), pid(), pid()} | {:stale, EditorState.t()}
  defp handle_agent_session_restarted(state, %SessionManager.SessionRestartedEvent{} = event) do
    case Conversations.fetch(state, event.session_id) do
      {:ok, %Conversation{session: old, remote_session: nil}} when is_pid(old) ->
        restart_conversation(state, old, event)

      {:ok, _replaced_or_remote} ->
        log_stale_agent_session_restart(event, :unowned_old_pid)
        {:stale, state}

      :error ->
        restart_extension_session(state, event)
    end
  end

  @spec restart_extension_session(EditorState.t(), SessionManager.SessionRestartedEvent.t()) ::
          {:ok, EditorState.t(), pid(), pid()} | {:stale, EditorState.t()}
  defp restart_extension_session(state, event) do
    case MingaEditor.Commands.BufferManagement.prepare_agent_session_restart(state, event.old_pid) do
      {:owned, normalized} -> subscribe_extension_restart(normalized, event)
      {:stale, normalized} -> {:stale, normalized}
    end
  end

  @spec subscribe_extension_restart(EditorState.t(), SessionManager.SessionRestartedEvent.t()) ::
          {:ok, EditorState.t(), pid(), pid()} | {:stale, EditorState.t()}
  defp subscribe_extension_restart(state, %{new_pid: new_pid} = event) do
    with {:ok, ^new_pid} <-
           safe_session_lookup(state.agent_connection.session_manager, event.session_id),
         :ok <- subscribe_to_restarted_session(state, new_pid, event) do
      {:ok,
       MingaEditor.Commands.BufferManagement.handle_agent_session_restarted(
         state,
         event.session_id,
         event.old_pid,
         new_pid,
         event.reason
       ), event.old_pid, new_pid}
    else
      _unavailable -> {:stale, state}
    end
  end

  @spec restart_conversation(
          EditorState.t(),
          pid(),
          SessionManager.SessionRestartedEvent.t()
        ) :: {:ok, EditorState.t(), pid(), pid()} | {:stale, EditorState.t()}
  defp restart_conversation(state, old, %{session_id: id} = event) do
    unattached_restart? = EditorState.unattached_restart_pid?(state, id, event.old_pid)

    case safe_session_lookup(state.agent_connection.session_manager, id) do
      {:ok, live_pid}
      when is_pid(live_pid) and live_pid != old and
             (old == event.old_pid or live_pid == event.new_pid or unattached_restart?) ->
        apply_conversation_restart(state, old, live_pid, event)

      {:ok, _current_pid} ->
        log_stale_agent_session_restart(event, :unowned_old_pid)
        {:stale, state}

      outcome ->
        state =
          if old == event.old_pid or unattached_restart?,
            do: EditorState.record_unattached_restart_pid(state, id, event.new_pid),
            else: state

        log_stale_agent_session_restart(event, outcome)
        {:stale, state}
    end
  end

  @spec apply_conversation_restart(
          EditorState.t(),
          pid(),
          pid(),
          SessionManager.SessionRestartedEvent.t()
        ) :: {:ok, EditorState.t(), pid(), pid()} | {:stale, EditorState.t()}
  defp apply_conversation_restart(state, old, live_pid, %{session_id: id} = event) do
    case subscribe_to_restarted_session(state, live_pid, event) do
      :ok ->
        state =
          state
          |> EditorState.clear_unattached_restart_pids(id)
          |> restore_restarted_home_draft(old, event.old_pid)
          |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old, live_pid))
          |> MingaEditor.Agent.CommandHelp.rebind(id)
          |> MingaEditor.Agent.ProjectMove.session_restarted(id, old, live_pid)
          |> MingaEditor.Agent.ConnectionSetup.retire_prompt()
          |> MingaEditor.Agent.DraftWorkflow.reconcile_restarted_queue(id, old, live_pid)
          |> MingaEditor.Commands.BufferManagement.continue_quit_draft_save(id)

        state =
          if state.last_conversation == id,
            do: MingaEditor.Agent.Arrival.start(state, id, live_pid),
            else: state

        {:ok, state, old, live_pid}

      :stale ->
        state =
          state
          |> EditorState.record_unattached_restart_pid(id, event.new_pid)
          |> EditorState.record_unattached_restart_pid(id, live_pid)

        {:stale, state}
    end
  end

  @spec restore_restarted_home_draft(EditorState.t(), pid(), pid()) :: EditorState.t()
  defp restore_restarted_home_draft(state, old, event_old_pid) do
    reason = "Agent session restarted before sending your prompt."

    state =
      MingaEditor.Commands.AgentSession.restore_pending_home_draft_with_error(state, old, reason)

    if event_old_pid != old do
      MingaEditor.Commands.AgentSession.restore_pending_home_draft_with_error(
        state,
        event_old_pid,
        reason
      )
    else
      state
    end
  end

  @spec safe_session_lookup(GenServer.server(), String.t()) :: {:ok, pid()} | {:error, term()}
  defp safe_session_lookup(manager, session_id) do
    SessionManager.get_session(manager, session_id)
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp attach_viewer(state, handle) do
    subscriber = state.agent_connection.agent_ingest || self()
    peer = node(handle.pid)
    target = Minga.Distribution.ConnectionManager.connected(peer, state.remote.manager) || peer

    case Viewer.start(handle.pid, subscriber, target) do
      {:ok, viewer} ->
        opts = [session_id: handle.session_id, token: handle.token]

        Operation.start(
          state,
          target,
          __MODULE__,
          {handle, subscriber, viewer},
          fn -> MingaEditor.Agent.Ingest.attach_viewer(viewer, handle.pid, opts) end,
          key: {:viewer, handle.pid}
        )

      {:error, _} = error ->
        install_subagent(state, handle, error)
    end
  end

  @impl true
  @spec remote_result(EditorState.t(), term(), term()) :: EditorState.t()
  def remote_result(state, {handle, subscriber, viewer}, {:ok, snapshot}) do
    if subscriber == (state.agent_connection.agent_ingest || self()) and
         Conversations.fetch(state, handle.session_id) == :error and Process.alive?(viewer) do
      next =
        state
        |> install_subagent(
          handle,
          :ok,
          Conversation.snapshot_working_folder(snapshot),
          remote_child_session(handle)
        )
        |> MingaEditor.Agent.TaskWorkflow.hydrate(handle.pid, snapshot)

      :ok = Viewer.commit(viewer)
      next
    else
      Viewer.retire(viewer)
      state
    end
  end

  def remote_result(state, {handle, _, viewer}, {:error, _} = error) do
    Viewer.retire(viewer)
    install_subagent(state, handle, error)
  end

  @spec remote_child_session(Subagent.Handle.t()) :: RemoteSession.t()
  defp remote_child_session(%Subagent.Handle{} = handle) do
    host =
      case {handle.host, handle.node} do
        {host, _node} when is_binary(host) and host != "" ->
          host

        {_host, remote_node} when is_atom(remote_node) and remote_node != nil ->
          Atom.to_string(remote_node)

        _other ->
          Atom.to_string(node(handle.pid))
      end

    RemoteSession.new(host, handle.session_id, :connected, 0)
    |> RemoteSession.at(Atom.to_string(handle.node || node(handle.pid)))
  end

  defp install_subagent(state, handle, result, working_folder \\ nil, remote_session \\ nil)

  defp install_subagent(state, handle, :ok, working_folder, remote_session) do
    conversation =
      handle.session_id
      |> Conversation.new(UIState.new())
      |> Conversation.attach(handle.pid)
      |> Conversation.set_working_folder(working_folder)
      |> Conversation.set_remote_session(remote_session)

    state
    |> Conversations.open(conversation)
    |> MingaEditor.Agent.TaskWorkflow.follow_subagent(handle)
    |> MingaEditor.schedule_render(16)
  end

  defp install_subagent(state, handle, {:error, reason}, _working_folder, _remote_session) do
    Minga.Log.warning(
      :agent,
      "[Agent] Ignored background sub-agent #{handle.session_id} (#{inspect(handle.pid)}): #{inspect(reason)}"
    )

    state
  end

  @spec subscribe_to_restarted_session(
          EditorState.t(),
          pid(),
          SessionManager.SessionRestartedEvent.t()
        ) :: :ok | :stale
  defp subscribe_to_restarted_session(
         state,
         target_pid,
         %SessionManager.SessionRestartedEvent{} = event
       ) do
    case subscribe_to_session(state, target_pid) do
      :ok ->
        :ok

      {:error, reason} ->
        log_stale_agent_session_restart(event, {:subscribe_failed, reason})
        :stale
    end
  end

  # Subscribes to a local session through the agent stream coalescer (#2289) so
  # token deltas are batched before reaching the Editor mailbox. Falls back to a
  # direct Editor subscription if the coalescer is not running (e.g. headless
  # boot races); correctness is unaffected, only mailbox pressure.
  @spec subscribe_to_session(EditorState.t(), pid(), keyword()) :: :ok | {:error, term()}
  defp subscribe_to_session(state, pid, opts \\ [questions?: true]) do
    subscribe_through_ingest(state.agent_connection.agent_ingest, pid, opts)
  catch
    :exit, reason -> {:error, reason}
  end

  @spec subscribe_through_ingest(pid() | nil, pid(), keyword()) :: :ok | {:error, term()}
  defp subscribe_through_ingest(_, pid, _) when node(pid) != node(),
    do: {:error, :missing_remote_credentials}

  defp subscribe_through_ingest(ingest, pid, opts) when is_pid(ingest),
    do: MingaEditor.Agent.Ingest.subscribe_session(ingest, pid, opts)

  defp subscribe_through_ingest(_ingest, pid, _opts) do
    # minga:allow-blocking — Editor, only when Ingest is down during a session restart
    AgentSession.subscribe(pid, self(), questions?: true)
  end

  @spec note_matching_conversation_status(EditorState.t(), String.t(), pid()) :: EditorState.t()
  defp note_matching_conversation_status(state, id, session_pid) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{session: ^session_pid}} ->
        EditorState.note_conversation_status_event(state, id)

      _other ->
        state
    end
  end

  @spec log_stale_agent_session_restart(SessionManager.SessionRestartedEvent.t(), term()) :: :ok
  defp log_stale_agent_session_restart(%SessionManager.SessionRestartedEvent{} = event, reason) do
    Minga.Log.warning(
      :agent,
      "[Agent] Ignored restart for session #{event.session_id} (#{inspect(event.old_pid)} -> #{inspect(event.new_pid)}) after #{inspect(event.reason)}: #{inspect(reason)}"
    )

    :ok
  end

  # ── Private helpers ──────────────────────────────────────────────────────────

  @spec apply_lsp_status(EditorState.t(), Events.LspStatusEvent.t()) :: LSPState.t()
  defp apply_lsp_status(
         state,
         %Events.LspStatusEvent{
           name: name,
           status: :ready,
           uri: "file://" <> _ = uri,
           reconciliation_ref: nil
         } = event
       ) do
    if LSPState.failed_server?(state.lsp, {name, uri}) do
      ref = make_ref()
      SyncServer.reconcile_recovery({name, SyncServer.uri_to_path(uri)}, ref)
      LSPState.begin_reconciliation(state.lsp, {name, uri}, ref)
    else
      LSPState.update_server_status(state.lsp, event)
    end
  end

  defp apply_lsp_status(state, event), do: LSPState.update_server_status(state.lsp, event)

  @spec option_source_matches?(GenServer.server(), GenServer.server()) :: boolean()
  defp option_source_matches?(source, server) when source == server, do: true

  defp option_source_matches?(source, server) when is_atom(source) and is_pid(server),
    do: Process.whereis(source) == server

  defp option_source_matches?(source, server) when is_pid(source) and is_atom(server),
    do: Process.whereis(server) == source

  defp option_source_matches?(_source, _server), do: false

  # ── Remote / distribution helpers ────────────────────────────────────────────

  @spec handle_node_connected(EditorState.t(), NodeConnectedEvent.t()) :: EditorState.t()
  defp handle_node_connected(state, %{server_name: server_name, node: remote_node} = event) do
    case Minga.Distribution.ConnectionManager.connected(server_name, state.remote.manager) do
      %{node: ^remote_node} = row when row == event.destination or row == event.resumed ->
        %{
          state
          | feedback: Feedback.clear_remote_upgrade_required(state.feedback, server_name),
            remote: Remote.put_server_status(state.remote, server_name, :connected)
        }
        |> MingaEditor.Commands.RemoteHosts.resume(event.resumed)
        |> RemoteStatusCheck.schedule(server_name, remote_node)
        |> Discovery.start(row)
        |> MingaEditor.Shell.Traditional.HostsDrawerWorkflow.refresh_if_shown()

      _ ->
        state
    end
  end

  @spec handle_node_disconnected(EditorState.t(), NodeDisconnectedEvent.t()) :: EditorState.t()
  defp handle_node_disconnected(state, %{server_name: server_name} = event) do
    state = Operation.reconcile(state)
    state = MingaEditor.Commands.RemoteFiles.disconnect(state, event.destination)

    case Minga.Distribution.ConnectionManager.connected(server_name, state.remote.manager) do
      %{node: peer} = row
      when peer != event.node or (event.destination != nil and row != event.destination) ->
        # A replacement may already be current. Only retire the previous attempt's drivers.
        if event.destination, do: disconnect_remote_conversations(state, event), else: state

      _ ->
        retire_node(state, event)
    end
  end

  defp retire_node(state, %{server_name: server_name, node: node} = event) do
    state =
      state
      |> MingaEditor.Shell.Workflow.ensure_available()
      |> MingaEditor.Agent.SubagentPeekSession.node_disconnected(node)
      |> MingaEditor.Agent.TaskWorkflow.node_disconnected(node)

    {remote, retired} = Remote.disconnect_attaches(state.remote, server_name)

    for {_server, _id, _session, endpoint} <- retired,
        do: MingaEditor.Remote.SessionClient.Attachment.retire(endpoint)

    state = %{
      state
      | feedback: Feedback.clear_remote_host_connection(state.feedback, server_name),
        remote: Remote.put_server_status(remote, server_name, :disconnected)
    }

    state =
      state
      |> disconnect_remote_conversations(event)
      |> Discovery.disconnect(server_name)
      |> MingaEditor.Shell.Traditional.HostsDrawerWorkflow.refresh_if_shown()

    if active_remote_server?(state, server_name) and is_pid(Conversations.session(state)) do
      state
      |> project_active_remote_unavailable()
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_spinner_stop()
      |> then(fn state ->
        MingaEditor.Shell.Traditional.Workflow.install_agent_state(
          state,
          (&AgentState.set_error(&1, "[#{server_name}] disconnected.")).(
            MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)
          )
        )
      end)
      |> MingaEditor.Shell.Traditional.NoticeWorkflow.publish("[#{server_name}] disconnected.")
    else
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        state,
        "[#{server_name}] disconnected."
      )
    end
  end

  @spec disconnect_remote_conversations(EditorState.t(), NodeDisconnectedEvent.t()) ::
          EditorState.t()
  defp disconnect_remote_conversations(state, %{server_name: server, node: peer} = event) do
    Enum.reduce(state.conversations, state, fn
      {id,
       %Conversation{
         session: session,
         remote_driver: driver,
         remote_session: %RemoteSession{server_name: ^server, activation: :idle} = remote
       }},
      acc
      when is_pid(session) and node(session) == peer and
             (is_nil(driver) or is_nil(driver.destination) or is_nil(event.destination) or
                driver.destination == event.destination) and
             (remote.connection_status == :connected or
                remote.retry_revision == :awaiting_nodedown) ->
        # Session DOWN and the manager's nodedown can arrive in either order.
        # A passive restored reference has no live Session and gets no retry.
        retire_remote_driver(driver)
        disconnected = RemoteSession.set_connection_status(remote, :disconnected)
        disconnected = %{disconnected | retry_revision: event.retry_revision}

        acc
        |> Conversations.update(id, fn entry ->
          ui = entry.ui |> UIState.restore_chat(:unavailable) |> UIState.set_input_focused(false)

          entry
          |> Conversation.set_remote_driver(nil)
          |> Conversation.set_remote_session(disconnected)
          |> Conversation.set_ui(ui)
        end)
        |> MingaEditor.Agent.DraftWorkflow.flush_held_image_attaches(id, :disconnected)

      _other, acc ->
        acc
    end)
  end

  @spec project_active_remote_unavailable(EditorState.t()) :: EditorState.t()
  defp project_active_remote_unavailable(state) do
    session = MingaEditor.State.Conversations.session(state)
    SessionEventWorkflow.session_unreachable(state, session, :unavailable)
  end

  @spec active_remote_server?(EditorState.t(), String.t()) :: boolean()
  defp active_remote_server?(%EditorState{last_conversation: id} = state, server)
       when is_binary(id) do
    match?(
      {:ok, %Conversation{remote_session: %RemoteSession{server_name: ^server}}},
      Conversations.fetch(state, id)
    )
  end

  defp active_remote_server?(%EditorState{}, _server), do: false
end
