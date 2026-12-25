defmodule MingaEditor.Shell.Traditional.NoticeWorkflow do
  @moduledoc """
  Effectful Editor workflow for ordinary traditional-shell notices.

  Publishing while structured operation feedback owns the lane logs the
  message and leaves no notice queued for replay. Otherwise the latest notice
  receives an identity-safe two-second timeout outside headless mode.
  """

  alias Minga.Buffer
  alias Minga.Buffer.CursorContext
  alias Minga.Events
  alias MingaEditor.MessageLog
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.BlockedReviewWorkflow
  alias MingaEditor.Shell.Traditional.Notice
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Feedback
  alias MingaEditor.State.Operation
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.State.Search, as: SearchData
  alias MingaEditor.StatusBar.Data
  alias MingaEditor.Session.State, as: SessionState

  @timeout_ms 2_000

  @type publication_origin :: {Notice.id(), reference()}

  @type inspection :: %{
          id: Notice.id(),
          message: String.t(),
          actions: [Minga.RenderModel.UI.EmptyList.Action.t()],
          action_source: Notice.action_source() | nil,
          project_query: String.t() | nil,
          blocked_review: BlockedReviewWorkflow.inspection() | nil
        }

  @doc """
  Publishes an ordinary notice under the status-lane arbitration contract.

  `actions` are the next steps the notice names, such as `SPC a ? ask Minga` after "No code actions here"; the echo line shows each key and word after the message, and a click runs its command. Build them with `MingaEditor.RenderModel.UI.EmptyStateBuilder.next_steps/1`.
  """
  @spec publish(
          EditorState.t(),
          String.t(),
          [Minga.RenderModel.UI.EmptyList.Action.t()],
          Notice.action_source() | nil
        ) ::
          EditorState.t()
  def publish(state, message, actions \\ [], action_source \\ nil)

  def publish(
        %EditorState{shell_runtime: %Runtime{state: %ShellState{}}} = state,
        message,
        actions,
        action_source
      )
      when is_binary(message) and is_list(actions) do
    state = cancel_current_timer(state)

    if operation_owns_lane?(state),
      do: log_hidden(state, message),
      else: publish_visible(state, message, actions, action_source, nil)
  end

  def publish(%EditorState{} = state, message, _actions, _action_source)
      when is_binary(message) do
    MessageLog.append_to_store(state, message, :info)
  end

  @doc "Captures the notice generation and the owner of a future asynchronous result."
  @spec publication_origin(EditorState.t(), reference()) :: publication_origin()
  def publication_origin(%{shell_runtime: %{state: %ShellState{notice: notice}}}, owner),
    do: {notice.id, owner}

  def publication_origin(%EditorState{}, owner), do: {0, owner}

  @doc "Publishes a result unless another operation or newer unrelated notice owns the lane."
  @spec publish_correlated(EditorState.t(), String.t(), publication_origin()) ::
          {:ok, EditorState.t()} | :superseded
  def publish_correlated(
        %{shell_runtime: %{state: %ShellState{notice: notice}}} = state,
        message,
        {generation, owner}
      ) do
    if (notice.id <= generation or notice.owner == owner or not Notice.present?(notice)) and
         not operation_owns_lane?(state) do
      {:ok, publish_visible(cancel_current_timer(state), message, [], nil, owner)}
    else
      :superseded
    end
  end

  def publish_correlated(%EditorState{}, _message, _origin), do: :superseded

  @spec operation_owns_lane?(EditorState.t()) :: boolean()
  defp operation_owns_lane?(state) do
    match?(
      %Operation{status: status} when status in [:pending, :queued, :running],
      OperationFeedback.selected(state.feedback.operation_feedback)
    )
  end

  @doc """
  Publishes a failure as an error card instead of an echo-line notice: something the user asked for did not happen, or something they rely on stopped. Confirmations, empty answers and refusals of the key just pressed stay with `publish/4`.

  `message` reads "What failed: detail", and `steps` are built as for `publish/4`; see `MingaEditor.Handlers.Notifications.report_failure/3`.
  """
  @spec publish_failure(
          EditorState.t(),
          String.t(),
          [Minga.RenderModel.UI.EmptyList.Action.t()],
          keyword()
        ) ::
          EditorState.t()
  def publish_failure(%EditorState{} = state, message, steps \\ [], opts \\ [])
      when is_binary(message) and is_list(steps) and is_list(opts),
      do: MingaEditor.Handlers.Notifications.report_failure(state, message, steps, opts)

  @doc "Dismisses a persistent failure card by its notification id."
  @spec retire_failure(EditorState.t(), String.t()) :: EditorState.t()
  def retire_failure(%EditorState{} = state, id) when is_binary(id),
    do: %{state | feedback: Feedback.dismiss_notification(state.feedback, id)}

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

  @doc "Captures the source of a synchronous recovery offer from one coherent buffer snapshot."
  @spec current_source(EditorState.t()) :: Notice.action_source() | nil
  def current_source(%{workspace: %{buffers: %{active: buffer}}} = state) when is_pid(buffer) do
    context = Buffer.cursor_context(buffer)

    {buffer, {context.version, context.sequence}, CursorContext.position(context),
     active_tab_id(state)}
  end

  def current_source(%EditorState{}), do: nil

  @doc "Checks the exact source before activating a source-bound offer, including an inspected one."
  @spec source_current?(EditorState.t() | map(), Notice.action_source() | nil) :: boolean()
  def source_current?(_state, nil), do: true

  def source_current?(
        %{workspace: %{buffers: %{active: buffer}}} = state,
        {buffer, {version, sequence}, cursor, _tab_id} = source
      ) do
    if source_identity_current?(state, source) do
      context = Buffer.cursor_context(buffer)

      context.version == version and context.sequence == sequence and
        CursorContext.position(context) == cursor
    else
      false
    end
  catch
    :exit, _gone -> false
  end

  def source_current?(_state, _source), do: false

  @doc "Checks only the source identity already held by the editor, without reading the buffer."
  @spec source_identity_current?(EditorState.t() | map(), Notice.action_source() | nil) ::
          boolean()
  def source_identity_current?(_state, nil), do: true

  def source_identity_current?(
        %{workspace: %{buffers: %{active: buffer}}} = state,
        {buffer, _version, _cursor, tab_id}
      ),
      do: active_tab_id(state) == tab_id

  def source_identity_current?(_state, _source), do: false

  @doc "Retires a sourced notice after an input action changes its buffer, cursor or tab."
  @spec reconcile_source(EditorState.t()) :: EditorState.t()
  def reconcile_source(
        %{shell_runtime: %{state: %{notice: %Notice{action_source: {_, _, _, _} = source}}}} =
          state
      ) do
    if source_current?(state, source), do: state, else: dismiss(state)
  end

  def reconcile_source(state), do: state

  @doc "Retires a notice when a buffer change advances past its captured revision."
  @spec source_edited(
          EditorState.t(),
          pid(),
          {non_neg_integer() | nil, Minga.Buffer.ChangeLog.sequence() | nil}
        ) :: EditorState.t()
  def source_edited(
        %{
          shell_runtime: %{
            state: %{
              notice: %Notice{action_source: {buffer, {shown_version, shown_sequence}, _, _}}
            }
          }
        } = state,
        buffer,
        {version, sequence}
      )
      when (is_integer(sequence) and sequence > shown_sequence) or
             (is_nil(sequence) and is_integer(version) and version > shown_version),
      do: dismiss(state)

  def source_edited(state, _buffer, _revision), do: state

  @spec active_tab_id(EditorState.t()) :: MingaEditor.State.Tab.id() | nil
  defp active_tab_id(state) do
    case Runtime.active_tab(state.shell_runtime) do
      %{id: id} -> id
      nil -> nil
    end
  end

  @doc "Resolves a pointer action only while its exact notice still owns the echo lane."
  @spec presented_action(EditorState.t(), String.t()) ::
          Minga.RenderModel.UI.EmptyList.Action.t() | nil
  def presented_action(state, target) do
    with %Notice{} = notice <- visible_notice(state) do
      if source_current?(state, notice.action_source), do: Notice.resolve_action(notice, target)
    end
  end

  @doc "Opens the whole notice and its ordered next steps in the existing picker."
  @spec inspect_presented(EditorState.t(), String.t(), integer()) :: EditorState.t()
  def inspect_presented(state, target, now_ms \\ System.monotonic_time(:millisecond)) do
    case capture_presented(state, target, now_ms) do
      {:ok, captured, state} ->
        case open_inspection(state, captured) do
          {:ok, opened} -> opened
          :stale -> state
        end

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
          action_source: notice.action_source,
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
    if source_current?(state, captured.action_source),
      do: {:ok, MingaEditor.PickerUI.open(state, MingaEditor.UI.Picker.NoticeSource, captured)},
      else: :stale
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

  @spec publish_visible(
          EditorState.t(),
          String.t(),
          [Minga.RenderModel.UI.EmptyList.Action.t()],
          Notice.action_source() | nil,
          reference() | nil
        ) ::
          EditorState.t()
  defp publish_visible(state, message, actions, action_source, owner) do
    state =
      update_shell_state(
        state,
        &ShellState.publish_notice(&1, message, actions, action_source, owner)
      )

    %Notice{id: id} = state.shell_runtime.state.notice

    if match?(%{frontend: %{backend: :headless}}, state) do
      state
    else
      timer = Process.send_after(self(), {:notice_timeout, id}, @timeout_ms)
      update_shell_state(state, &ShellState.record_notice_timer(&1, id, timer))
    end
  end

  @spec log_hidden(EditorState.t(), String.t()) :: EditorState.t()
  defp log_hidden(state, message) do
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
