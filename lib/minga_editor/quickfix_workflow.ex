defmodule MingaEditor.QuickfixWorkflow do
  @moduledoc "Visits shared quickfix entries through an explicit file window."

  alias Minga.Buffer
  alias Minga.Command.Parser
  alias Minga.LiveDefinition.Admission
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Input.Ordered
  alias MingaEditor.KeyDispatch
  alias MingaEditor.Layout
  alias MingaEditor.Quickfix
  alias MingaEditor.ResultListWorkflow
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.State
  alias MingaEditor.State.Windows
  alias MingaEditor.{Window, WindowFocus}

  @typep visit_result :: {:ok | :error | :obsolete, State.t()}

  @doc "Installs rows in the editor's shared list without changing drawer focus."
  @spec install(State.t(), Quickfix.source(), String.t(), [Quickfix.row()]) :: State.t()
  def install(state, source, origin, rows) do
    list = Quickfix.replace(source, origin, rows, SessionState.project_root(state.workspace))
    State.put_quickfix(state, list)
  end

  @doc "Visits the next or previous entry, announcing an empty list or an unavailable location."
  @spec step(State.t(), :next | :previous) :: State.t()
  def step(state, direction), do: state |> step_result(direction) |> elem(1)

  @doc """
  Like `step/2`, and says whether the visit reached its location.

  `:error` means the list was empty or the location was unavailable; the state then carries the notice that says so.
  """
  @spec step_result(State.t(), :next | :previous) :: {:ok | :error, State.t()}
  def step_result(state, direction) do
    case Quickfix.move(state.interaction.quickfix, direction) do
      :empty ->
        {:error, NoticeWorkflow.publish(state, "The quickfix list is empty")}

      {entry, list} ->
        state
        |> visit_selected(entry, list, [])
        |> clear_quickfix_selection()
        |> announced()
    end
  end

  @doc """
  Makes row `index` of the list `id` names current and visits it, the way `]q` visits the next one.

  A list that was replaced since the caller saw it returns `:stale` and moves nothing. `:error` means the location was unavailable; the state then carries the notice that says so.
  """
  @spec jump(State.t(), Quickfix.id(), non_neg_integer(), keyword()) ::
          {:ok | :error, State.t()} | :stale
  def jump(state, id, index, opts \\ []) do
    case Quickfix.select(state.interaction.quickfix, id, index) do
      :stale ->
        :stale

      {entry, list} ->
        state
        |> visit_selected(entry, list, opts)
        |> clear_quickfix_selection()
        |> announced()
    end
  end

  @spec visit_selected(State.t(), Quickfix.entry(), Quickfix.t(), keyword()) :: visit_result()
  defp visit_selected(state, entry, %{source: :review_check, id: id} = list, opts) do
    if current_trial_list?(state, id),
      do: visit_live(state, entry, list, opts),
      else: {:obsolete, state}
  end

  defp visit_selected(state, {_, _, {:live_buffer, _, _, _}} = entry, list, opts),
    do: visit_live(state, entry, list, opts)

  defp visit_selected(state, entry, list, opts),
    do: visit(State.put_quickfix(state, list), entry, opts)

  defp visit_live(state, entry, list, opts) do
    case visit(state, entry, opts) do
      {:ok, focused} -> {:ok, State.put_quickfix(focused, list)}
      unvisited -> unvisited
    end
  end

  @spec clear_quickfix_selection(visit_result()) :: visit_result()
  defp clear_quickfix_selection({:ok, state}) do
    runtime = Runtime.clear_quickfix_selection(state.shell_runtime)
    {:ok, %{state | shell_runtime: runtime}}
  end

  defp clear_quickfix_selection(visited), do: visited

  @spec announced(visit_result()) :: {:ok | :error, State.t()}
  defp announced({:ok, _state} = visited), do: visited
  defp announced(unvisited), do: {:error, announce_visit(unvisited)}

  @doc "Runs one Ex command per current location. Refuses to run on a stale or different target."
  @spec each(State.t(), String.t()) :: State.t()
  def each(state, command) do
    case Parser.parse(command) do
      {kind, _} when kind in [:unknown, :quickfix_do] ->
        NoticeWorkflow.publish(state, "Specify an Ex command to run at each quickfix location")

      {:minga_review, range, decision} = parsed ->
        case state.interaction.quickfix.source do
          {:task_review, _, _, _} when range == :current_line ->
            TaskReviewWorkflow.decide_quickfix(state, decision)

          {:task_review, _, _, _} ->
            NoticeWorkflow.publish(
              state,
              "A range cannot replace the exact quickfix review units"
            )

          _ ->
            each_item(state, parsed)
        end

      parsed ->
        each_item(state, parsed)
    end
  end

  @spec each_item(State.t(), Parser.parsed()) :: State.t()
  defp each_item(%{interaction: %{quickfix: %{source: :review_check}}} = state, _parsed),
    do: NoticeWorkflow.publish(state, "Review check findings can be visited one at a time")

  defp each_item(state, parsed) do
    list = state.interaction.quickfix

    case Quickfix.entries(list) do
      [] -> NoticeWorkflow.publish(state, "The quickfix list is empty")
      entries -> execute_items(state, entries, list.id, parsed)
    end
  end

  @spec execute_items(State.t(), [Quickfix.entry()], Quickfix.id(), Parser.parsed()) :: State.t()
  defp execute_items(state, [], _list_id, _parsed), do: state

  defp execute_items(
         %{interaction: %{quickfix: %{id: current}}} = state,
         _entries,
         list_id,
         _parsed
       )
       when current != list_id,
       do: NoticeWorkflow.publish(state, "The quickfix list changed during the batch")

  defp execute_items(state, [entry | rest], list_id, parsed) do
    case visit(state, entry) do
      {:ok, focused} ->
        command =
          if match?({:normal, :whole_buffer, _}, parsed), do: normal_at_item(parsed), else: parsed

        focused
        |> KeyDispatch.dispatch_command({:execute_ex_command, command})
        |> settle_item(rest, list_id, parsed)

      error ->
        announce_visit(error)
    end
  end

  @spec settle_item(State.t(), [Quickfix.entry()], Quickfix.id(), Parser.parsed()) :: State.t()
  defp settle_item(state, rest, list_id, parsed) do
    if Ordered.suspended_replay?(state) do
      Ordered.after_replay(state, fn
        state, :resume -> continue_items(state, rest, list_id, parsed)
        state, :abort -> state
      end)
    else
      continue_items(state, rest, list_id, parsed)
    end
  end

  @spec continue_items(State.t(), [Quickfix.entry()], Quickfix.id(), Parser.parsed()) :: State.t()
  defp continue_items(state, rest, list_id, parsed) do
    if state.workspace.editing.pending_keep != nil or Minga.Editing.mode(state) != :normal do
      NoticeWorkflow.publish(
        state,
        "Quickfix stopped at a command that needs another input or decision"
      )
    else
      execute_items(state, rest, list_id, parsed)
    end
  end

  @spec normal_at_item({:normal, :whole_buffer, String.t()}) :: Parser.parsed()
  defp normal_at_item({:normal, :whole_buffer, keys}), do: {:normal, :current_line, keys}

  @spec visit(State.t(), Quickfix.entry(), keyword()) :: visit_result()
  defp visit(state, entry, opts \\ [])

  defp visit(state, {_path, position, {:live_buffer, pane, buffer, revision}}, _opts) do
    with :ok <- live_buffer_available(state, pane, buffer),
         {:ok, prepared} <- WindowFocus.prepare_buffer_focus_result(state, pane, buffer),
         {:ok, ^position} <- Buffer.move_to_if_snapshot(buffer, revision, position) do
      focused = WindowFocus.prepared_buffer_focus_state(prepared)
      focused = %{focused | workspace: SessionState.mark_authoritative_scroll(focused.workspace)}
      {:ok, WindowFocus.commit_prepared_buffer_focus(prepared, focused) |> Layout.invalidate()}
    else
      {:error, :review_in_progress} -> {:error, state}
      _changed_or_unavailable -> {:obsolete, state}
    end
  catch
    :exit, _reason -> {:obsolete, state}
  end

  defp visit(state, {_path, _, {:review_unit, buffer, unit, _target}}, _opts) do
    window_id =
      case TaskReviewWorkflow.focused(state) do
        {_, {_, _, parent}} -> parent
        nil -> state.workspace.windows.active
      end

    visit_unit(state, window_id, buffer, unit)
  end

  defp visit(state, {path, _position, {kind, _target}} = entry, _opts)
       when kind in [:captured_file, :picker_file] do
    visit_file_path(state, path, fn ->
      case ResultListWorkflow.open_location(state, entry) do
        {:ok, opened} -> {:ok, opened}
        {:unavailable, retained} -> {:error, retained}
      end
    end)
  end

  defp visit(state, {path, position, :file}, opts) do
    in_focused_window? = Keyword.get(opts, :in_focused_window?, false)

    visit_file_path(state, path, fn ->
      visit_plain_file(state, path, position, in_focused_window?)
    end)
  end

  @spec live_buffer_available(State.t(), Window.id(), pid()) :: :ok | {:error, atom()}
  defp live_buffer_available(state, pane, buffer) do
    with {:ok, %Window{content: {:buffer, ^buffer}}} <-
           Windows.fetch(state.workspace.windows, pane),
         false <- InFileReview.rejecting_buffer?(state, buffer) do
      :ok
    else
      true -> {:error, :review_in_progress}
      _other -> {:error, :unavailable}
    end
  end

  @doc "Checks an exact finding before a row action that does not move the cursor."
  @spec check_action(State.t(), Quickfix.entry()) :: :ok | {:error, State.t()}
  def check_action(%{interaction: %{quickfix: %{source: :review_check, id: id}}} = state, entry) do
    if current_trial_list?(state, id),
      do: check_entry(state, entry),
      else: {:error, announce_visit({:obsolete, state})}
  end

  def check_action(state, entry), do: check_entry(state, entry)

  defp current_trial_list?(state, id),
    do: Admission.current_list?(id, SessionState.project_root(state.workspace))

  defp check_entry(state, {_path, _position, {:live_buffer, pane, buffer, revision}}) do
    with :ok <- live_buffer_available(state, pane, buffer),
         ^revision <- Buffer.file_sync_revision(buffer) do
      :ok
    else
      {:error, :review_in_progress} -> {:error, announce_visit({:error, state})}
      _changed_or_unavailable -> {:error, announce_visit({:obsolete, state})}
    end
  catch
    :exit, _reason -> {:error, announce_visit({:obsolete, state})}
  end

  defp check_entry(_state, _entry), do: :ok

  @spec visit_file_path(State.t(), Path.t(), (-> {:ok | :error, State.t()})) ::
          {:ok | :error, State.t()}
  defp visit_file_path(state, path, visit) do
    if InFileReview.rejecting_path?(state, path), do: {:error, state}, else: visit.()
  end

  @spec visit_plain_file(State.t(), Path.t(), Buffer.position(), boolean()) ::
          {:ok | :error, State.t()}
  defp visit_plain_file(state, path, position, in_focused_window?) do
    opened =
      if in_focused_window?,
        do: BufferRegistry.open_path_in_focused_window(state, path),
        else: BufferManagement.execute(state, {:execute_ex_command, {:edit, path}})

    with buffer when is_pid(buffer) <- opened.workspace.buffers.active,
         false <- InFileReview.rejecting_buffer?(opened, buffer),
         {^path, _ver, _seq} = identity <- Buffer.file_sync_revision(buffer),
         {:ok, ^position} <- Buffer.move_to_if_snapshot(buffer, identity, position) do
      {:ok, opened}
    else
      _ -> {:error, opened}
    end
  catch
    :exit, _ -> {:error, state}
  end

  @doc "Visits the relocated position of the same pending unit without replacing another split."
  @spec jump_unit(State.t(), Window.id(), pid(), Minga.Buffer.UndoHistory.review_location()) ::
          State.t()
  def jump_unit(state, window_id, buffer, unit) do
    state |> visit_unit(window_id, buffer, unit) |> announce_visit()
  end

  @spec visit_unit(State.t(), Window.id(), pid(), Minga.Buffer.UndoHistory.review_location()) ::
          {:ok | :error, State.t()}
  defp visit_unit(state, window_id, buffer, unit) do
    windows = state.workspace.windows

    with false <- InFileReview.rejecting_buffer?(state, buffer),
         {:ok, %Window{content: {:buffer, _}} = window} <- Windows.fetch(windows, window_id),
         {:ok, position} <- Buffer.move_to_review_unit(buffer, unit) do
      target =
        window
        |> Window.show_buffer(buffer)
        |> MingaEditor.WindowSync.attach_window()
        |> Window.set_cursor(position)

      windows = Windows.replace_window(windows, window_id, target)
      focused = WindowFocus.focus_surviving_window(state, windows, window_id)

      case focused do
        %State{workspace: %{windows: %{active: ^window_id}, buffers: %{active: ^buffer}}} ->
          {:ok, Layout.invalidate(focused)}

        _ ->
          {:error, state}
      end
    else
      _ -> {:error, state}
    end
  catch
    :exit, _ -> {:error, state}
  end

  @spec announce_visit(visit_result()) :: State.t()
  defp announce_visit({:ok, state}), do: state

  defp announce_visit({:error, state}),
    do: NoticeWorkflow.publish(state, "The quickfix location is unavailable")

  defp announce_visit({:obsolete, state}),
    do:
      NoticeWorkflow.publish(
        state,
        "This Quickfix finding is obsolete. The buffer changed or closed"
      )
end
