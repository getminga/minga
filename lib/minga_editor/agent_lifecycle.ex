defmodule MingaEditor.AgentLifecycle do
  @moduledoc """
  Agent session lifecycle helpers for the Editor GenServer.

  Handles agent session startup, auto-context loading, semantic transcript
  caching, and tab label updates. These are called by the
  Editor during init, file open, and surface effect processing.

  These orchestration workflows start or query session and prompt processes, then install state through its owners.
  """

  alias MingaAgent.Checklist
  alias MingaEditor.Agent.Activity
  alias MingaEditor.Agent.EditTimeline
  alias MingaEditor.Agent.QuestionResponse
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.MarkdownHighlight
  alias MingaEditor.Agent.QueueWorkflow
  alias MingaEditor.Agent.Transcript
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaAgent.Config, as: AgentConfig
  alias MingaAgent.Session, as: AgentSession
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaAgent.Session.Transcript.{Changes, Cursor, Snapshot}
  alias MingaEditor.Agent.UIState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.{Conversation, Conversations}
  @type state :: EditorState.t()

  # Maximum characters of tool call result to send for styled rendering.
  # Matches the truncation in Transcript.message_to_markdown/1.
  @max_styled_result_chars 500

  @doc "Rebuilds the active agent presentation from its authoritative session snapshot."
  @spec rebuild_agent_from_session(state(), pid()) :: state()

  def rebuild_agent_from_session(state, session)
      when is_pid(session) and node(session) != node() do
    MingaEditor.Remote.Operation.session(state, session, __MODULE__, session, fn ->
      safe_editor_snapshot(session)
    end)
  end

  def rebuild_agent_from_session(state, session_pid) when is_pid(session_pid) do
    case Conversations.id_for_session(state, session_pid) do
      owner when is_binary(owner) and owner != state.last_conversation ->
        rebuild_background_conversation(state, owner, session_pid)

      _front_or_unregistered ->
        case safe_editor_snapshot(session_pid) do
          nil -> install_unavailable_chat(state)
          snapshot -> apply_session_snapshot(state, session_pid, snapshot)
        end
    end
  end

  @doc "Rebuilds a background conversation's UI and draft binding without touching the front workspace."
  @spec rebuild_background_conversation(state(), Conversation.id(), pid()) :: state()
  def rebuild_background_conversation(state, owner, session)
      when is_binary(owner) and is_pid(session) and node(session) != node() do
    MingaEditor.Remote.Operation.session(state, session, __MODULE__, session, fn ->
      safe_editor_snapshot(session)
    end)
  end

  def rebuild_background_conversation(state, owner, session_pid)
      when is_binary(owner) and is_pid(session_pid) do
    case safe_editor_snapshot(session_pid) do
      nil ->
        case Conversations.fetch(state, owner) do
          {:ok, %Conversation{ui: ui}} ->
            Conversations.put_ui(state, owner, UIState.transition_chat(ui, :unavailable))

          :error ->
            state
        end

      snapshot ->
        apply_background_snapshot(state, owner, session_pid, snapshot)
    end
  end

  @behaviour MingaEditor.Remote.Operation
  @impl true
  @spec remote_result(state(), pid(), term()) :: state()
  def remote_result(state, session, snapshot) when is_map(snapshot) do
    cond do
      Conversations.session(state) == session ->
        apply_session_snapshot(state, session, snapshot)

      is_binary(Conversations.id_for_session(state, session)) ->
        owner = Conversations.id_for_session(state, session)
        apply_background_snapshot(state, owner, session, snapshot)

      true ->
        state
    end
  end

  def remote_result(state, _session, _snapshot), do: state

  @spec install_unavailable_chat(state()) :: state()
  defp install_unavailable_chat(state) do
    state
    |> MingaEditor.Shell.Traditional.Workflow.install_agent_cache_reset()
    |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
      UIState.transition_chat(state.workspace.agent_ui, :unavailable)
    )
  end

  @doc "Hydrates execution and resolved model facts without replaying activation effects."
  @spec apply_session_snapshot(state(), pid(), AgentSession.editor_snapshot()) :: state()
  def apply_session_snapshot(state, session_pid, snapshot) when is_pid(session_pid) do
    agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)

    error =
      Map.get(snapshot, :error) ||
        MingaEditor.State.Conversations.restored_home_draft_error(state, session_pid)

    agent =
      agent
      |> AgentState.apply_session_snapshot(
        session_pid,
        Map.get(snapshot, :status, :idle),
        Map.get(snapshot, :pending_approval),
        error,
        Map.get(snapshot, :active_tool_name)
      )
      |> AgentState.project_question(
        session_pid,
        Map.get(snapshot, :pending_question),
        QuestionResponse.monotonic_now(state)
      )
      |> AgentState.project_queue_target(session_pid, Map.get(snapshot, :queue_target))
      |> AgentState.project_stop_target(session_pid, Map.get(snapshot, :stop_target))
      |> AgentState.project_continue_target(session_pid, Map.get(snapshot, :continue_target))
      |> AgentState.project_send_error_recovery(
        session_pid,
        Map.get(snapshot, :send_error_recovery)
      )

    ui = project_ui_snapshot(state.workspace.agent_ui, session_pid, snapshot)

    state
    |> MingaEditor.Shell.Traditional.Workflow.install_agent_state(agent)
    |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(ui)
    |> project_working_folder(session_pid, snapshot)
    |> TaskWorkflow.hydrate(session_pid, snapshot)
    |> QueueWorkflow.refresh(session_pid)
  end

  @spec apply_background_snapshot(
          state(),
          Conversation.id(),
          pid(),
          AgentSession.editor_snapshot()
        ) :: state()
  defp apply_background_snapshot(state, owner, session_pid, snapshot) do
    case Conversations.fetch(state, owner) do
      {:ok, %Conversation{ui: ui}} ->
        projected = project_ui_snapshot(ui, session_pid, snapshot)

        state
        |> Conversations.put_ui(owner, projected)
        |> MingaEditor.Agent.DraftWorkflow.bind(owner)
        |> project_working_folder(session_pid, snapshot)
        |> TaskWorkflow.hydrate(session_pid, snapshot)
        |> QueueWorkflow.refresh(session_pid)

      :error ->
        state
    end
  end

  @spec project_ui_snapshot(UIState.t(), pid(), AgentSession.editor_snapshot()) :: UIState.t()
  defp project_ui_snapshot(ui, session_pid, snapshot) do
    panel =
      Panel.set_credential_readiness(
        ui.panel,
        Map.get(snapshot, :credential_readiness, ui.panel.credential_readiness)
      )

    ui =
      ui
      |> UIState.replace_panel(panel)
      |> UIState.project_model_selection(Map.get(snapshot, :model_selection))
      |> UIState.replace_activity(
        Activity.restore_running_tools(ui.activity, Map.get(snapshot, :active_tools, []))
      )

    ui =
      case Map.get(snapshot, :connection) do
        %ConnectionSnapshot{target: %{session: ^session_pid}} = connection ->
          UIState.project_connection(ui, connection)

        _unavailable ->
          ui
          |> UIState.clear_connection()
          |> UIState.transition_chat({:conversation, session_pid})
      end

    project_checklist(ui, snapshot)
  end

  @spec project_working_folder(state(), pid(), AgentSession.editor_snapshot()) :: state()
  defp project_working_folder(state, session_pid, snapshot) do
    case {Conversations.id_for_session(state, session_pid),
          Conversation.snapshot_working_folder(snapshot)} do
      {id, folder} when is_binary(id) and folder != nil ->
        Conversations.update(state, id, &Conversation.set_working_folder(&1, folder))

      _absent ->
        state
    end
  end

  @spec project_checklist(UIState.t(), AgentSession.editor_snapshot()) :: UIState.t()
  defp project_checklist(ui, %{checklist: checklist}) do
    {_revision, todos} = Checklist.snapshot(checklist)
    UIState.replace_activity(ui, Activity.set_todos(ui.activity, todos))
  end

  defp project_checklist(ui, _legacy_snapshot), do: ui

  @spec safe_editor_snapshot(pid()) :: map() | nil
  defp safe_editor_snapshot(session_pid) do
    Minga.Telemetry.span([:minga, :agent, :session_snapshot_read], %{}, fn ->
      read_editor_snapshot(session_pid)
    end)
  end

  @spec read_editor_snapshot(pid()) :: map() | nil
  defp read_editor_snapshot(session_pid) do
    # minga:allow-blocking — Editor, on Agent tab switch, open and draft reopen; the switch read kept by #3643
    AgentSession.editor_snapshot(session_pid)
  catch
    :exit, _ -> nil
  end

  @doc """
  Caches the semantic agent transcript metadata for the current session messages.

  Called as a surface effect when the agent view receives new messages.
  """
  @spec sync_transcript(state()) :: state()
  def sync_transcript(state), do: sync_transcript(state, :refresh)

  @doc "Refreshes the transcript for a render or a committed message change."
  @spec sync_transcript(state(), :refresh | :messages_changed) :: state()
  def sync_transcript(state, trigger) do
    case MingaEditor.State.Conversations.session(state) do
      nil ->
        state

      session ->
        if MingaEditor.Agent.Arrival.pending?(state, session),
          do: state,
          else: sync_session_transcript(state, session, trigger)
    end
  end

  defp sync_session_transcript(state, session, _trigger),
    do: MingaEditor.Agent.TranscriptSync.request(state, session)

  @doc "Installs the active driver's atomic snapshot including its live request boundary."
  @spec install_remote_transcript(state(), AgentSession.editor_transcript_snapshot()) :: state()
  def install_remote_transcript(state, {live_from, {:replace, outcome, snapshot, _files}}) do
    state = hydrate_prompt_history(state, snapshot, outcome)

    projection =
      TranscriptProjection.refresh_remote(
        state.workspace.agent_ui.panel.transcript,
        snapshot.entries,
        snapshot.pinned_ids,
        presentation_context(state),
        live_from
      )

    install_projection(state, projection, :keep)
  end

  @doc "Installs an ordered Session arrival without querying that Session again."
  @spec apply_editor_arrival(state(), pid(), AgentSession.editor_arrival()) :: state()
  def apply_editor_arrival(state, session, {snapshot, transcript}) do
    state
    |> apply_session_snapshot(session, snapshot)
    |> apply_arrival_transcript(transcript)
  end

  @doc "Installs one transcript read the active local Session answered (`MingaEditor.Agent.TranscriptSync`)."
  @spec install_transcript_reply(state(), AgentSession.editor_arrival_transcript()) :: state()
  def install_transcript_reply(state, transcript),
    do: apply_arrival_transcript(state, transcript, 1)

  @spec apply_arrival_transcript(state(), AgentSession.editor_arrival_transcript(), pos_integer()) ::
          state()
  defp apply_arrival_transcript(state, transcript, session_calls \\ 2)

  defp apply_arrival_transcript(state, {live_from, {:unchanged, cursor}}, session_calls) do
    reuse_transcript(state, cursor, live_from, session_calls)
  end

  defp apply_arrival_transcript(state, {live_from, {:changes, changes}}, session_calls) do
    install_transcript_changes(state, changes, live_from, session_calls)
  end

  defp apply_arrival_transcript(
         state,
         {live_from, {:replace, outcome, snapshot, files}},
         session_calls
       ) do
    state
    |> maybe_reset_edit_timeline_on_replace(outcome)
    |> apply_changed_file_counts(files)
    |> install_transcript_snapshot(snapshot, outcome, live_from, session_calls)
  end

  @spec maybe_reset_edit_timeline_on_replace(state(), :changed | :reset) :: state()
  defp maybe_reset_edit_timeline_on_replace(state, :reset) do
    ui = UIState.reset_edit_timeline(state.workspace.agent_ui)
    MingaEditor.Shell.Traditional.Workflow.project_agent_ui(state, ui)
  end

  defp maybe_reset_edit_timeline_on_replace(state, :changed), do: state

  @spec apply_changed_file_counts(state(), %{String.t() => pos_integer()} | nil) :: state()
  defp apply_changed_file_counts(state, nil), do: state

  defp apply_changed_file_counts(state, files) do
    ui = state.workspace.agent_ui
    timeline = EditTimeline.recover_files(ui.edit_timeline, files)
    ui = UIState.replace_edit_timeline(ui, timeline)
    MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)
  end

  @spec install_transcript_snapshot(
          state(),
          Snapshot.t(),
          :changed | :reset,
          non_neg_integer() | nil,
          pos_integer()
        ) :: state()
  defp install_transcript_snapshot(state, snapshot, outcome, live_from, session_calls) do
    state = hydrate_prompt_history(state, snapshot, outcome)

    projection = state.workspace.agent_ui.panel.transcript

    projection =
      if outcome == :reset,
        do: TranscriptProjection.set_display_start(projection, 0),
        else: projection

    next =
      TranscriptProjection.replace(
        projection,
        snapshot.entries,
        snapshot.pinned_ids,
        snapshot.cursor,
        presentation_context(state),
        live_from
      )

    state
    |> install_projection(next, :keep)
    |> report_transcript_sync(outcome, snapshot.count, session_calls)
  end

  @spec install_transcript_changes(state(), Changes.t(), non_neg_integer() | nil, pos_integer()) ::
          state()
  defp install_transcript_changes(state, changes, live_from, calls) do
    panel = state.workspace.agent_ui.panel

    {projection, reading} =
      TranscriptProjection.apply_changes(
        panel.transcript,
        changes,
        transcript_reading(panel),
        presentation_context(state),
        live_from
      )

    state
    |> install_projection(projection, reading)
    |> report_transcript_sync(
      :changed,
      length(changes.entries),
      calls,
      length(changes.pin_changes)
    )
  end

  @spec reuse_transcript(state(), Cursor.t(), non_neg_integer() | nil, pos_integer()) :: state()
  defp reuse_transcript(state, cursor, live_from, calls) do
    panel = state.workspace.agent_ui.panel
    context = presentation_context(state)
    prepared = TranscriptProjection.prepare(panel.transcript, context)

    {projection, reading} =
      TranscriptProjection.set_live_from(prepared, transcript_reading(panel), live_from, context)

    reading = if projection == prepared, do: :keep, else: reading
    projection = TranscriptProjection.advance_source_cursor(projection, cursor)

    state
    |> install_projection(projection, reading)
    |> report_transcript_sync(:unchanged, 0, calls)
  end

  @spec transcript_reading(Panel.t()) :: TranscriptProjection.Index.reading()
  defp transcript_reading(%Panel{scroll: %{pinned: true}}), do: :follow
  defp transcript_reading(%Panel{scroll: %{offset: offset}}), do: offset

  @spec install_projection(state(), TranscriptProjection.t(), :keep | :follow | non_neg_integer()) ::
          state()
  defp install_projection(
         %{workspace: %{agent_ui: %{panel: %Panel{transcript: projection}}}} = state,
         projection,
         :keep
       ),
       do: state

  defp install_projection(state, next, reading) do
    panel = state.workspace.agent_ui.panel
    reading = newly_landed_reading(panel.transcript, next, reading)
    panel = Panel.install_transcript(panel, next, reading)
    MingaEditor.Shell.Traditional.Workflow.install_agent_panel(state, panel)
  end

  defp newly_landed_reading(
         %{provenance_jump: %{landed?: false}},
         %{provenance_jump: %{landed?: true, target: {:message_id, id}}} = next,
         reading
       ),
       do: TranscriptProjection.start_line(next, id) || reading

  defp newly_landed_reading(_previous, _next, reading), do: reading

  @spec presentation_context(state()) :: TranscriptProjection.presentation_context()
  defp presentation_context(state) do
    {empty_state_for_panel(state.workspace.agent_ui.panel), state.appearance.theme.syntax,
     &style_message/3}
  end

  @doc "Records a switch whose Session could not provide a transcript."
  @spec report_unavailable_arrival(state(), 1 | 2) :: state()
  def report_unavailable_arrival(state, calls),
    do: report_transcript_sync(state, :unavailable, 0, calls)

  @spec report_transcript_sync(
          state(),
          :unchanged | :changed | :reset | :unavailable,
          non_neg_integer(),
          pos_integer(),
          non_neg_integer()
        ) :: state()
  defp report_transcript_sync(state, outcome, entries_read, session_calls, pin_facts \\ 0) do
    measurements = %{
      entries_read: entries_read,
      pin_facts: pin_facts,
      session_calls: session_calls
    }

    Minga.Telemetry.execute([:minga, :agent, :transcript_sync], measurements, %{outcome: outcome})

    state
  end

  @doc "Installs the remote attachment's atomic snapshot before replaying any catch-up events."
  @spec restore_remote_transcript(state(), AgentSession.editor_transcript_snapshot()) :: state()
  def restore_remote_transcript(state, {live_from, {:replace, :changed, snapshot, files}}) do
    state =
      state
      |> apply_changed_file_counts(files)
      |> install_prompt_history(snapshot)

    projection =
      TranscriptProjection.replace(
        state.workspace.agent_ui.panel.transcript,
        snapshot.entries,
        snapshot.pinned_ids,
        nil,
        presentation_context(state),
        live_from
      )

    install_projection(state, projection, :keep)
  end

  @spec hydrate_prompt_history(state(), Snapshot.t(), :changed | :reset) :: state()
  defp hydrate_prompt_history(state, snapshot, outcome) do
    ui = state.workspace.agent_ui

    if outcome == :reset or ui.panel.transcript.index == nil,
      do: install_prompt_history(state, snapshot),
      else: state
  end

  @spec install_prompt_history(state(), Snapshot.t()) :: state()
  defp install_prompt_history(state, snapshot) do
    MingaEditor.Shell.Traditional.Workflow.project_agent_ui(
      state,
      PromptBuffer.hydrate_history(state.workspace.agent_ui, snapshot.entries)
    )
  end

  @spec empty_state_for_panel(Panel.t()) :: Transcript.empty_state()
  defp empty_state_for_panel(%Panel{credential_readiness: :checking}), do: :checking

  defp empty_state_for_panel(panel) do
    empty_state_for_status(configured_model?(panel.model_name), panel.credentials_configured)
  end

  @spec empty_state_for_status(boolean(), boolean()) :: Transcript.empty_state()
  defp empty_state_for_status(false, _credentials_configured), do: :no_model
  defp empty_state_for_status(true, false), do: :credentials_missing
  defp empty_state_for_status(true, true), do: nil

  @spec configured_model?(String.t()) :: boolean()
  defp configured_model?(model) when model in ["", "unknown"], do: false
  defp configured_model?(model), do: model != AgentConfig.unconfigured_model()

  @doc "Applies the current theme to the installed transcript without reading Session history."
  @spec restyle_transcript(state()) :: state()
  def restyle_transcript(
        %{workspace: %{agent_ui: %{panel: %Panel{transcript: %{index: nil}}}}} = state
      ),
      do: state

  def restyle_transcript(state) do
    projection =
      TranscriptProjection.prepare(
        state.workspace.agent_ui.panel.transcript,
        presentation_context(state)
      )

    install_projection(state, projection, :keep)
  end

  @doc "Derives styled conversation and tool rows from one source entry."
  @spec style_message(term(), pos_integer(), map()) ::
          TranscriptProjection.rendered_message() | nil
  def style_message({:assistant, text}, message_id, theme_syntax) do
    case MarkdownHighlight.render_blocks(text, theme_syntax, message_id) do
      [] -> {:styled_lines, MarkdownHighlight.stylize(text, theme_syntax)}
      [_ | _] = blocks -> {:markdown_blocks, blocks}
    end
  end

  def style_message(
        {:tool_call, %MingaAgent.ToolCall{result: result} = tc},
        _message_id,
        theme_syntax
      )
      when is_binary(result) and result != "" do
    text =
      tc
      |> MingaEditor.RenderModel.UI.AgentChatBuilder.display_tool_result()
      |> String.slice(0, @max_styled_result_chars)

    {:styled_lines, MarkdownHighlight.stylize(text, theme_syntax)}
  end

  def style_message(_message, _message_id, _theme_syntax), do: nil
end
