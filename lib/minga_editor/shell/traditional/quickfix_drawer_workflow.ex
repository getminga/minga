defmodule MingaEditor.Shell.Traditional.QuickfixDrawerWorkflow do
  @moduledoc """
  Shows the editor's shared quickfix list in the `*quickfix*` bottom drawer and applies the drawer's keys and clicks.

  The drawer reads the editor's installed list. Visits go through `MingaEditor.QuickfixWorkflow`, the same path `]q` / `[q` take, so the list keeps working after the drawer closes. A row is addressed by its list identity and index, so a click on a replaced list does nothing.
  """

  alias Minga.Buffer
  alias MingaEditor.Commands.InlineAsk
  alias MingaEditor.FocusOwner
  alias MingaEditor.Quickfix
  alias MingaEditor.QuickfixWorkflow
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.GroupedDrawer
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.QuickfixDrawer
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Picker.{LocationSource, Source}

  @typedoc "A frontend click: close the drawer, visit a row, or open its Act Menu."
  @type action :: :close | {:visit, non_neg_integer()} | {:act_menu, non_neg_integer()}

  @type act_action :: :open | :open_in_split | :ask | :copy_location

  @doc """
  Installs `list` as the shared quickfix list and shows it in the drawer with the keyboard.

  An empty list closes the drawer if it is showing and says the list is empty, so the drawer never shows a list with no rows.
  """
  @spec show(EditorState.t(), Quickfix.t()) :: EditorState.t()
  def show(%EditorState{} = state, %Quickfix{} = list),
    do: state |> EditorState.put_quickfix(list) |> reveal()

  @doc "Shows the already installed list and deliberately takes keyboard focus."
  @spec reveal(EditorState.t()) :: EditorState.t()
  def reveal(%EditorState{} = state) do
    case Quickfix.size(state.interaction.quickfix) do
      0 -> state |> close() |> NoticeWorkflow.publish("The quickfix list is empty")
      _rows -> update(state, &TraditionalState.open_quickfix_drawer/1)
    end
  end

  @doc "Removes an empty drawer while preserving keyboard focus outside it."
  @spec close_empty(EditorState.t()) :: EditorState.t()
  def close_empty(%EditorState{} = state) do
    if current(state) != nil and not focused?(state) do
      state |> close() |> update(&TraditionalState.blur_drawer/1)
    else
      close(state)
    end
  end

  @doc "Whether the quickfix drawer is on screen and has the keyboard."
  @spec focused?(EditorState.t()) :: boolean()
  def focused?(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: shell |> TraditionalState.drawers() |> Drawers.focused?(:quickfix)

  def focused?(%EditorState{}), do: false

  @doc "Closes the drawer and brings back the drawer it covered. The list stays for `]q` / `[q`."
  @spec close(EditorState.t()) :: EditorState.t()
  def close(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = state) do
    offer = OutputDrawerWorkflow.offer_on_uncover(shell, :quickfix)
    update(state, &TraditionalState.close_quickfix_drawer(&1, offer))
  end

  def close(%EditorState{} = state), do: state

  @doc "Moves the drawer's highlight one row."
  @spec move(EditorState.t(), :next | :previous) :: EditorState.t()
  def move(%EditorState{} = state, direction) do
    list = state.interaction.quickfix
    update(state, &TraditionalState.move_quickfix_selection(&1, list, direction))
  end

  @doc "Visits the highlighted row; the drawer stays on screen and the keyboard goes to the file."
  @spec activate_selected(EditorState.t()) :: EditorState.t()
  def activate_selected(%EditorState{} = state) do
    list = state.interaction.quickfix

    with drawer when drawer != nil <- current(state),
         index when is_integer(index) <- QuickfixDrawer.selected(drawer, list) do
      visit(state, list.id, index)
    else
      _nothing -> state
    end
  end

  @doc """
  `]q` / `[q` from the drawer: steps the list like the editor does and hands the keyboard to the file.

  When the list is empty or the location is unavailable the keyboard stays in the drawer, beside the notice that says why.
  """
  @spec step(EditorState.t(), :next | :previous) :: EditorState.t()
  def step(%EditorState{} = state, direction) do
    case QuickfixWorkflow.step_result(state, direction) do
      {:ok, visited} -> update(visited, &TraditionalState.blur_drawer/1)
      {:error, unvisited} -> unvisited
    end
  end

  @doc "Applies a click only to the list the frontend showed, while the drawer is on screen."
  @spec click(EditorState.t(), Quickfix.id(), action()) :: EditorState.t()
  def click(%EditorState{} = state, offer, action) do
    with drawer when drawer != nil <- current(state),
         %Quickfix{id: ^offer} <- state.interaction.quickfix do
      case action do
        :close -> close(state)
        {:visit, index} -> visit(state, offer, index)
        {:act_menu, index} -> open_act_menu(state, {:index, offer, index})
      end
    else
      _stale -> state
    end
  end

  @doc "Opens the Act Menu for the selected quickfix row or a specific list index."
  @spec open_act_menu(
          EditorState.t(),
          :selected | {:index, Quickfix.id(), non_neg_integer()}
        ) :: EditorState.t()
  def open_act_menu(%EditorState{} = state, target) do
    list = state.interaction.quickfix

    with :none <- FocusOwner.exclusive_modal(state),
         drawer when drawer != nil <- current(state),
         index when is_integer(index) <- resolve_act_index(drawer, list, target),
         {path, {line, _col}, _target} = entry <- Enum.at(Quickfix.entries(list), index),
         :ok <- QuickfixWorkflow.check_action(state, entry) do
      title = "#{Path.basename(path)}:#{line + 1}"
      lead = [{"This item", "↩", "Open", "↩", "", false, {:quickfix_drawer, :open}}]

      rows =
        [
          {"This item", "s", "Open in split", "", "", false, {:quickfix_drawer, :open_in_split}},
          {"This item", "a", "Ask Minga about this", "", "", false, {:quickfix_drawer, :ask}}
        ] ++ copy_action(entry)

      menu =
        ActMenu.new(
          title,
          :neutral,
          nil,
          {:quickfix_drawer, list.id, index, entry},
          lead,
          rows
        )

      ActMenuWorkflow.replace(state, menu)
    else
      {:error, unvisited} -> unvisited
      _empty_or_stale -> state
    end
  end

  @spec copy_action(Quickfix.entry()) :: [tuple()]
  defp copy_action({_name, _position, {:live_buffer, _, _, {nil, _, _}}}), do: []

  defp copy_action(_entry),
    do: [{"This item", "l", "Copy file:line", "", "", false, {:quickfix_drawer, :copy_location}}]

  @doc "Returns true when the Quickfix drawer still shows the exact offered list entry."
  @spec act_source_current?(
          EditorState.t(),
          Quickfix.id(),
          non_neg_integer(),
          Quickfix.entry()
        ) :: boolean()
  def act_source_current?(%EditorState{} = state, list_id, index, entry) do
    list = state.interaction.quickfix

    current(state) != nil and list.id == list_id and
      Enum.at(Quickfix.entries(list), index) == entry
  end

  @doc "Executes a chosen action from a Quickfix drawer Act Menu."
  @spec run_act_menu_action(
          EditorState.t(),
          Quickfix.id(),
          non_neg_integer(),
          Quickfix.entry(),
          act_action()
        ) :: EditorState.t()
  def run_act_menu_action(%EditorState{} = state, list_id, index, _entry, :open),
    do: visit(state, list_id, index)

  def run_act_menu_action(
        %EditorState{} = state,
        list_id,
        index,
        {_path, _position, {:live_buffer, _, _, _}},
        :open_in_split
      ) do
    case QuickfixWorkflow.jump(state, list_id, index) do
      {:ok, visited} -> Source.split_vertical_focused(visited)
      {:error, unvisited} -> unvisited
      :stale -> state
    end
  end

  def run_act_menu_action(%EditorState{} = state, list_id, index, _entry, :open_in_split) do
    split_state = Source.split_vertical_focused(state)

    case QuickfixWorkflow.jump(split_state, list_id, index, in_focused_window?: true) do
      {:ok, visited} ->
        update(visited, &TraditionalState.blur_drawer/1)

      {:error, _unvisited} ->
        NoticeWorkflow.publish(state, "The quickfix location is unavailable")

      :stale ->
        state
    end
  end

  def run_act_menu_action(%EditorState{} = state, list_id, index, entry, :ask) do
    case QuickfixWorkflow.jump(state, list_id, index) do
      {:ok, visited} ->
        blurred = update(visited, &TraditionalState.blur_drawer/1)
        open_inline_ask(blurred, entry)

      {:error, unvisited} ->
        unvisited

      :stale ->
        state
    end
  end

  def run_act_menu_action(
        %EditorState{} = state,
        list_id,
        index,
        {path, {line, _col}, _target} = entry,
        :copy_location
      ) do
    if act_source_current?(state, list_id, index, entry) do
      case QuickfixWorkflow.check_action(state, entry) do
        :ok -> LocationSource.copy_location(state, path, line + 1)
        {:error, unvisited} -> unvisited
      end
    else
      state
    end
  end

  @doc "The start of a two-key drawer binding (`]q`) the drawer is waiting to finish, or nil."
  @spec awaited_key(EditorState.t()) :: Minga.Keymap.Bindings.node_t() | nil
  def awaited_key(%EditorState{} = state), do: GroupedDrawer.awaited_key(state)

  @doc "Remembers the start of a two-key drawer binding, or clears it with nil."
  @spec await_key(EditorState.t(), Minga.Keymap.Bindings.node_t() | nil) :: EditorState.t()
  def await_key(%EditorState{} = state, prefix), do: GroupedDrawer.await_key(state, prefix)

  @spec resolve_act_index(
          QuickfixDrawer.t(),
          Quickfix.t(),
          :selected | {:index, Quickfix.id(), non_neg_integer()}
        ) :: non_neg_integer() | nil
  defp resolve_act_index(drawer, list, :selected), do: QuickfixDrawer.selected(drawer, list)

  defp resolve_act_index(_drawer, %Quickfix{id: id}, {:index, id, index})
       when is_integer(index) and index >= 0,
       do: index

  defp resolve_act_index(_drawer, _list, _stale), do: nil

  @spec open_inline_ask(EditorState.t(), Quickfix.entry()) :: EditorState.t()
  defp open_inline_ask(
         %{workspace: %{buffers: %{active: buffer}}} = state,
         {path, {line, _col}, _target}
       )
       when is_pid(buffer) do
    line_text =
      try do
        Buffer.content_on_lines(buffer, line, line)
      catch
        :exit, _gone -> ""
      end

    header = "Quickfix item at #{Path.basename(path)}:#{line + 1}"
    context = if line_text == "", do: header, else: header <> "\n\n" <> line_text
    InlineAsk.open_with_context(state, buffer, line, {line, line}, context)
  end

  defp open_inline_ask(state, _entry), do: state

  @spec visit(EditorState.t(), Quickfix.id(), non_neg_integer()) :: EditorState.t()
  defp visit(state, id, index) do
    case QuickfixWorkflow.jump(state, id, index) do
      {:ok, visited} -> update(visited, &TraditionalState.blur_drawer/1)
      {:error, unvisited} -> unvisited
      :stale -> state
    end
  end

  @spec current(EditorState.t()) :: QuickfixDrawer.t() | nil
  defp current(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: TraditionalState.quickfix_drawer(shell)

  defp current(%EditorState{}), do: nil

  @spec update(EditorState.t(), (TraditionalState.t() -> TraditionalState.t())) ::
          EditorState.t()
  defp update(
         %EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = state,
         fun
       ),
       do: %{
         state
         | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, fun.(shell))
       }

  defp update(%EditorState{} = state, _fun), do: state
end
