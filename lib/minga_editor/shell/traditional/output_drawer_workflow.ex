defmodule MingaEditor.Shell.Traditional.OutputDrawerWorkflow do
  @moduledoc "Applies keyboard and semantic actions to the live output offer."

  alias Minga.Clipboard
  alias MingaEditor.FocusOwner
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.OutputDrawer
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.GroupedDrawer
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State
  alias MingaEditor.UI.Panel.MessageStore
  alias MingaEditor.UI.Picker.OutputFilterSource
  alias MingaEditor.UI.Prompt.OutputQuery

  @type local_action ::
          :close
          | :visit
          | :act_menu
          | :hold
          | :latest
          | :reset_filters
          | :open_query
          | :open_levels
          | :open_subsystems
          | {:move, OutputDrawer.move()}
          | {:resize_by, -5 | 5}
  @type act_action :: :copy_message | :filter_source
  @type target :: {OutputDrawer.offer(), MessageStore.stream_instance()}

  @doc "Opens a new offer even when the same preset was already showing."
  @spec open(State.t(), OutputDrawer.preset()) :: State.t()
  def open(%State{shell_runtime: %Runtime{state: %ShellState{} = shell}} = state, preset) do
    state = State.ensure_message_stream(state)

    install(
      state,
      ShellState.open_output(shell, next_offer(), preset, state.render.message_store)
    )
  end

  def open(%State{} = state, _preset), do: state

  @doc "Opens a preset as `open/2` does, with the row `row_id` selected when the preset shows it."
  @spec open_at(State.t(), OutputDrawer.preset(), pos_integer() | nil) :: State.t()
  def open_at(state, preset, nil), do: open(state, preset)

  def open_at(state, preset, row_id) when is_integer(row_id) do
    state = open(state, preset)

    case current(state) do
      {shell, drawer} -> change(state, shell, drawer, {:select, row_id})
      nil -> state
    end
  end

  @doc "Mints a new offer only when closing this drawer would uncover output."
  @spec offer_on_uncover(ShellState.t(), Drawers.kind()) :: OutputDrawer.offer() | nil
  def offer_on_uncover(%ShellState{} = shell, closing) do
    if Drawers.hidden_under(ShellState.drawers(shell), closing) == :output,
      do: next_offer()
  end

  @spec next_offer() :: OutputDrawer.offer()
  defp next_offer, do: System.unique_integer([:positive, :monotonic])

  @doc "Applies a local keyboard action to the currently focused offer."
  @spec key(State.t(), local_action()) :: State.t()
  def key(state, action) do
    case current(state) do
      {shell, drawer} -> dispatch_key(state, shell, drawer, action)
      nil -> state
    end
  end

  @doc "Checks offer identity before dispatching a structured-list action; unknown inputs cannot act."
  @spec click(State.t(), term(), term()) :: State.t()
  def click(state, offer, action) do
    with {shell, %OutputDrawer{offer: ^offer} = drawer} <- current(state),
         %MessageStore{stream_instance: stream} when stream > 0 <- state.render.message_store do
      dispatch(state, shell, drawer, action)
    else
      _stale -> state
    end
  end

  @doc "Checks identity before dispatching a frontend action; unknown inputs cannot act."
  @spec click(State.t(), term(), term(), term()) :: State.t()
  def click(state, offer, stream, action) do
    with {shell, %OutputDrawer{offer: ^offer} = drawer} <- current(state),
         %MessageStore{stream_instance: ^stream} when stream > 0 <- state.render.message_store do
      dispatch(state, shell, drawer, action)
    else
      _stale -> state
    end
  end

  @doc "Returns the visible offer and stream identities for an editor-owned filter prompt."
  @spec target(State.t()) :: target() | nil
  def target(state) do
    case current(state) do
      {_shell, drawer} -> {drawer.offer, state.render.message_store.stream_instance}
      nil -> nil
    end
  end

  @doc "The start of a two-key drawer binding (`g.`) the drawer is waiting to finish, or nil."
  @spec awaited_key(State.t()) :: Minga.Keymap.Bindings.node_t() | nil
  def awaited_key(%State{} = state), do: GroupedDrawer.awaited_key(state)

  @doc "Remembers the start of a two-key drawer binding, or clears it with nil."
  @spec await_key(State.t(), Minga.Keymap.Bindings.node_t() | nil) :: State.t()
  def await_key(%State{} = state, prefix), do: GroupedDrawer.await_key(state, prefix)

  @doc "Returns true when the Output drawer still renders the exact offered log row."
  @spec act_source_current?(
          State.t(),
          OutputDrawer.offer(),
          MessageStore.stream_instance(),
          pos_integer()
        ) :: boolean()
  def act_source_current?(%State{} = state, offer, stream_instance, row_id) do
    store = state.render.message_store

    case current(state) do
      {_shell, %OutputDrawer{offer: ^offer} = drawer}
      when store.stream_instance == stream_instance ->
        OutputDrawer.rendered?(drawer, store, row_id)

      _closed_or_changed ->
        false
    end
  end

  @doc "Executes a chosen action from an Output drawer Act Menu."
  @spec run_act_menu_action(
          State.t(),
          OutputDrawer.offer(),
          MessageStore.stream_instance(),
          pos_integer(),
          act_action()
        ) :: State.t()
  def run_act_menu_action(%State{} = state, offer, stream_instance, row_id, action) do
    store = state.render.message_store

    with {shell, %OutputDrawer{offer: ^offer} = drawer} <- current(state),
         %MessageStore{stream_instance: ^stream_instance} <- store,
         {:ok, row} <- fetch_rendered_row(drawer, store, row_id) do
      apply_act_action(state, shell, drawer, row, action)
    else
      _stale -> NoticeWorkflow.publish(state, "The target changed. Open the act menu again.")
    end
  end

  @spec apply_act_action(
          State.t(),
          ShellState.t(),
          OutputDrawer.t(),
          Minga.RenderModel.UI.OutputDrawer.row(),
          act_action()
        ) :: State.t()
  defp apply_act_action(state, _shell, _drawer, row, :copy_message) do
    Clipboard.write_async(row.text)
    NoticeWorkflow.publish(state, "Copied message")
  end

  defp apply_act_action(state, shell, drawer, row, :filter_source),
    do: change(state, shell, drawer, {:only_subsystem, row.subsystem})

  @spec dispatch_key(State.t(), ShellState.t(), OutputDrawer.t(), local_action()) :: State.t()
  defp dispatch_key(state, shell, drawer, :visit),
    do: dispatch(state, shell, drawer, {:visit, drawer.selected_id})

  defp dispatch_key(state, shell, drawer, :act_menu),
    do: dispatch(state, shell, drawer, {:act_menu, drawer.selected_id})

  defp dispatch_key(state, shell, drawer, {action, _value} = key)
       when action in [:move, :resize_by],
       do: change(state, shell, drawer, key)

  defp dispatch_key(state, shell, drawer, action), do: dispatch(state, shell, drawer, action)

  @spec dispatch(State.t(), ShellState.t(), OutputDrawer.t(), term()) :: State.t()
  defp dispatch(state, shell, _drawer, :close), do: install(state, ShellState.close_output(shell))

  defp dispatch(state, _shell, _drawer, :open_query), do: OutputQuery.open(state)
  defp dispatch(state, _shell, _drawer, :open_levels), do: OutputFilterSource.open(state, :level)

  defp dispatch(state, _shell, _drawer, :open_subsystems),
    do: OutputFilterSource.open(state, :subsystem)

  defp dispatch(state, _shell, drawer, {:visit, id}) do
    store = state.render.message_store

    if OutputDrawer.rendered?(drawer, store, id) do
      case MessageStore.source(store, id) do
        path when is_binary(path) -> visit(state, path)
        nil -> state
      end
    else
      state
    end
  end

  defp dispatch(state, _shell, drawer, {:act_menu, id}), do: open_act_menu(state, drawer, id)

  defp dispatch(state, shell, drawer, {:select, id} = action) do
    if OutputDrawer.rendered?(drawer, state.render.message_store, id) do
      change(state, ShellState.focus_drawer(shell), drawer, action)
    else
      state
    end
  end

  defp dispatch(state, shell, drawer, {kind, _value} = action)
       when kind in [:toggle_level, :toggle_subsystem, :query, :resize],
       do: change(state, shell, drawer, action)

  defp dispatch(state, shell, drawer, {kind, _id, _stamp} = action)
       when kind in [:scrolled_away, :viewport],
       do: change(state, shell, drawer, action)

  defp dispatch(state, shell, drawer, action) when action in [:reset_filters, :latest, :hold],
    do: change(state, shell, drawer, action)

  defp dispatch(state, _shell, _drawer, _action), do: state

  @spec open_act_menu(State.t(), OutputDrawer.t(), non_neg_integer()) :: State.t()
  defp open_act_menu(state, drawer, row_id) when is_integer(row_id) and row_id > 0 do
    store = state.render.message_store

    with :none <- FocusOwner.exclusive_modal(state),
         {:ok, row} <- fetch_rendered_row(drawer, store, row_id) do
      trimmed = row.text |> String.trim() |> String.slice(0, 60)
      title = if trimmed == "", do: "Message", else: trimmed

      lead = [
        {"This message", "↩", "Copy message", "", "", false, {:output_drawer, :copy_message}}
      ]

      filter_row =
        case OutputDrawer.subsystem_name(row.subsystem) do
          source_name when is_binary(source_name) ->
            [
              {"This message", "f", "Filter by #{source_name}", "", "", false,
               {:output_drawer, :filter_source}}
            ]

          nil ->
            []
        end

      source = {:output_drawer, drawer.offer, store.stream_instance, row_id}
      menu = ActMenu.new(title, :neutral, nil, source, lead, filter_row)
      ActMenuWorkflow.replace(state, menu)
    else
      _empty_or_stale -> state
    end
  end

  defp open_act_menu(state, _drawer, _row_id), do: state

  @spec fetch_rendered_row(OutputDrawer.t(), MessageStore.t(), pos_integer()) ::
          {:ok, Minga.RenderModel.UI.OutputDrawer.row()} | :error
  defp fetch_rendered_row(drawer, store, row_id) do
    if OutputDrawer.rendered?(drawer, store, row_id) do
      case MessageStore.row(store, row_id) do
        {:value, row} -> {:ok, row}
        :none -> :error
      end
    else
      :error
    end
  end

  @spec change(State.t(), ShellState.t(), OutputDrawer.t(), term()) :: State.t()
  defp change(state, shell, drawer, action) do
    next = OutputDrawer.change(drawer, state.render.message_store, action)
    install(state, ShellState.update_output(shell, next))
  end

  @spec visit(State.t(), String.t()) :: State.t()
  defp visit(state, path) do
    if File.regular?(path) do
      case BufferRegistry.open_file_by_path_result(state, path) do
        {:ok, opened} ->
          shell = Runtime.state(opened.shell_runtime)
          install(opened, shell |> ShellState.close_output() |> ShellState.blur_drawer())

        {:error, _reason} ->
          state
      end
    else
      state
    end
  end

  @spec current(State.t()) :: {ShellState.t(), OutputDrawer.t()} | nil
  defp current(%State{
         shell_runtime: %Runtime{state: %ShellState{output: %OutputDrawer{} = drawer} = shell}
       }) do
    if Drawers.showing?(shell.drawers, :output), do: {shell, drawer}
  end

  defp current(%State{}), do: nil

  @spec install(State.t(), ShellState.t()) :: State.t()
  defp install(state, shell),
    do: %{state | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell)}
end
