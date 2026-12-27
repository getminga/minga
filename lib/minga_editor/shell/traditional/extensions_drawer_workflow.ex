defmodule MingaEditor.Shell.Traditional.ExtensionsDrawerWorkflow do
  @moduledoc """
  Opens, updates, and handles keys and clicks for the Extensions bottom drawer (`SPC h e l` and the modeline's Installing chip).

  Rendered over the existing generic `gui_structured_list` (`0xBB`) primitive using `surface_id: :install_output` without `FLAG_CONTIGUOUS_IDS`, so opening an extension's install output pushes `:install_output` on top of `:extensions` in `Drawers` and closing Install Output with `q` uncovers Extensions automatically.
  """

  alias MingaEditor.Commands
  alias MingaEditor.Commands.Extensions, as: ExtensionCommands
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.ExtensionsDrawer
  alias MingaEditor.Shell.Traditional.GroupedDrawer
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState

  @doc "Opens the Extensions drawer with keyboard focus."
  @spec open(EditorState.t()) :: EditorState.t()
  def open(%EditorState{} = state) do
    drawer =
      ExtensionsDrawer.new(
        next_offer(),
        state.extension_surfaces.extension_registry,
        state.feedback.extension_installs
      )

    update(state, &TraditionalState.open_extensions_drawer(&1, drawer))
  end

  @doc "Closes the Extensions drawer and restores the drawer beneath it."
  @spec close(EditorState.t()) :: EditorState.t()
  def close(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = state) do
    offer = OutputDrawerWorkflow.offer_on_uncover(shell, :extensions)
    update(state, &TraditionalState.close_extensions_drawer(&1, offer))
  end

  def close(%EditorState{} = state), do: state

  @doc "Whether the Extensions drawer is on screen and owns keyboard focus."
  @spec focused?(EditorState.t()) :: boolean()
  def focused?(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: shell |> TraditionalState.drawers() |> Drawers.focused?(:extensions)

  def focused?(%EditorState{}), do: false

  @doc "Refreshes an open or covered Extensions drawer after background install state changes."
  @spec installs_changed(EditorState.t()) :: EditorState.t()
  def installs_changed(%EditorState{} = state) do
    case kept(state) do
      %ExtensionsDrawer{} = drawer ->
        refreshed =
          ExtensionsDrawer.refresh(
            drawer,
            next_offer(),
            state.extension_surfaces.extension_registry,
            state.feedback.extension_installs
          )

        replace(state, refreshed)

      nil ->
        state
    end
  end

  @doc "Moves selection one row (or empty-state action) up or down."
  @spec move(EditorState.t(), :next | :previous) :: EditorState.t()
  def move(%EditorState{} = state, direction),
    do: change_shown(state, &ExtensionsDrawer.move(&1, direction))

  @doc "Switches the Extensions drawer filter (`:all`, `:installing`, `:failed`)."
  @spec set_filter(EditorState.t(), ExtensionsDrawer.filter()) :: EditorState.t()
  def set_filter(%EditorState{} = state, filter),
    do: change_shown(state, &ExtensionsDrawer.set_filter(&1, next_offer(), filter))

  @doc "Cycles the Extensions drawer filter (`:all -> :installing -> :failed -> :all`)."
  @spec cycle_filter(EditorState.t()) :: EditorState.t()
  def cycle_filter(%EditorState{} = state),
    do: change_shown(state, &ExtensionsDrawer.cycle_filter(&1, next_offer()))

  @doc "Opens installer output for the selected row, or for `row_id` when given."
  @spec open_output(EditorState.t(), non_neg_integer()) :: EditorState.t()
  def open_output(%EditorState{} = state, row_id \\ 0) do
    case target_entry(state, row_id) do
      %{name: name, install_stage: stage} when stage != nil ->
        ExtensionCommands.show_install_output(state, name)

      %{name: name} ->
        NoticeWorkflow.publish(state, "#{name} did not install in the background")

      nil ->
        state
    end
  end

  @doc "Retries a failed install for the selected row, or for `row_id` when given."
  @spec retry(EditorState.t(), non_neg_integer()) :: EditorState.t()
  def retry(%EditorState{} = state, row_id \\ 0) do
    case target_entry(state, row_id) do
      %{name: name, group: :failed} ->
        ExtensionCommands.retry_install(state, name)

      %{name: name} ->
        NoticeWorkflow.publish(state, "#{name} is not waiting for a retry")

      nil ->
        state
    end
  end

  @doc "Checks for updates for the selected installed non-built-in extension, or for `row_id` when given."
  @spec update_extension(EditorState.t(), non_neg_integer()) :: EditorState.t()
  def update_extension(%EditorState{} = state, row_id \\ 0) do
    case target_entry(state, row_id) do
      %{name: name, group: :installed, actions: actions} ->
        maybe_update_extension(state, name, actions)

      %{name: name} ->
        NoticeWorkflow.publish(state, "#{name} is not ready for update")

      nil ->
        state
    end
  end

  @spec maybe_update_extension(EditorState.t(), atom(), [{String.t(), String.t()}]) ::
          EditorState.t()
  defp maybe_update_extension(state, name, actions) do
    if GroupedDrawer.has_action?(actions, "update_extension") do
      alias Minga.Extension.Updater

      Task.start(fn -> Updater.check_single(name) end)

      state
      |> update(&TraditionalState.blur_drawer/1)
      |> NoticeWorkflow.publish("Checking #{name} for updates...")
    else
      NoticeWorkflow.publish(state, "#{name} is a built-in extension and cannot be updated")
    end
  end

  @doc "Opens the user's `config.exs`."
  @spec open_config(EditorState.t()) :: EditorState.t()
  def open_config(%EditorState{} = state) do
    closed = if shown(state), do: close(state), else: state

    case Commands.execute(closed, :open_config) do
      {next, _action} -> next
      next -> next
    end
  end

  @doc "Activates the selected row (or `row_id` when given), or the selected empty-state action."
  @spec activate(EditorState.t(), non_neg_integer()) :: EditorState.t()
  def activate(%EditorState{} = state, row_id \\ 0) do
    case shown(state) do
      %ExtensionsDrawer{all_rows: [], empty_selected: 0} ->
        state |> close() |> ExtensionCommands.browse_documented()

      %ExtensionsDrawer{all_rows: []} ->
        open_config(state)

      %ExtensionsDrawer{rows: []} ->
        set_filter(state, :all)

      %ExtensionsDrawer{} ->
        activate_entry(state, target_entry(state, row_id))

      nil ->
        state
    end
  end

  @doc "Applies a frontend `surface_action` addressed to the Extensions drawer."
  @spec click(EditorState.t(), non_neg_integer(), String.t(), non_neg_integer()) ::
          EditorState.t()
  def click(%EditorState{} = state, offer, action_id, row_id) do
    case shown(state) do
      %ExtensionsDrawer{offer: ^offer} -> dispatch_click(state, action_id, row_id)
      _stale -> state
    end
  end

  @spec dispatch_click(EditorState.t(), String.t(), non_neg_integer()) :: EditorState.t()
  defp dispatch_click(state, "close", 0), do: close(state)
  defp dispatch_click(state, "filter_all", 0), do: set_filter(state, :all)
  defp dispatch_click(state, "filter_installing", 0), do: set_filter(state, :installing)
  defp dispatch_click(state, "filter_failed", 0), do: set_filter(state, :failed)
  defp dispatch_click(state, "output", row_id), do: open_output(state, row_id)
  defp dispatch_click(state, "retry", 0), do: retry(state, 0)
  defp dispatch_click(state, "retry_extension", row_id), do: retry(state, row_id)
  defp dispatch_click(state, "update_extension", row_id), do: update_extension(state, row_id)
  defp dispatch_click(state, "config", _row_id), do: open_config(state)
  defp dispatch_click(state, "open_config", _row_id), do: open_config(state)

  defp dispatch_click(state, "extension_browse_documented", _row_id),
    do: state |> close() |> ExtensionCommands.browse_documented()

  defp dispatch_click(state, "visit", row_id) when row_id > 0 do
    state
    |> change_shown(&ExtensionsDrawer.select_id(&1, row_id))
    |> activate(row_id)
  end

  defp dispatch_click(state, _unknown, _row_id), do: state

  @spec activate_entry(EditorState.t(), ExtensionsDrawer.row_entry() | nil) :: EditorState.t()
  defp activate_entry(state, %{name: name, install_stage: stage}) when stage != nil,
    do: ExtensionCommands.show_install_output(state, name)

  defp activate_entry(state, %{name: name, version: version, status: status, source: source}),
    do: NoticeWorkflow.publish(state, "#{name} #{version} · #{status} · #{source}")

  defp activate_entry(state, nil), do: state

  @spec target_entry(EditorState.t(), non_neg_integer()) :: ExtensionsDrawer.row_entry() | nil
  defp target_entry(state, 0) do
    case shown(state) do
      %ExtensionsDrawer{} = drawer -> ExtensionsDrawer.selected_entry(drawer)
      nil -> nil
    end
  end

  defp target_entry(state, row_id) when row_id > 0 do
    case shown(state) do
      %ExtensionsDrawer{} = drawer -> ExtensionsDrawer.entry_by_id(drawer, row_id)
      nil -> nil
    end
  end

  @spec shown(EditorState.t()) :: ExtensionsDrawer.t() | nil
  def shown(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: TraditionalState.extensions_drawer(shell)

  def shown(%EditorState{}), do: nil

  @spec kept(EditorState.t()) :: ExtensionsDrawer.t() | nil
  def kept(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: shell.extensions_drawer

  def kept(%EditorState{}), do: nil

  @spec change_shown(EditorState.t(), (ExtensionsDrawer.t() -> ExtensionsDrawer.t())) ::
          EditorState.t()
  defp change_shown(state, fun) do
    case shown(state) do
      nil -> state
      drawer -> replace(state, fun.(drawer))
    end
  end

  @spec replace(EditorState.t(), ExtensionsDrawer.t()) :: EditorState.t()
  defp replace(state, drawer),
    do: update(state, &TraditionalState.update_extensions_drawer(&1, drawer))

  @spec next_offer() :: pos_integer()
  defp next_offer, do: GroupedDrawer.next_offer()

  @spec update(EditorState.t(), (TraditionalState.t() -> TraditionalState.t())) ::
          EditorState.t()
  defp update(state, fun), do: GroupedDrawer.update_traditional_state(state, fun)
end
