defmodule MingaEditor.QuickfixWorkflow do
  @moduledoc "Visits shared quickfix entries through an explicit file window."

  alias Minga.Buffer
  alias Minga.Command.Parser
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Input.Ordered
  alias MingaEditor.KeyDispatch
  alias MingaEditor.Layout
  alias MingaEditor.Quickfix
  alias MingaEditor.ResultListWorkflow
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.State
  alias MingaEditor.State.Windows
  alias MingaEditor.{Window, WindowFocus}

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
        |> State.put_quickfix(list)
        |> visit(entry)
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
        |> State.put_quickfix(list)
        |> visit(entry, opts)
        |> clear_quickfix_selection()
        |> announced()
    end
  end

  @spec clear_quickfix_selection({:ok | :error, State.t()}) ::
          {:ok | :error, State.t()}
  defp clear_quickfix_selection({:ok, state}) do
    runtime = Runtime.clear_quickfix_selection(state.shell_runtime)
    {:ok, %{state | shell_runtime: runtime}}
  end

  defp clear_quickfix_selection(visited), do: visited

  @spec announced({:ok | :error, State.t()}) :: {:ok | :error, State.t()}
  defp announced({result, _state} = visited), do: {result, announce_visit(visited)}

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
  defp each_item(state, parsed) do
    case Quickfix.entries(state.interaction.quickfix) do
      [] -> NoticeWorkflow.publish(state, "The quickfix list is empty")
      entries -> execute_items(state, entries, parsed)
    end
  end

  @spec execute_items(State.t(), [Quickfix.entry()], Parser.parsed()) :: State.t()
  defp execute_items(state, [], _parsed), do: state

  defp execute_items(state, [entry | rest], parsed) do
    case visit(state, entry) do
      {:ok, focused} ->
        command =
          if match?({:normal, :whole_buffer, _}, parsed), do: normal_at_item(parsed), else: parsed

        focused
        |> KeyDispatch.dispatch_command({:execute_ex_command, command})
        |> settle_item(rest, parsed)

      {:error, _} = error ->
        announce_visit(error)
    end
  end

  @spec settle_item(State.t(), [Quickfix.entry()], Parser.parsed()) :: State.t()
  defp settle_item(state, rest, parsed) do
    if Ordered.suspended_replay?(state) do
      Ordered.after_replay(state, fn
        state, :resume -> continue_items(state, rest, parsed)
        state, :abort -> state
      end)
    else
      continue_items(state, rest, parsed)
    end
  end

  @spec continue_items(State.t(), [Quickfix.entry()], Parser.parsed()) :: State.t()
  defp continue_items(state, rest, parsed) do
    if state.workspace.editing.pending_keep != nil or Minga.Editing.mode(state) != :normal do
      NoticeWorkflow.publish(
        state,
        "Quickfix stopped at a command that needs another input or decision"
      )
    else
      execute_items(state, rest, parsed)
    end
  end

  @spec normal_at_item({:normal, :whole_buffer, String.t()}) :: Parser.parsed()
  defp normal_at_item({:normal, :whole_buffer, keys}), do: {:normal, :current_line, keys}

  @spec visit(State.t(), Quickfix.entry(), keyword()) :: {:ok | :error, State.t()}
  defp visit(state, entry, opts \\ [])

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

  @spec announce_visit({:ok | :error, State.t()}) :: State.t()
  defp announce_visit({:ok, state}), do: state

  defp announce_visit({:error, state}),
    do: NoticeWorkflow.publish(state, "The quickfix location is unavailable")
end
