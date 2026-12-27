defmodule MingaEditor.Shell.Traditional.ToolsDrawerWorkflow do
  @moduledoc """
  Opens, updates, and handles keys and clicks for the Tools bottom drawer (`SPC c l I`, `:tool_manage`, and bare `:ToolInstall` / `:ToolUpdate` / `:ToolUninstall`).

  Rendered over the existing generic `gui_structured_list` (`0xBB`) primitive using `surface_id: :install_output` without `FLAG_CONTIGUOUS_IDS`, so opening a tool's install output pushes `:install_output` on top of `:tools` in `Drawers` and closing Install Output with `q` or `Escape` uncovers Tools automatically.
  """

  alias Minga.Tool.Manager, as: ToolManager
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.GroupedDrawer
  alias MingaEditor.Shell.Traditional.InstallOutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.ToolsDrawer
  alias MingaEditor.State, as: EditorState

  @doc "Opens the Tools drawer with keyboard focus and starts an async update check."
  @spec open(EditorState.t(), ToolsDrawer.filter(), keyword()) :: EditorState.t()
  def open(%EditorState{} = state, initial_filter \\ :all, opts \\ []) do
    if Keyword.get(opts, :check_updates?, true) do
      safe_check_updates()
    end

    statuses = Keyword.get_lazy(opts, :statuses, &safe_tool_status_list/0)
    drawer = ToolsDrawer.new(next_offer(), statuses, initial_filter)
    update(state, &TraditionalState.open_tools_drawer(&1, drawer))
  end

  @doc "Closes the Tools drawer and restores the drawer beneath it."
  @spec close(EditorState.t()) :: EditorState.t()
  def close(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = state) do
    offer = OutputDrawerWorkflow.offer_on_uncover(shell, :tools)
    update(state, &TraditionalState.close_tools_drawer(&1, offer))
  end

  def close(%EditorState{} = state), do: state

  @doc "Whether the Tools drawer is on screen and owns keyboard focus."
  @spec focused?(EditorState.t()) :: boolean()
  def focused?(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: shell |> TraditionalState.drawers() |> Drawers.focused?(:tools)

  def focused?(%EditorState{}), do: false

  @doc "Refreshes an open or covered Tools drawer after tool install or update state changes."
  @spec tools_changed(EditorState.t(), [map()] | nil) :: EditorState.t()
  def tools_changed(%EditorState{} = state, statuses \\ nil) do
    case kept(state) do
      %ToolsDrawer{} = drawer ->
        entries = if is_list(statuses), do: statuses, else: safe_tool_status_list()
        refreshed = ToolsDrawer.refresh(drawer, next_offer(), entries)
        replace(state, refreshed)

      nil ->
        state
    end
  end

  @doc "Moves selection one row up or down."
  @spec move(EditorState.t(), :next | :previous) :: EditorState.t()
  def move(%EditorState{} = state, direction),
    do: change_shown(state, &ToolsDrawer.move(&1, direction))

  @doc "Switches the Tools drawer filter (`:all`, `:installing`, `:updates`, `:installed`)."
  @spec set_filter(EditorState.t(), ToolsDrawer.filter()) :: EditorState.t()
  def set_filter(%EditorState{} = state, filter),
    do: change_shown(state, &ToolsDrawer.set_filter(&1, next_offer(), filter))

  @doc "Cycles the Tools drawer filter (`:all -> :installing -> :updates -> :installed -> :all`)."
  @spec cycle_filter(EditorState.t()) :: EditorState.t()
  def cycle_filter(%EditorState{} = state),
    do: change_shown(state, &ToolsDrawer.cycle_filter(&1, next_offer()))

  @doc "Sets the Tools drawer text filter query."
  @spec set_query(EditorState.t(), String.t(), pos_integer() | nil) :: EditorState.t()
  def set_query(%EditorState{} = state, query, source_offer \\ nil),
    do: change_shown(state, &ToolsDrawer.set_query(&1, next_offer(), query, source_offer))

  @doc "Activates keyboard focus on the query filter input."
  @spec focus_query(EditorState.t()) :: EditorState.t()
  def focus_query(%EditorState{} = state),
    do: change_shown(state, &ToolsDrawer.set_query_active(&1, next_offer(), true))

  @doc "Finishes editing the query filter while keeping the current query text."
  @spec finish_filter(EditorState.t()) :: EditorState.t()
  def finish_filter(%EditorState{} = state),
    do: change_shown(state, &ToolsDrawer.set_query_active(&1, next_offer(), false))

  @doc "Clears the query filter and deactivates query editing."
  @spec clear_filter(EditorState.t()) :: EditorState.t()
  def clear_filter(%EditorState{} = state),
    do: change_shown(state, &ToolsDrawer.clear_query(&1, next_offer()))

  @doc "Starts an async update check for all installed tools."
  @spec check_updates(EditorState.t()) :: EditorState.t()
  def check_updates(%EditorState{} = state) do
    case safe_check_updates() do
      :ok ->
        NoticeWorkflow.publish(state, "Checking for tool updates...")

      :not_running ->
        NoticeWorkflow.publish(state, "Tool manager is not running")
    end
  end

  @doc "Installs the selected tool, or the row matching `row_id`."
  @spec install_tool(EditorState.t(), non_neg_integer()) :: EditorState.t()
  def install_tool(%EditorState{} = state, row_id \\ 0) do
    case target_entry(state, row_id) do
      %{name: name} -> run_install(state, name, "Installing #{name}...")
      nil -> state
    end
  end

  @doc "Retries installing the selected failed tool, or the row matching `row_id`."
  @spec retry_tool(EditorState.t(), non_neg_integer()) :: EditorState.t()
  def retry_tool(%EditorState{} = state, row_id \\ 0) do
    case target_entry(state, row_id) do
      %{name: name, group: :failed} -> run_install(state, name, "Retrying #{name}...")
      %{name: name} -> NoticeWorkflow.publish(state, "#{name} is not waiting for a retry")
      nil -> state
    end
  end

  @doc "Updates the selected tool, or the row matching `row_id`."
  @spec update_tool(EditorState.t(), non_neg_integer()) :: EditorState.t()
  def update_tool(%EditorState{} = state, row_id \\ 0) do
    case target_entry(state, row_id) do
      %{name: name} -> run_update(state, name)
      nil -> state
    end
  end

  @doc "Uninstalls the selected tool, or the row matching `row_id`, only when that row offers Uninstall."
  @spec uninstall_tool(EditorState.t(), non_neg_integer()) :: EditorState.t()
  def uninstall_tool(%EditorState{} = state, row_id \\ 0) do
    case target_entry(state, row_id) do
      %{name: name, actions: actions} -> maybe_uninstall(state, name, actions)
      nil -> state
    end
  end

  @doc "Opens install output for the selected tool, or for `row_id` when given."
  @spec show_output(EditorState.t(), non_neg_integer()) :: EditorState.t()
  def show_output(%EditorState{} = state, row_id \\ 0) do
    case target_entry(state, row_id) do
      %{name: name} -> InstallOutputDrawerWorkflow.open_tool(state, name)
      nil -> state
    end
  end

  @doc "Activates the selected row (or `row_id` when given) with its primary action."
  @spec activate(EditorState.t(), non_neg_integer()) :: EditorState.t()
  def activate(%EditorState{} = state, row_id \\ 0) do
    case shown(state) do
      %ToolsDrawer{rows: [], query: q} when q != "" ->
        clear_filter(state)

      %ToolsDrawer{rows: []} ->
        set_filter(state, :all)

      %ToolsDrawer{} ->
        activate_entry(state, target_entry(state, row_id))

      nil ->
        state
    end
  end

  @doc "Applies a frontend `surface_action` addressed to the Tools drawer."
  @spec click(EditorState.t(), non_neg_integer(), String.t(), non_neg_integer()) ::
          EditorState.t()
  def click(%EditorState{} = state, offer, action_id, row_id) do
    case shown(state) do
      %ToolsDrawer{} = drawer -> dispatch_if_allowed(state, drawer, offer, action_id, row_id)
      nil -> state
    end
  end

  @doc "Applies a frontend `surface_action_payload` addressed to the Tools drawer."
  @spec payload(
          EditorState.t(),
          non_neg_integer(),
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          String.t()
        ) :: EditorState.t()
  def payload(%EditorState{} = state, offer, "set_query", 0, 0, query) do
    case shown(state) do
      %ToolsDrawer{} = drawer ->
        if filter_offer_matches?(drawer, offer), do: set_query(state, query, offer), else: state

      nil ->
        state
    end
  end

  def payload(%EditorState{} = state, _offer, _action_id, _row_id, _aux_id, _payload), do: state

  @doc "Returns the visible Tools drawer when it is on top of the drawer stack."
  @spec shown(EditorState.t()) :: ToolsDrawer.t() | nil
  def shown(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: TraditionalState.tools_drawer(shell)

  def shown(%EditorState{}), do: nil

  @doc "Returns the Tools drawer whether on screen or covered by Install Output."
  @spec kept(EditorState.t()) :: ToolsDrawer.t() | nil
  def kept(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: shell.tools_drawer

  def kept(%EditorState{}), do: nil

  # ── Private helpers ─────────────────────────────────────────────────────────

  @spec dispatch_if_allowed(
          EditorState.t(),
          ToolsDrawer.t(),
          non_neg_integer(),
          String.t(),
          non_neg_integer()
        ) :: EditorState.t()
  defp dispatch_if_allowed(state, drawer, offer, action_id, 0)
       when action_id in ["finish_filter", "clear_filter"] do
    if filter_offer_matches?(drawer, offer), do: dispatch_click(state, action_id, 0), else: state
  end

  defp dispatch_if_allowed(state, %ToolsDrawer{offer: offer}, offer, action_id, row_id),
    do: dispatch_click(state, action_id, row_id)

  defp dispatch_if_allowed(state, _drawer, _offer, _action_id, _row_id), do: state

  @spec filter_offer_matches?(ToolsDrawer.t(), non_neg_integer()) :: boolean()
  defp filter_offer_matches?(%ToolsDrawer{} = drawer, offer) do
    offer > 0 and
      (offer == drawer.offer or
         (is_integer(drawer.filter_offer) and offer == drawer.filter_offer))
  end

  @spec maybe_uninstall(EditorState.t(), atom(), [{String.t(), String.t()}]) :: EditorState.t()
  defp maybe_uninstall(state, name, actions) do
    if Enum.any?(actions, fn {_label, action_id} -> action_id == "uninstall_tool" end) do
      run_uninstall(state, name)
    else
      state
    end
  end

  @spec dispatch_click(EditorState.t(), String.t(), non_neg_integer()) :: EditorState.t()
  defp dispatch_click(state, "close", 0), do: close(state)
  defp dispatch_click(state, "filter_all", 0), do: set_filter(state, :all)
  defp dispatch_click(state, "filter_installing", 0), do: set_filter(state, :installing)
  defp dispatch_click(state, "filter_updates", 0), do: set_filter(state, :updates)
  defp dispatch_click(state, "filter_installed", 0), do: set_filter(state, :installed)
  defp dispatch_click(state, "finish_filter", 0), do: finish_filter(state)
  defp dispatch_click(state, "clear_filter", 0), do: clear_filter(state)
  defp dispatch_click(state, "check_updates", 0), do: check_updates(state)
  defp dispatch_click(state, "install_tool", row_id), do: install_tool(state, row_id)
  defp dispatch_click(state, "update_tool", row_id), do: update_tool(state, row_id)
  defp dispatch_click(state, "uninstall_tool", row_id), do: uninstall_tool(state, row_id)
  defp dispatch_click(state, "retry_tool", row_id), do: retry_tool(state, row_id)
  defp dispatch_click(state, "show_output", row_id), do: show_output(state, row_id)

  defp dispatch_click(state, "visit", row_id) when row_id > 0 do
    state
    |> change_shown(&ToolsDrawer.select_id(&1, row_id))
    |> activate(row_id)
  end

  defp dispatch_click(state, _unknown, _row_id), do: state

  @spec activate_entry(EditorState.t(), ToolsDrawer.row_entry() | nil) :: EditorState.t()
  defp activate_entry(state, %{name: name, group: :available}),
    do: run_install(state, name, "Installing #{name}...")

  defp activate_entry(state, %{name: name, group: :update_available}),
    do: run_update(state, name)

  defp activate_entry(state, %{name: name, group: :failed}),
    do: run_install(state, name, "Retrying #{name}...")

  defp activate_entry(state, %{name: name, group: :installing}),
    do: InstallOutputDrawerWorkflow.open_tool(state, name)

  defp activate_entry(state, %{name: name, meta: meta, languages: languages}),
    do: NoticeWorkflow.publish(state, "#{name} #{meta} · #{languages}")

  defp activate_entry(state, nil), do: state

  @spec run_install(EditorState.t(), atom(), String.t()) :: EditorState.t()
  defp run_install(state, name, notice) do
    case ToolManager.install(name) do
      :ok ->
        state
        |> NoticeWorkflow.publish(notice)
        |> tools_changed()

      {:error, reason} ->
        NoticeWorkflow.publish_failure(state, "Cannot install #{name}: #{reason}")
    end
  end

  @spec run_update(EditorState.t(), atom()) :: EditorState.t()
  defp run_update(state, name) do
    case ToolManager.update(name) do
      :ok ->
        state
        |> NoticeWorkflow.publish("Updating #{name}...")
        |> tools_changed()

      {:error, reason} ->
        NoticeWorkflow.publish_failure(state, "Cannot update #{name}: #{reason}")
    end
  end

  @spec run_uninstall(EditorState.t(), atom()) :: EditorState.t()
  defp run_uninstall(state, name) do
    case ToolManager.uninstall(name) do
      :ok ->
        state
        |> NoticeWorkflow.publish("Uninstalled #{name}")
        |> tools_changed()

      {:error, reason} ->
        NoticeWorkflow.publish_failure(state, "Cannot uninstall #{name}: #{reason}")
    end
  end

  @spec target_entry(EditorState.t(), non_neg_integer()) :: ToolsDrawer.row_entry() | nil
  defp target_entry(state, 0) do
    case shown(state) do
      %ToolsDrawer{} = drawer -> ToolsDrawer.selected_entry(drawer)
      nil -> nil
    end
  end

  defp target_entry(state, row_id) when row_id > 0 do
    case shown(state) do
      %ToolsDrawer{} = drawer -> ToolsDrawer.entry_by_id(drawer, row_id)
      nil -> nil
    end
  end

  @spec safe_tool_status_list() :: [map()]
  defp safe_tool_status_list do
    ToolManager.tool_status_list()
  catch
    :exit, _not_running -> []
  end

  @spec safe_check_updates() :: :ok | :not_running
  defp safe_check_updates do
    ToolManager.check_updates()
  catch
    :exit, _not_running -> :not_running
  end

  @spec change_shown(EditorState.t(), (ToolsDrawer.t() -> ToolsDrawer.t())) :: EditorState.t()
  defp change_shown(state, fun) do
    case shown(state) do
      nil -> state
      drawer -> replace(state, fun.(drawer))
    end
  end

  @spec replace(EditorState.t(), ToolsDrawer.t()) :: EditorState.t()
  defp replace(state, drawer),
    do: update(state, &TraditionalState.update_tools_drawer(&1, drawer))

  @spec next_offer() :: pos_integer()
  defp next_offer, do: GroupedDrawer.next_offer()

  @spec update(EditorState.t(), (TraditionalState.t() -> TraditionalState.t())) ::
          EditorState.t()
  defp update(state, fun), do: GroupedDrawer.update_traditional_state(state, fun)
end
