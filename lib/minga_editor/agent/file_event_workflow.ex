defmodule MingaEditor.Agent.FileEventWorkflow do
  @moduledoc """
  Applies agent-authored file change events to buffers, review state, and tabs.

  Buffer and session actions run during the owner transition. Rendering is scheduled after all state transitions, then deferred remote reload notices are logged in their established order.

  Writes record every edit without selecting a preview or moving input focus.
  Dirty remote buffers keep human edits; their agent post-images remain in the timeline for explicit review, and an explicit save still checks conflicts.
  """

  alias Minga.Buffer
  alias Minga.Log
  alias Minga.Distribution.ConnectionManager
  alias MingaEditor.Agent.Activity
  alias MingaEditor.Agent.EditTimeline
  alias MingaEditor.Agent.FileChange
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.Shell.Traditional.Workflow, as: TraditionalWorkflow
  alias MingaEditor.Shell.Workflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Remote
  alias MingaEditor.Remote.Operation
  @behaviour Operation

  @typep reload_notice ::
           {:info, String.t()} | {:warning, String.t()} | {:error, String.t()}

  @doc "Applies a file change and composes buffer reload, UI, render, and logging actions."
  @spec changed(EditorState.t(), FileChange.t()) :: EditorState.t()
  def changed(%EditorState{} = state, %FileChange{path: path} = change) do
    {state, notices} = reload_remote_buffer_if_open(state, change)

    state
    |> record_file_activity(path)
    |> record_edit(change)
    |> TaskReviewWorkflow.timeline_edited()
    |> track_active_shell_agent_file(path)
    |> MingaEditor.schedule_render(16)
    |> log_reload_notices(notices)
  end

  @spec record_edit(EditorState.t(), FileChange.t()) :: EditorState.t()
  defp record_edit(state, change) do
    ui = state.workspace.agent_ui
    timeline = EditTimeline.record_edit(ui.edit_timeline, change)
    TraditionalWorkflow.install_agent_ui(state, UIState.replace_edit_timeline(ui, timeline))
  end

  @spec reload_remote_buffer_if_open(EditorState.t(), FileChange.t()) ::
          {EditorState.t(), [reload_notice()]}
  defp reload_remote_buffer_if_open(state, %FileChange{after_content: :absent}), do: {state, []}

  defp reload_remote_buffer_if_open(state, %FileChange{path: path, after_content: bytes}) do
    session = MingaEditor.State.Conversations.session(state)
    source = if is_pid(session) and node(session) != node(), do: node(session)

    state.remote
    |> Remote.all_buffers()
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.reduce({state, []}, fn {server, files}, {current, notices} ->
      case ConnectionManager.connected(server, state.remote.manager) do
        %{node: peer} = row when is_nil(source) or peer == source ->
          apply_change(current, row, files, path, bytes, notices)

        nil when is_nil(source) ->
          apply_change(current, node(), files, path, bytes, notices)

        _ ->
          {current, notices}
      end
    end)
  end

  defp apply_change(state, target, files, path, bytes, notices) do
    if Path.type(path) == :absolute or is_atom(target) do
      normalized = Path.expand(path)

      candidates =
        for {server, ^normalized, buf} <- files, do: {server, buf, Buffer.file_sync_revision(buf)}

      apply_post_image(state, target, candidates, normalized, bytes, notices)
    else
      candidates =
        for {server, _, buf} <- files, do: {server, buf, Buffer.file_sync_revision(buf)}

      # Resolve one relative name once. If the agent edits it again before the
      # answer arrives, keep the latest post-image and its own buffer snapshots.
      request =
        Enum.find(state.remote.requests, fn
          {_, {__MODULE__, {{^target, ^path}, _, _}, ^target}} -> true
          _ -> false
        end)

      context = {{target, path}, candidates, bytes}

      next =
        case request do
          {ref, _} ->
            %{state | remote: Remote.track(state.remote, ref, __MODULE__, context, target)}

          nil ->
            resolve_remote(state, target, context, path)
        end

      {next, notices}
    end
  catch
    :exit, _ -> {state, [{:error, "Failed to reload remote file #{path}"} | notices]}
  end

  defp resolve_remote(state, target, context, path) do
    Operation.start(state, target, __MODULE__, context, fn ->
      :erpc.call(target.node, Path, :expand, [path], 5_000)
    end)
  end

  @impl true
  @spec remote_result(EditorState.t(), term(), term()) :: EditorState.t()
  def remote_result(state, {{target, _relative}, candidates, bytes}, path) when is_binary(path) do
    {next, notices} = apply_post_image(state, target, candidates, path, bytes, [])
    log_reload_notices(next, notices)
  end

  def remote_result(state, _, _), do: state

  defp apply_post_image(state, target, candidates, path, bytes, notices) do
    Enum.reduce(candidates, {state, notices}, fn {server, buf, snapshot}, {current, notices} ->
      if Remote.buffer(current.remote, server, path) == buf do
        result = Minga.Buffer.Process.accept_remote_content(buf, snapshot, target, bytes)
        report_post_image(current, result, path, notices)
      else
        {current, notices}
      end
    end)
  catch
    :exit, _ -> {state, [{:error, "Failed to reload remote file #{path}"} | notices]}
  end

  defp report_post_image(state, :ok, path, notices),
    do: {state, [{:info, "Agent updated #{Path.basename(path)}"} | notices]}

  defp report_post_image(state, :stale, _, notices), do: {state, notices}

  defp report_post_image(state, :dirty, path, notices) do
    next =
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        state,
        "Agent modified this file. Review agent changes or keep editing. Save will check for conflicts."
      )

    {next, [{:warning, "Agent modified dirty remote file #{Path.basename(path)}"} | notices]}
  end

  @spec log_reload_notices(EditorState.t(), [reload_notice()]) :: EditorState.t()
  defp log_reload_notices(state, notices) do
    Enum.each(notices, fn
      {:info, message} -> Log.info(:editor, message)
      {:warning, message} -> Log.warning(:editor, message)
      {:error, message} -> Log.error(:agent, message)
    end)

    state
  end

  @spec record_file_activity(EditorState.t(), String.t()) :: EditorState.t()
  defp record_file_activity(state, path) do
    ui = state.workspace.agent_ui

    TraditionalWorkflow.install_agent_ui(
      state,
      project_file_activity(ui, UIState.task_id(ui), path)
    )
  end

  @doc "Records an attributed file in the given conversation's activity without changing presentation or focus."
  @spec project_file_activity(UIState.t(), String.t() | nil, String.t()) :: UIState.t()
  def project_file_activity(%UIState{} = ui, task_id, path) do
    activity =
      Activity.record_file(
        ui.activity,
        Activity.task_author(task_id),
        path,
        Buffer.file_identity(path)
      )

    UIState.replace_activity(ui, activity)
  end

  @spec track_active_shell_agent_file(EditorState.t(), String.t()) :: EditorState.t()
  defp track_active_shell_agent_file(state, path) do
    state = Workflow.ensure_available(state)
    session = MingaEditor.State.Conversations.session(state)
    track_shell_agent_file(state, session, path)
  end

  @spec track_shell_agent_file(EditorState.t(), pid() | nil, String.t()) :: EditorState.t()
  defp track_shell_agent_file(state, session, _path) when not is_pid(session), do: state

  defp track_shell_agent_file(state, session, path) do
    runtime =
      Runtime.track_agent_file(
        state.shell_runtime,
        Workflow.resolved_entries(state),
        session,
        path
      )

    %{state | shell_runtime: runtime}
  end
end
