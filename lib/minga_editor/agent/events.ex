defmodule MingaEditor.Agent.Events do
  @moduledoc """
  Routes foreground agent events to focused, process-free workflows.

  Live events enter the same domain-family dispatch. The Editor remains the only mailbox owner, and each workflow directly composes owner transitions with rendering, synchronization, logging, or compaction.
  """

  alias MingaAgent.ModelSelection
  alias MingaEditor.Agent.FileChange
  alias MingaEditor.Agent.FileEventWorkflow
  alias MingaEditor.Agent.SessionEventWorkflow
  alias MingaEditor.Agent.StatusEventWorkflow
  alias MingaEditor.Agent.StreamEventWorkflow
  alias MingaEditor.Agent.ToolEventWorkflow
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Shell.Traditional.Workflow, as: TraditionalWorkflow
  alias MingaEditor.State, as: EditorState

  @doc "Applies one foreground session event with its originating Session identity."
  @spec dispatch(EditorState.t(), pid(), term()) :: EditorState.t()
  def dispatch(%EditorState{} = state, session_pid, {:status_changed, status}),
    do: StatusEventWorkflow.status_changed(state, session_pid, status)

  def dispatch(%EditorState{} = state, session_pid, {:display_status_changed, status}),
    do: StatusEventWorkflow.display_status_changed(state, session_pid, status)

  def dispatch(%EditorState{} = state, session_pid, {:queue_target_changed, target}),
    do: StatusEventWorkflow.queue_target_changed(state, session_pid, target)

  def dispatch(%EditorState{} = state, session_pid, {:stop_target_changed, target}),
    do: StatusEventWorkflow.stop_target_changed(state, session_pid, target)

  def dispatch(%EditorState{} = state, session_pid, {:continue_target_changed, target}),
    do: StatusEventWorkflow.continue_target_changed(state, session_pid, target)

  def dispatch(%EditorState{} = state, session_pid, {:send_error_recovery_changed, recovery}),
    do: StatusEventWorkflow.send_error_recovery_changed(state, session_pid, recovery)

  def dispatch(%EditorState{} = state, session_pid, :compaction_settled),
    do: MingaEditor.Agent.ProjectMove.run_pending_if_idle(state, session_pid, :idle)

  def dispatch(%EditorState{} = state, _session_pid, {:text_delta, _delta} = event),
    do: StreamEventWorkflow.delta(state, event)

  def dispatch(%EditorState{} = state, _session_pid, {:thinking_delta, _delta} = event),
    do: StreamEventWorkflow.delta(state, event)

  def dispatch(%EditorState{} = state, _session_pid, :messages_changed),
    do: StreamEventWorkflow.messages_changed(state)

  def dispatch(
        %EditorState{} = state,
        session_pid,
        {:tool_started, %MingaAgent.Event.ToolStart{execution: :running} = event} = msg
      ),
      do:
        state
        |> MingaEditor.Commands.AgentSession.maybe_clear_pending_home_draft(session_pid, msg)
        |> ToolEventWorkflow.started(event.tool_call_id, event.name, event.args)

  def dispatch(%EditorState{} = state, session_pid, {:tool_executing, id, name, args} = msg),
    do:
      state
      |> MingaEditor.Commands.AgentSession.maybe_clear_pending_home_draft(session_pid, msg)
      |> ToolEventWorkflow.started(id, name, args)

  def dispatch(
        %EditorState{} = state,
        _session_pid,
        {:tool_ended, %MingaAgent.Event.ToolEnd{} = event}
      ),
      do: ToolEventWorkflow.ended(state, event)

  def dispatch(%EditorState{} = state, _session_pid, {:tool_interrupted, tool_call_id}),
    do: ToolEventWorkflow.interrupted(state, tool_call_id)

  # The task already shows the wait (`MingaEditor.Agent.Tasks.Entry`); the frame only needs drawing.
  def dispatch(%EditorState{} = state, _session_pid, {:tool_waiting_for_save, _id, _path}),
    do: MingaEditor.schedule_render(state, 16)

  def dispatch(
        %EditorState{} = state,
        pid,
        {:file_changed, conversation, path, before_content, after_content, tool_call_id,
         tool_name}
      ) do
    case state.workspace.agent_ui.connection do
      %{target: %{session: ^pid}, conversation: ^conversation} when is_reference(conversation) ->
        dispatch(
          state,
          pid,
          {:file_changed, path, before_content, after_content, tool_call_id, tool_name}
        )

      _other ->
        state
    end
  end

  def dispatch(
        %EditorState{} = state,
        session_pid,
        {:file_changed, path, before_content, after_content, tool_call_id, tool_name}
      ) do
    driver = MingaEditor.Remote.SessionClient.driver(state, session_pid)
    source = MingaEditor.Remote.SessionClient.target(driver, session_pid)

    FileEventWorkflow.changed(
      state,
      %FileChange{
        path: path,
        before_content: before_content,
        after_content: after_content,
        tool_call_id: tool_call_id,
        tool_name: tool_name
      },
      source
    )
  end

  def dispatch(%EditorState{} = state, session_pid, {:approval_pending, approval} = msg),
    do:
      state
      |> MingaEditor.Commands.AgentSession.maybe_clear_pending_home_draft(session_pid, msg)
      |> SessionEventWorkflow.approval_pending(session_pid, approval)

  def dispatch(%EditorState{} = state, session_pid, {:approval_resolved, target, decision}),
    do: SessionEventWorkflow.approval_resolved(state, session_pid, target, decision)

  def dispatch(
        %EditorState{} = state,
        session_pid,
        {:question_requested, target, question} = msg
      ),
      do:
        state
        |> MingaEditor.Commands.AgentSession.maybe_clear_pending_home_draft(session_pid, msg)
        |> SessionEventWorkflow.question_requested(session_pid, target, question)

  def dispatch(%EditorState{} = state, session_pid, {event, target})
      when event in [:question_answered, :question_cancelled, :question_interrupted],
      do: SessionEventWorkflow.question_retired(state, session_pid, target)

  def dispatch(%EditorState{} = state, session_pid, {:error, message}),
    do: SessionEventWorkflow.error(state, session_pid, message)

  def dispatch(%EditorState{} = state, session_pid, event)
      when event in [:turn_completed, :turn_aborted],
      do:
        state
        |> MingaEditor.Commands.AgentSession.clear_pending_home_draft(session_pid)
        |> MingaEditor.Commands.AgentSession.clear_restored_home_draft_error(session_pid)

  def dispatch(%EditorState{} = state, _session_pid, {:model_limit_reached, message}),
    do:
      state
      |> MingaEditor.Handlers.Notifications.model_limit_reached(message)
      |> MingaEditor.schedule_render(16)

  def dispatch(%EditorState{} = state, _session_pid, {:conversation_read_only, line})
      when is_binary(line),
      do:
        state
        |> MingaEditor.Handlers.Notifications.conversation_read_only(line)
        |> MingaEditor.schedule_render(16)

  def dispatch(%EditorState{} = state, _session_pid, :conversation_continues),
    do:
      state
      |> MingaEditor.Handlers.Notifications.dismiss_conversation_read_only()
      |> MingaEditor.schedule_render(16)

  def dispatch(
        %EditorState{} = state,
        session_pid,
        {:connection_changed, %MingaAgent.Session.ConnectionSnapshot{} = connection}
      ),
      do: SessionEventWorkflow.connection_changed(state, session_pid, connection)

  def dispatch(%EditorState{} = state, _session_pid, {:credentials_status, configured?}),
    do: SessionEventWorkflow.credentials_status(state, configured?)

  def dispatch(
        %EditorState{} = state,
        _session_pid,
        {:model_selection_changed, %ModelSelection{} = selection}
      ),
      do: apply_model_selection(state, selection)

  def dispatch(
        %EditorState{} = state,
        _session_pid,
        {:model_selection_rejected, %ModelSelection{}, message}
      )
      when is_binary(message),
      do: reject_model_selection(state, message)

  def dispatch(%EditorState{} = state, _session_pid, {:todo_plan_updated, todos}),
    do: ToolEventWorkflow.todo_plan_updated(state, todos)

  def dispatch(
        %EditorState{} = state,
        _session_pid,
        {:context_usage, tokens, context_limit, reported_tokens, estimation_method}
      ),
      do:
        StatusEventWorkflow.context_usage(
          state,
          tokens,
          context_limit,
          if(estimation_method == :reported, do: reported_tokens)
        )

  # Backward compatibility for persisted event records that use the 3-element tuple.
  def dispatch(
        %EditorState{} = state,
        _session_pid,
        {:context_usage, estimated_tokens, context_limit}
      ),
      do: StatusEventWorkflow.context_usage(state, estimated_tokens, context_limit)

  def dispatch(%EditorState{} = state, _session_pid, {:child_activity, _task_id, _activity}),
    do: MingaEditor.schedule_render(state, 16)

  def dispatch(%EditorState{} = state, session_pid, {:prompt_queued, content, queue_type}),
    do: SessionEventWorkflow.prompt_queued(state, session_pid, content, queue_type)

  def dispatch(%EditorState{} = state, session_pid, :queues_recalled),
    do: SessionEventWorkflow.queues_recalled(state, session_pid)

  def dispatch(
        %EditorState{} = state,
        session_pid,
        {:move_to_project_requested, session_id, _canonical_path, _create?,
         %MingaAgent.ToolApproval.MoveBinding{} = binding}
      )
      when is_binary(session_id) do
    case MingaEditor.State.Conversations.fetch(state, session_id) do
      {:ok, %{session: ^session_pid}} ->
        MingaEditor.Agent.ProjectMove.handle_tool_request(state, session_id, binding)

      _other ->
        state
    end
  end

  def dispatch(
        %EditorState{} = state,
        session_pid,
        {:move_to_project_requested, session_id, canonical_path, create?}
      )
      when is_binary(session_id) and is_binary(canonical_path) and is_boolean(create?) do
    case MingaEditor.State.Conversations.fetch(state, session_id) do
      {:ok, %{session: ^session_pid}} ->
        MingaEditor.Agent.ProjectMove.handle_tool_request(
          state,
          session_id,
          canonical_path,
          create?
        )

      _other ->
        state
    end
  end

  def dispatch(
        %EditorState{} = state,
        session_pid,
        {:thinking_level_result, payload}
      ) do
    if session_pid == MingaEditor.State.Conversations.session(state) do
      state
      |> MingaEditor.Commands.Agent.apply_thinking_level_result(session_pid, payload)
      |> MingaEditor.schedule_render(16)
    else
      state
    end
  end

  def dispatch(%EditorState{} = state, session_pid, {:compact_error, reason}) do
    if session_pid == MingaEditor.State.Conversations.session(state) do
      message = if is_binary(reason), do: reason, else: inspect(reason)

      state
      |> MingaEditor.Shell.Traditional.NoticeWorkflow.publish(message)
      |> MingaEditor.schedule_render(16)
    else
      state
    end
  end

  def dispatch(%EditorState{} = state, session_pid, {:context_usage_report, usage})
      when is_map(usage) do
    if session_pid == MingaEditor.State.Conversations.session(state) do
      state
      |> MingaEditor.Agent.SlashCommand.apply_context_usage(session_pid, usage)
      |> MingaEditor.schedule_render(16)
    else
      state
    end
  end

  def dispatch(%EditorState{} = state, session_pid, {:usage_summary, summary})
      when is_map(summary) do
    if session_pid == MingaEditor.State.Conversations.session(state) do
      state
      |> MingaEditor.Commands.Agent.apply_usage_summary(session_pid, summary)
      |> MingaEditor.schedule_render(16)
    else
      state
    end
  end

  def dispatch(
        %EditorState{} = state,
        session_pid,
        {:working_folder_changed, session_id, folder}
      )
      when is_binary(session_id),
      do:
        MingaEditor.Agent.ProjectMove.working_folder_changed(
          state,
          session_pid,
          session_id,
          folder
        )

  def dispatch(
        %EditorState{} = state,
        session_pid,
        {:tool_worktree_changed, session_id, folder}
      )
      when is_binary(session_id) do
    if MingaEditor.State.Conversations.id_for_session(state, session_pid) == session_id do
      state
      |> MingaEditor.State.Conversations.update(
        session_id,
        &MingaEditor.State.Conversation.set_working_folder(&1, folder)
      )
      |> MingaEditor.schedule_render(16)
    else
      state
    end
  end

  def dispatch(%EditorState{} = state, _session_pid, _unknown), do: state

  @spec reject_model_selection(EditorState.t(), String.t()) :: EditorState.t()
  defp reject_model_selection(%EditorState{} = state, message) do
    agent_ui = UIState.push_toast(state.workspace.agent_ui, message, :error)

    state
    |> TraditionalWorkflow.install_agent_ui(agent_ui)
    |> MingaEditor.schedule_render(16)
  end

  @spec apply_model_selection(EditorState.t(), ModelSelection.t()) :: EditorState.t()
  defp apply_model_selection(%EditorState{} = state, %ModelSelection{} = selection) do
    current_ui = state.workspace.agent_ui

    case UIState.project_model_selection(current_ui, selection) do
      ^current_ui ->
        state

      agent_ui ->
        route = selection.route

        message =
          "Model activated: #{route.display_name} via " <>
            "#{route.model_provider}/#{route.execution.wire_protocol}"

        state
        |> TraditionalWorkflow.install_agent_ui(UIState.push_toast(agent_ui, message, :info))
        |> MingaEditor.schedule_render(16)
    end
  end

  @doc "Applies one coalesced agent stream batch without changing mailbox ownership."
  @spec dispatch_batch(EditorState.t(), [term()]) :: EditorState.t()
  def dispatch_batch(%EditorState{} = state, batch) when is_list(batch),
    do: StreamEventWorkflow.batch(state, batch)
end
