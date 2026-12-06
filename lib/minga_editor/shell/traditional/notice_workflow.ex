defmodule MingaEditor.Shell.Traditional.NoticeWorkflow do
  @moduledoc """
  Effectful Editor workflow for ordinary traditional-shell notices.

  Publishing while structured operation feedback owns the lane logs the
  message and leaves no notice queued for replay. Otherwise the latest notice
  receives an identity-safe two-second timeout outside headless mode.
  """

  alias Minga.Events
  alias MingaEditor.MessageLog
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.BlockedReviewWorkflow
  alias MingaEditor.Shell.Traditional.Notice
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Operation
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.State.Search, as: SearchData
  alias MingaEditor.StatusBar.Data
  alias MingaEditor.Session.State, as: SessionState

  @timeout_ms 2_000

  @type inspection :: %{
          id: Notice.id(),
          message: String.t(),
          actions: [Minga.RenderModel.UI.EmptyList.Action.t()],
          project_query: String.t() | nil,
          blocked_review: BlockedReviewWorkflow.inspection() | nil
        }

  @doc """
  Publishes an ordinary notice under the status-lane arbitration contract.

  `actions` are the next steps the notice names, such as `SPC a ? ask Minga` after "No code actions here"; the echo line shows each key and word after the message, and a click runs its command. Build them with `MingaEditor.RenderModel.UI.EmptyStateBuilder.next_steps/1`.
  """
  @spec publish(EditorState.t(), String.t(), [Minga.RenderModel.UI.EmptyList.Action.t()]) ::
          EditorState.t()
  def publish(state, message, actions \\ [])

  def publish(%EditorState{} = state, message, actions)
      when is_binary(message) and is_list(actions),
      do: present(state, message, actions, :ordinary)

  @doc "Publishes a lifecycle notice and records exactly one history entry, even when another operation owns the echo."
  @spec publish_recorded(EditorState.t(), String.t()) :: EditorState.t()
  def publish_recorded(%EditorState{} = state, message) when is_binary(message) do
    state = MessageLog.append_to_store(state, message, :info, nil, :editor)

    Events.broadcast(
      :log_message,
      %Events.LogMessageEvent{text: message, level: :info, subsystem: :editor, stored_by: self()},
      state.extension_surfaces.events_registry
    )

    present(state, message, [], :recorded)
  end

  @spec present(
          EditorState.t(),
          String.t(),
          [Minga.RenderModel.UI.EmptyList.Action.t()],
          :ordinary | :recorded
        ) ::
          EditorState.t()
  defp present(
         %EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state,
         message,
         actions,
         history
       ) do
    state = cancel_current_timer(state)

    case OperationFeedback.selected(state.feedback.operation_feedback) do
      %Operation{status: status} when status in [:pending, :queued, :running] ->
        hide_notice(state, message, history)

      _terminal_or_absent ->
        publish_visible(state, message, actions)
    end
  end

  defp present(state, message, _actions, :ordinary),
    do: MessageLog.append_to_store(state, message, :info)

  defp present(state, _message, _actions, :recorded), do: state

  @doc "Acknowledges a notice before keyboard dispatch."
  @spec acknowledge(EditorState.t()) :: EditorState.t()
  def acknowledge(%EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state) do
    state
    |> cancel_current_timer()
    |> update_shell_state(&ShellState.acknowledge_notice/1)
  end

  def acknowledge(%EditorState{} = state), do: state

  @doc "Dismisses a notice explicitly, such as from Ctrl-G."
  @spec dismiss(EditorState.t()) :: EditorState.t()
  def dismiss(%EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state) do
    state
    |> cancel_current_timer()
    |> update_shell_state(&ShellState.dismiss_notice/1)
  end

  def dismiss(%EditorState{} = state), do: state

  @doc "Handles one identity-tagged timeout; stale delivery is a no-op."
  @spec timeout(EditorState.t(), Notice.id()) :: EditorState.t()
  def timeout(%EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state, id) do
    update_shell_state(state, &ShellState.timeout_notice(&1, id))
  end

  def timeout(%EditorState{} = state, _id), do: state

  @doc "Returns the currently visible ordinary notice message."
  @spec message(EditorState.t()) :: String.t() | nil
  def message(%EditorState{
        shell_runtime: %Runtime{state: %ShellState{notice: %Notice{message: message}}}
      }),
      do: message

  def message(%EditorState{}), do: nil

  @doc "Resolves a pointer action only while its exact notice still owns the echo lane."
  @spec presented_action(EditorState.t(), String.t()) ::
          Minga.RenderModel.UI.EmptyList.Action.t() | nil
  def presented_action(state, target) do
    with %Notice{} = notice <- visible_notice(state) do
      Notice.resolve_action(notice, target)
    end
  end

  @doc "Opens the whole notice and its ordered next steps in the existing picker."
  @spec inspect_presented(EditorState.t(), String.t(), integer()) :: EditorState.t()
  def inspect_presented(state, target, now_ms \\ System.monotonic_time(:millisecond)) do
    case capture_presented(state, target, now_ms) do
      {:ok, captured, state} ->
        {:ok, opened} = open_inspection(state, captured)
        opened

      :stale ->
        state
    end
  end

  @doc "Admits the exact visible notice and retains its recovery context before acknowledging it."
  @spec capture_presented(EditorState.t(), String.t(), integer()) ::
          {:ok, inspection(), EditorState.t()} | :stale
  def capture_presented(state, target, now_ms \\ System.monotonic_time(:millisecond)) do
    case presented_action(state, target) do
      nil ->
        :stale

      _action ->
        notice = state.shell_runtime.state.notice
        actions = Data.notice_actions(state)
        {query, state} = capture_project_offer(state, notice, now_ms)
        {blocked_review, state} = BlockedReviewWorkflow.capture_inspection(state)

        captured = %{
          message: notice.message,
          actions: actions,
          id: notice.id,
          project_query: query,
          blocked_review: blocked_review
        }

        {:ok, captured, acknowledge(state)}
    end
  end

  @doc "Opens an admitted inspection unless a newer notice has replaced it."
  @spec open_inspection(EditorState.t(), inspection()) :: {:ok, EditorState.t()} | :stale
  def open_inspection(
        %{shell_runtime: %{state: %{notice: %{id: id}}}} = state,
        %{id: id} = captured
      ) do
    {:ok, MingaEditor.PickerUI.open(state, MingaEditor.UI.Picker.NoticeSource, captured)}
  end

  def open_inspection(_state, _captured), do: :stale

  @spec capture_project_offer(EditorState.t(), Notice.t(), integer()) ::
          {String.t() | nil, EditorState.t()}
  defp capture_project_offer(state, notice, now_ms) do
    if Enum.any?(notice.actions, &(&1.id == "search_project")) do
      {query, search} = SearchData.take_project_offer(state.workspace.search, now_ms)
      {query, %{state | workspace: SessionState.set_search(state.workspace, search)}}
    else
      {nil, state}
    end
  end

  @spec visible_notice(EditorState.t()) :: Notice.t() | nil
  defp visible_notice(
         %EditorState{shell_runtime: %Runtime{state: %ShellState{notice: notice}}} = state
       ) do
    recording = Minga.Editing.macro_recording_status(state)
    operation = OperationFeedback.selected(state.feedback.operation_feedback)
    if Notice.present?(notice) and Notice.echo_available?(recording, operation), do: notice
  end

  defp visible_notice(%EditorState{}), do: nil

  @spec publish_visible(EditorState.t(), String.t(), [Minga.RenderModel.UI.EmptyList.Action.t()]) ::
          EditorState.t()
  defp publish_visible(state, message, actions) do
    state = update_shell_state(state, &ShellState.publish_notice(&1, message, actions))
    %Notice{id: id} = state.shell_runtime.state.notice

    if match?(%{frontend: %{backend: :headless}}, state) do
      state
    else
      timer = Process.send_after(self(), {:notice_timeout, id}, @timeout_ms)
      update_shell_state(state, &ShellState.record_notice_timer(&1, id, timer))
    end
  end

  @spec hide_notice(EditorState.t(), String.t(), :ordinary | :recorded) :: EditorState.t()
  defp hide_notice(state, _message, :recorded),
    do: update_shell_state(state, &ShellState.dismiss_notice/1)

  defp hide_notice(state, message, :ordinary) do
    state = update_shell_state(state, &ShellState.dismiss_notice/1)

    Events.broadcast(
      :log_message,
      %Events.LogMessageEvent{text: message, level: :info},
      state.extension_surfaces.events_registry
    )

    state
  end

  @spec cancel_current_timer(EditorState.t()) :: EditorState.t()
  defp cancel_current_timer(
         %EditorState{shell_runtime: %Runtime{state: %ShellState{notice: %Notice{timer: timer}}}} =
           state
       ) do
    cancel_timer(timer)
    state
  end

  defp cancel_current_timer(%EditorState{} = state), do: state

  @spec cancel_timer(reference() | nil) :: :ok
  defp cancel_timer(nil), do: :ok

  defp cancel_timer(timer) do
    Process.cancel_timer(timer)
    :ok
  end

  @spec update_shell_state(EditorState.t(), (MingaEditor.Shell.Traditional.State.t() ->
                                               MingaEditor.Shell.Traditional.State.t())) ::
          EditorState.t()
  defp update_shell_state(%EditorState{} = state, transition) when is_function(transition, 1) do
    shell_state = state.shell_runtime |> Runtime.state() |> transition.()
    %{state | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell_state)}
  end
end
