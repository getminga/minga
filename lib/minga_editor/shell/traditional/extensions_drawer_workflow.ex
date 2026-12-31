defmodule MingaEditor.Shell.Traditional.ExtensionsDrawerWorkflow do
  @moduledoc """
  Opens, updates, and handles keys and clicks for the Extensions bottom drawer (`SPC h e l` and the modeline's Installing chip).

  Uses the ordinary snapshot drawer slot and the shared drawer stack.
  """

  alias Minga.Keymap.Scope
  alias MingaEditor.Commands
  alias MingaEditor.Commands.Extensions, as: ExtensionCommands
  alias MingaEditor.FileTree.EmptyFolder
  alias MingaEditor.FocusOwner
  @behaviour MingaEditor.Shell.Traditional.SnapshotDrawer

  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.ExtensionsDrawer
  alias MingaEditor.Shell.Traditional.GroupedDrawer
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.SnapshotDrawer
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState

  @impl true
  @spec input_handler() :: module()
  def input_handler, do: MingaEditor.Input.ExtensionsDrawer

  @impl true
  @spec native_key_policy() :: MingaEditor.Input.SnapshotDrawer.KeyBinding.policy()
  def native_key_policy,
    do:
      {:visit,
       %{?o => "output", ?r => "retry_extension", ?u => "update_extension", ?e => "config"}}

  @impl true
  @spec same_row_targets?(ExtensionsDrawer.t(), ExtensionsDrawer.t()) :: boolean()
  def same_row_targets?(old, next) do
    GroupedDrawer.same_row_targets?(old, next) and
      ExtensionsDrawer.toolbar_targets(old) == ExtensionsDrawer.toolbar_targets(next)
  end

  @impl true
  @spec project(ExtensionsDrawer.t(), boolean()) :: Minga.RenderModel.UI.StructuredList.t()
  def project(drawer, focused?), do: StructuredListBuilder.build_extensions(drawer, focused?)

  @type act_action :: :show_output | :retry | :check_updates | :open_config

  @doc "Opens the Extensions drawer with keyboard focus."
  @spec open(EditorState.t()) :: EditorState.t()
  def open(%EditorState{} = state) do
    drawer =
      ExtensionsDrawer.new(
        next_offer(),
        state.extension_surfaces.extension_registry,
        state.feedback.extension_installs
      )

    update(state, &TraditionalState.open_snapshot_drawer(&1, __MODULE__, drawer))
  end

  @doc "Closes the Extensions drawer and restores the drawer beneath it."
  @spec close(EditorState.t()) :: EditorState.t()
  def close(%EditorState{} = state), do: SnapshotDrawer.close(state, __MODULE__)

  @doc "Whether the Extensions drawer is on screen and owns keyboard focus."
  @spec focused?(EditorState.t()) :: boolean()
  def focused?(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: shell |> TraditionalState.drawers() |> Drawers.focused?({:snapshot, __MODULE__})

  def focused?(%EditorState{}), do: false

  @doc "The start of a two-key drawer binding (`g.`) the drawer is waiting to finish, or nil."
  @spec awaited_key(EditorState.t()) :: Minga.Keymap.Bindings.node_t() | nil
  def awaited_key(%EditorState{} = state), do: GroupedDrawer.awaited_key(state)

  @doc "Remembers the start of a two-key drawer binding, or clears it with nil."
  @spec await_key(EditorState.t(), Minga.Keymap.Bindings.node_t() | nil) :: EditorState.t()
  def await_key(%EditorState{} = state, prefix), do: GroupedDrawer.await_key(state, prefix)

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
      state
      |> update(&TraditionalState.blur_drawer/1)
      |> ExtensionCommands.check_single_update(name)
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

  @doc "Runs an admitted frontend action on the displayed extension."
  @impl true
  @spec click(EditorState.t(), String.t(), non_neg_integer()) :: EditorState.t()
  def click(state, "close", 0), do: close(state)
  def click(state, "filter_all", 0), do: set_filter(state, :all)
  def click(state, "filter_installing", 0), do: set_filter(state, :installing)
  def click(state, "filter_failed", 0), do: set_filter(state, :failed)
  def click(state, "output", 0), do: run_toolbar(state, :output)
  def click(state, "output", row_id), do: open_output(state, row_id)
  def click(state, "retry", 0), do: run_toolbar(state, :retry)
  def click(state, "retry_extension", row_id), do: retry(state, row_id)
  def click(state, "update_extension", row_id), do: update_extension(state, row_id)
  def click(state, "config", _row_id), do: open_config(state)
  def click(state, "open_config", _row_id), do: open_config(state)

  def click(state, "extension_browse_documented", _row_id),
    do: state |> close() |> ExtensionCommands.browse_documented()

  def click(state, "visit", row_id) when row_id > 0 do
    state
    |> change_shown(&ExtensionsDrawer.select_id(&1, row_id))
    |> activate(row_id)
  end

  def click(state, "act_menu", row_id) when row_id > 0,
    do: open_act_menu(state, row_id)

  def click(state, _unknown, _row_id), do: state

  @spec run_toolbar(EditorState.t(), :output | :retry) :: EditorState.t()
  defp run_toolbar(state, action) do
    # Admission checks the offer; moving to a different logical toolbar
    # target invalidates the old offer even when every visible row is retained.
    case {action, ExtensionsDrawer.toolbar_targets(shown(state))} do
      {:output, {name, _retry}} when name != nil ->
        ExtensionCommands.show_install_output(state, name)

      {:retry, {_output, name}} when name != nil ->
        ExtensionCommands.retry_install(state, name)

      _unavailable ->
        state
    end
  end

  @doc "Opens the Act Menu for the selected extension row or a specific row ID."
  @spec open_act_menu(EditorState.t(), :selected | pos_integer()) :: EditorState.t()
  def open_act_menu(%EditorState{} = state, target) do
    with :none <- FocusOwner.exclusive_modal(state),
         %ExtensionsDrawer{offer: offer} = drawer <- shown(state),
         %{
           id: row_id,
           name: name,
           group: group,
           install_stage: install_stage,
           title: title,
           actions: actions
         } <-
           resolve_act_entry(drawer, target) do
      vim_state = if state.interaction.editing_model == :cua, do: :cua, else: :normal

      bindings =
        Scope.single_key_bindings(:extensions, vim_state,
          keymap_server: state.interaction.keymap_server
        )

      hint = &EmptyFolder.key_hint(bindings, &1)

      output_row =
        if install_stage != nil,
          do: [
            {"This extension", "o", "Show output", hint.(:extensions_output), "", false,
             {:extensions_drawer, :show_output}}
          ],
          else: []

      retry_row =
        if group == :failed,
          do: [
            {"This extension", "r", "Retry install", hint.(:extensions_retry), "", false,
             {:extensions_drawer, :retry}}
          ],
          else: []

      update_row =
        if group == :installed and GroupedDrawer.has_action?(actions, "update_extension"),
          do: [
            {"This extension", "u", "Check for updates", hint.(:extensions_update), "", false,
             {:extensions_drawer, :check_updates}}
          ],
          else: []

      config_row = [
        {"This extension", "e", "Open config", hint.(:extensions_config), "", false,
         {:extensions_drawer, :open_config}}
      ]

      [lead | rest] = output_row ++ retry_row ++ update_row ++ config_row
      source = {:extensions_drawer, offer, row_id, name, group}
      menu = ActMenu.new(title, :neutral, nil, source, [lead], rest)

      ActMenuWorkflow.replace(state, menu)
    else
      _empty_or_header -> state
    end
  end

  @doc "Returns true when the Extensions drawer still shows the exact offered extension row."
  @spec act_source_current?(
          EditorState.t(),
          pos_integer(),
          pos_integer(),
          atom(),
          ExtensionsDrawer.group()
        ) :: boolean()
  def act_source_current?(%EditorState{} = state, offer, row_id, name, group) do
    case shown(state) do
      %ExtensionsDrawer{offer: ^offer} = drawer ->
        match?(%{name: ^name, group: ^group}, ExtensionsDrawer.entry_by_id(drawer, row_id))

      _closed_or_changed ->
        false
    end
  end

  @doc "Executes a chosen action from an Extensions drawer Act Menu."
  @spec run_act_menu_action(
          EditorState.t(),
          pos_integer(),
          pos_integer(),
          atom(),
          act_action()
        ) :: EditorState.t()
  def run_act_menu_action(%EditorState{} = state, _offer, row_id, _name, :show_output),
    do: open_output(state, row_id)

  def run_act_menu_action(%EditorState{} = state, _offer, row_id, _name, :retry),
    do: retry(state, row_id)

  def run_act_menu_action(%EditorState{} = state, _offer, _row_id, name, :check_updates) do
    state
    |> close()
    |> update(&TraditionalState.blur_drawer/1)
    |> ExtensionCommands.check_single_update(name)
  end

  def run_act_menu_action(%EditorState{} = state, _offer, _row_id, _name, :open_config),
    do: open_config(state)

  @spec resolve_act_entry(ExtensionsDrawer.t(), :selected | pos_integer()) ::
          ExtensionsDrawer.row_entry() | nil
  defp resolve_act_entry(drawer, :selected), do: ExtensionsDrawer.selected_entry(drawer)
  defp resolve_act_entry(drawer, row_id), do: ExtensionsDrawer.entry_by_id(drawer, row_id)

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
  def shown(%EditorState{} = state), do: SnapshotDrawer.shown(state, __MODULE__)

  @spec kept(EditorState.t()) :: ExtensionsDrawer.t() | nil
  def kept(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: TraditionalState.snapshot_drawer(shell, __MODULE__)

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
    do: update(state, &TraditionalState.update_snapshot_drawer(&1, __MODULE__, drawer))

  @spec next_offer() :: pos_integer()
  defp next_offer, do: GroupedDrawer.next_offer()

  @spec update(EditorState.t(), (TraditionalState.t() -> TraditionalState.t())) ::
          EditorState.t()
  defp update(state, fun), do: GroupedDrawer.update_traditional_state(state, fun)
end
