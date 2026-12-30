defmodule MingaEditor.Agent.StatusEventWorkflow do
  @moduledoc """
  Applies agent status and context-pressure events.

  Raw status drives execution activity and the spinner. Calculated display status updates workspace caches by the originating Session. Compaction is the Session's own decision, so context usage only updates the estimate shown.
  """

  alias MingaEditor.Agent.Activity
  alias MingaEditor.Agent.UIState
  alias MingaEditor.AgentLifecycle
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.Workflow, as: TraditionalWorkflow
  alias MingaEditor.Shell.Workflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.{Conversation, Conversations}

  @doc "Synchronizes a foreground agent status and its dependent UI state."
  @spec status_changed(EditorState.t(), AgentState.display_status()) :: EditorState.t()
  def status_changed(%EditorState{} = state, status),
    do: status_changed(state, Conversations.session(state), status)

  @doc "Synchronizes a foreground agent status for the originating `session_pid` and runs any pending tool-requested project move when it becomes idle."
  @spec status_changed(EditorState.t(), pid() | nil, AgentState.display_status()) ::
          EditorState.t()
  def status_changed(%EditorState{} = state, session_pid, status) do
    state = note_status_event_for_session(state, session_pid)

    state
    |> maybe_clear_working_error(session_pid, status)
    |> transition_status(status)
    |> sync_settled_conversation_status(session_pid, status)
    |> MingaEditor.Agent.ProjectMove.run_pending_if_idle(session_pid, status)
    |> MingaEditor.schedule_render(16)
    |> log_status(status)
  end

  @spec maybe_clear_working_error(EditorState.t(), pid() | nil, AgentState.display_status()) ::
          EditorState.t()
  defp maybe_clear_working_error(state, session_pid, status)
       when status in [:thinking, :tool_executing],
       do: MingaEditor.Commands.AgentSession.clear_restored_home_draft_error(state, session_pid)

  defp maybe_clear_working_error(state, _session_pid, _status), do: state

  @doc "Updates presentation caches without changing execution status."
  @spec display_status_changed(EditorState.t(), pid(), AgentState.display_status()) ::
          EditorState.t()
  def display_status_changed(%EditorState{} = state, session, status) when is_pid(session) do
    state = sync_shell_agent_status(state, session, status)
    id = Conversations.id_for_session(state, session)

    state =
      if is_binary(id) do
        state
        |> EditorState.note_conversation_status_event(id)
        |> Conversations.update(id, &Conversation.set_status(&1, status))
      else
        state
      end

    state
    |> apply_spinner_status(status)
    |> MingaEditor.Agent.ProjectMove.run_pending_if_idle(session, status)
    |> MingaEditor.schedule_render(16)
  end

  @spec note_status_event_for_session(EditorState.t(), pid() | nil) :: EditorState.t()
  defp note_status_event_for_session(state, session_pid) when is_pid(session_pid) do
    case Conversations.id_for_session(state, session_pid) do
      id when is_binary(id) -> EditorState.note_conversation_status_event(state, id)
      _other -> state
    end
  end

  defp note_status_event_for_session(state, _session_pid), do: state

  @doc "Updates the exact queue submission fence for the attached foreground Session."
  @spec queue_target_changed(EditorState.t(), pid(), MingaAgent.Session.queue_target() | nil) ::
          EditorState.t()
  def queue_target_changed(%EditorState{} = state, session, target) do
    with ^session <- MingaEditor.State.Conversations.session(state),
         agent = TraditionalState.agent(state.shell_runtime.state),
         updated when updated != agent <- AgentState.project_queue_target(agent, session, target) do
      state
      |> TraditionalWorkflow.install_agent_state(updated)
      |> MingaEditor.schedule_render(16)
    else
      _stale_or_unchanged -> state
    end
  end

  @doc "Installs only the active attached Session's Stop target."
  @spec stop_target_changed(EditorState.t(), pid(), {String.t(), String.t()} | nil) ::
          EditorState.t()
  def stop_target_changed(%EditorState{} = state, session, target) do
    if session == Conversations.session(state) do
      agent = TraditionalState.agent(state.shell_runtime.state)
      updated = AgentState.project_stop_target(agent, session, target)

      state =
        if updated == agent do
          state
        else
          state
          |> TraditionalWorkflow.install_agent_state(updated)
          |> MingaEditor.schedule_render(16)
        end

      # The target is for input routing, not a fence for transcript content. Ask the Session for its atomic view.
      if target == nil do
        state
        |> AgentLifecycle.sync_transcript()
        |> MingaEditor.Agent.ProjectMove.run_pending_if_idle(session, :idle)
      else
        state
      end
    else
      state
    end
  end

  @doc "Installs only the active attached Session's Continue target."
  @spec continue_target_changed(EditorState.t(), pid(), {String.t(), String.t()} | nil) ::
          EditorState.t()
  def continue_target_changed(%EditorState{} = state, session, target) do
    with ^session <- MingaEditor.State.Conversations.session(state),
         agent = TraditionalState.agent(state.shell_runtime.state),
         updated when updated != agent <-
           AgentState.project_continue_target(agent, session, target) do
      state
      |> TraditionalWorkflow.install_agent_state(updated)
      |> MingaEditor.schedule_render(16)
    else
      _stale_or_unchanged -> state
    end
  end

  @doc "Installs only the active attached Session's send-error recovery offer."
  @spec send_error_recovery_changed(
          EditorState.t(),
          pid(),
          Minga.RenderModel.UI.AgentChat.SendErrorRecovery.t() | nil
        ) :: EditorState.t()
  def send_error_recovery_changed(%EditorState{} = state, session, recovery) do
    with ^session <- MingaEditor.State.Conversations.session(state),
         agent = TraditionalState.agent(state.shell_runtime.state),
         updated when updated != agent <-
           AgentState.project_send_error_recovery(agent, session, recovery) do
      state
      |> TraditionalWorkflow.install_agent_state(updated)
      |> MingaEditor.schedule_render(16)
    else
      _stale_or_unchanged -> state
    end
  end

  @doc "Projects replayed raw status using the current live approval attachment."
  @spec replay_status_changed(EditorState.t(), pid(), AgentState.display_status()) ::
          EditorState.t()
  def replay_status_changed(%EditorState{} = state, session, status) when is_pid(session) do
    state = status_changed(state, session, status)
    display_status_changed(state, session, project_display_status(state, status))
  end

  @doc """
  Records the context usage shown for the agent: the total, the model's window (nil when
  unknown), and the provider-reported part (nil when the whole total is estimated).
  """
  @spec context_usage(
          EditorState.t(),
          non_neg_integer(),
          non_neg_integer() | nil,
          non_neg_integer() | nil
        ) :: EditorState.t()
  def context_usage(%EditorState{} = state, tokens, context_limit, reported \\ nil) do
    window = if is_integer(context_limit) and context_limit > 0, do: context_limit

    state
    |> TraditionalWorkflow.install_agent_ui(
      UIState.record_context_estimate(state.workspace.agent_ui, tokens, reported, window)
    )
    |> MingaEditor.schedule_render(16)
  end

  @spec sync_settled_conversation_status(
          EditorState.t(),
          pid() | nil,
          AgentState.display_status()
        ) ::
          EditorState.t()
  defp sync_settled_conversation_status(state, session_pid, status)
       when is_pid(session_pid) and status in [:idle, :stopped, :error] do
    id = Conversations.id_for_session(state, session_pid)
    Conversations.update(state, id, &Conversation.set_status(&1, status))
  end

  defp sync_settled_conversation_status(state, _session_pid, _status), do: state

  @spec transition_status(EditorState.t(), AgentState.display_status()) :: EditorState.t()
  defp transition_status(state, status) do
    state = TraditionalWorkflow.install_agent_status(state, status)
    state = update_turn_activity(state, status)
    state = update_spinner(state, status)
    Workflow.ensure_available(state)
  end

  @spec update_turn_activity(EditorState.t(), AgentState.display_status()) :: EditorState.t()
  defp update_turn_activity(state, status),
    do: update_activity(state, &Activity.apply_status(&1, status))

  @spec update_spinner(EditorState.t(), AgentState.display_status()) :: EditorState.t()
  defp update_spinner(state, status),
    do: apply_spinner_status(state, project_display_status(state, status))

  @spec project_display_status(EditorState.t(), AgentState.display_status()) ::
          AgentState.display_status()
  defp project_display_status(
         %EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell_state}},
         _fallback
       ),
       do: MingaEditor.State.Agent.display_status(TraditionalState.agent(shell_state))

  defp project_display_status(_state, fallback), do: fallback

  @spec apply_spinner_status(EditorState.t(), AgentState.display_status()) :: EditorState.t()
  defp apply_spinner_status(state, status) when status in [:thinking, :tool_executing],
    do: TraditionalWorkflow.install_agent_spinner_start(state)

  defp apply_spinner_status(state, _status),
    do: TraditionalWorkflow.install_agent_spinner_stop(state)

  @spec log_status(EditorState.t(), AgentState.display_status()) :: EditorState.t()
  defp log_status(state, :error) do
    Minga.Log.info(:editor, "Agent: error")
    state
  end

  defp log_status(state, _status), do: state

  @spec update_activity(EditorState.t(), (Activity.t() -> Activity.t())) :: EditorState.t()
  defp update_activity(state, fun) when is_function(fun, 1) do
    TraditionalWorkflow.install_agent_ui(
      state,
      (fn ui -> UIState.replace_activity(ui, fun.(ui.activity)) end).(state.workspace.agent_ui)
    )
  end

  @spec sync_shell_agent_status(EditorState.t(), pid(), AgentState.display_status()) ::
          EditorState.t()
  defp sync_shell_agent_status(state, session, status) do
    runtime =
      Runtime.sync_agent_status(
        state.shell_runtime,
        Workflow.resolved_entries(state),
        session,
        status
      )

    %{state | shell_runtime: runtime}
  end
end
