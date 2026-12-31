defmodule MingaEditor.Shell.Traditional.McpSetupDrawerWorkflow do
  @moduledoc """
  Opens, refreshes, and handles keys and clicks for the MCP Setup bottom drawer (`:mcp_setup`).

  Uses the ordinary snapshot drawer slot and the shared drawer stack.
  """

  alias MingaEditor.EffectScheduler
  alias MingaEditor.Effects.McpSetup, as: McpSetupEffect
  alias MingaEditor.Session.State, as: SessionWorkspace
  @behaviour MingaEditor.Shell.Traditional.SnapshotDrawer

  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.GroupedDrawer
  alias MingaEditor.Shell.Traditional.McpSetupDrawer
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.SnapshotDrawer
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState

  @impl true
  @spec input_handler() :: module()
  def input_handler, do: MingaEditor.Input.McpSetupDrawer

  @impl true
  @spec native_key_policy() :: MingaEditor.Input.SnapshotDrawer.KeyBinding.policy()
  def native_key_policy,
    do: {:visit, %{?c => "connect_harness", ?A => "connect_all", ?r => "refresh_mcp"}}

  @impl true
  @spec project(McpSetupDrawer.t(), boolean()) :: Minga.RenderModel.UI.StructuredList.t()
  def project(drawer, focused?), do: StructuredListBuilder.build_mcp_setup(drawer, focused?)

  @doc "Opens the MCP Setup drawer with keyboard focus and schedules an async harness inspection."
  @spec open(EditorState.t(), keyword()) :: EditorState.t()
  def open(%EditorState{} = state, opts \\ []) do
    project_dir =
      Keyword.get_lazy(opts, :project_dir, fn ->
        SessionWorkspace.project_root(state.workspace)
      end)

    executable = Keyword.get(opts, :executable)
    runner = Keyword.get(opts, :runner)
    inspect? = Keyword.get(opts, :inspect?, true)

    drawer =
      McpSetupDrawer.new(GroupedDrawer.next_offer(),
        loading?: inspect?,
        project_dir: project_dir,
        executable: executable,
        runner: runner
      )

    state = update(state, &TraditionalState.open_snapshot_drawer(&1, __MODULE__, drawer))

    if inspect? do
      schedule_inspect(state, drawer)
    else
      state
    end
  end

  @doc "Closes the MCP Setup drawer and restores the drawer beneath it."
  @spec close(EditorState.t()) :: EditorState.t()
  def close(%EditorState{} = state), do: SnapshotDrawer.close(state, __MODULE__)

  @doc "Whether the MCP Setup drawer is on screen and owns keyboard focus."
  @spec focused?(EditorState.t()) :: boolean()
  def focused?(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: shell |> TraditionalState.drawers() |> Drawers.focused?({:snapshot, __MODULE__})

  def focused?(%EditorState{}), do: false

  @doc "Returns the visible MCP Setup drawer when it is on top of the drawer stack."
  @spec shown(EditorState.t()) :: McpSetupDrawer.t() | nil
  def shown(%EditorState{} = state), do: SnapshotDrawer.shown(state, __MODULE__)

  @doc "Returns the MCP Setup drawer whether on screen or covered by another drawer."
  @spec kept(EditorState.t()) :: McpSetupDrawer.t() | nil
  def kept(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: TraditionalState.snapshot_drawer(shell, __MODULE__)

  def kept(%EditorState{}), do: nil

  @doc "Applies a completed `minga-mcp setup --json` inspect report onto an open MCP Setup drawer."
  @spec apply_inspect_report(EditorState.t(), map(), keyword()) :: EditorState.t()
  def apply_inspect_report(%EditorState{} = state, report, opts \\ []) when is_map(report) do
    case kept(state) do
      %McpSetupDrawer{} = drawer ->
        updated =
          McpSetupDrawer.apply_inspect_report(drawer, GroupedDrawer.next_offer(), report, opts)

        replace(state, updated)

      nil ->
        state
    end
  end

  @doc "Applies a completed `minga-mcp setup --apply --json` report onto an open MCP Setup drawer in place."
  @spec apply_setup_report(EditorState.t(), map()) :: EditorState.t()
  def apply_setup_report(%EditorState{} = state, report) when is_map(report) do
    case kept(state) do
      %McpSetupDrawer{} = drawer ->
        updated = McpSetupDrawer.apply_setup_report(drawer, GroupedDrawer.next_offer(), report)
        replace(state, updated)

      nil ->
        state
    end
  end

  @doc "Records a failed inspect or apply outcome onto an open MCP Setup drawer."
  @spec apply_error(EditorState.t(), String.t()) :: EditorState.t()
  def apply_error(%EditorState{} = state, message) when is_binary(message) do
    case kept(state) do
      %McpSetupDrawer{} = drawer ->
        updated = McpSetupDrawer.set_error(drawer, GroupedDrawer.next_offer(), message)
        replace(state, updated)

      nil ->
        state
    end
  end

  @doc "Moves selection one row up or down."
  @spec move(EditorState.t(), :next | :previous) :: EditorState.t()
  def move(%EditorState{} = state, direction),
    do: change_shown(state, &McpSetupDrawer.move(&1, direction))

  @doc "Switches the MCP Setup drawer filter (`:all`, `:detected`, `:connected`)."
  @spec set_filter(EditorState.t(), McpSetupDrawer.filter()) :: EditorState.t()
  def set_filter(%EditorState{} = state, filter),
    do: change_shown(state, &McpSetupDrawer.set_filter(&1, GroupedDrawer.next_offer(), filter))

  @doc "Cycles the MCP Setup drawer filter (`:all -> :detected -> :connected -> :all`)."
  @spec cycle_filter(EditorState.t()) :: EditorState.t()
  def cycle_filter(%EditorState{} = state),
    do: change_shown(state, &McpSetupDrawer.cycle_filter(&1, GroupedDrawer.next_offer()))

  @doc "Sets the MCP Setup drawer text filter query."
  @impl true
  @spec set_query(EditorState.t(), String.t(), :native | :keyboard) :: EditorState.t()
  def set_query(%EditorState{} = state, query, origin \\ :keyboard),
    do:
      change_shown(
        state,
        &McpSetupDrawer.set_query(&1, GroupedDrawer.next_offer(), query, origin)
      )

  @doc "Activates keyboard focus on the query filter input."
  @spec focus_query(EditorState.t()) :: EditorState.t()
  def focus_query(%EditorState{} = state),
    do: change_shown(state, &GroupedDrawer.set_query_active(&1, true))

  @doc "Finishes editing the query filter while keeping the current query text."
  @spec finish_filter(EditorState.t()) :: EditorState.t()
  def finish_filter(%EditorState{} = state),
    do: change_shown(state, &GroupedDrawer.set_query_active(&1, false))

  @doc "Clears the query filter and deactivates query editing."
  @spec clear_filter(EditorState.t()) :: EditorState.t()
  def clear_filter(%EditorState{} = state),
    do: change_shown(state, &McpSetupDrawer.clear_query(&1, GroupedDrawer.next_offer()))

  @doc "Schedules a fresh `minga-mcp setup --json` inspection for the open drawer."
  @spec refresh(EditorState.t()) :: EditorState.t()
  def refresh(%EditorState{} = state) do
    case shown(state) do
      %McpSetupDrawer{} = drawer ->
        loading = McpSetupDrawer.set_loading(drawer, GroupedDrawer.next_offer(), true)

        state
        |> replace(loading)
        |> schedule_inspect(loading)

      nil ->
        state
    end
  end

  @doc "Connects or reconnects the selected harness, or the row matching `row_id`."
  @spec connect_harness(EditorState.t(), non_neg_integer()) :: EditorState.t()
  def connect_harness(%EditorState{} = state, row_id \\ 0) do
    case {shown(state), target_entry(state, row_id)} do
      {%McpSetupDrawer{} = drawer, %{} = entry} ->
        schedule_apply(
          state,
          drawer,
          [entry.name],
          entry.scope,
          "#{entry.title} (#{entry.scope})"
        )

      _other ->
        state
    end
  end

  @doc "Connects all detected, unregistered, connectable harnesses in a single apply request."
  @spec connect_all(EditorState.t()) :: EditorState.t()
  def connect_all(%EditorState{} = state) do
    case shown(state) do
      %McpSetupDrawer{} = drawer ->
        case McpSetupDrawer.connectable_ids(drawer) do
          [] ->
            state

          ids ->
            label = "all detected tools (#{Enum.join(ids, ", ")})"
            schedule_apply(state, drawer, ids, nil, label)
        end

      nil ->
        state
    end
  end

  @doc "Activates the selected row (or `row_id` when given), or clears an empty filter."
  @spec activate(EditorState.t(), non_neg_integer()) :: EditorState.t()
  def activate(%EditorState{} = state, row_id \\ 0) do
    case shown(state) do
      %McpSetupDrawer{rows: [], query: q} when q != "" ->
        clear_filter(state)

      %McpSetupDrawer{rows: [], all_rows: [_ | _]} ->
        set_filter(state, :all)

      %McpSetupDrawer{} ->
        connect_harness(state, row_id)

      nil ->
        state
    end
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  @doc "Runs an admitted frontend action on the displayed MCP harness."
  @impl true
  @spec click(EditorState.t(), String.t(), non_neg_integer()) :: EditorState.t()
  def click(state, "close", 0), do: close(state)
  def click(state, "filter_all", 0), do: set_filter(state, :all)
  def click(state, "filter_detected", 0), do: set_filter(state, :detected)
  def click(state, "filter_connected", 0), do: set_filter(state, :connected)
  def click(state, "finish_filter", 0), do: finish_filter(state)
  def click(state, "clear_filter", 0), do: clear_filter(state)
  def click(state, "select_next", 0), do: move(state, :next)
  def click(state, "select_prev", 0), do: move(state, :previous)
  def click(state, "connect_all", 0), do: connect_all(state)
  def click(state, "refresh_mcp", 0), do: refresh(state)
  def click(state, "connect_harness", row_id), do: connect_harness(state, row_id)

  def click(state, "visit", row_id) when row_id > 0 do
    state
    |> change_shown(&McpSetupDrawer.select_id(&1, row_id))
    |> activate(row_id)
  end

  def click(state, _unknown, _row_id), do: state

  @spec schedule_inspect(EditorState.t(), McpSetupDrawer.t()) :: EditorState.t()
  defp schedule_inspect(%EditorState{effect_scheduler: nil} = state, drawer) do
    message = "Cannot inspect MCP harnesses: effect scheduler unavailable"
    updated = McpSetupDrawer.set_error(drawer, GroupedDrawer.next_offer(), message)

    state
    |> replace(updated)
    |> NoticeWorkflow.publish(message)
  end

  defp schedule_inspect(%EditorState{} = state, drawer) do
    request =
      McpSetupEffect.inspect_request(
        project_dir: drawer.project_dir,
        executable: drawer.executable,
        runner: drawer.runner
      )

    case EffectScheduler.schedule(state.effect_scheduler, request) do
      {:ok, _id, _disposition} ->
        state

      {:error, reason} ->
        message = "Cannot schedule MCP inspection: #{inspect(reason)}"
        updated = McpSetupDrawer.set_error(drawer, GroupedDrawer.next_offer(), message)

        state
        |> replace(updated)
        |> NoticeWorkflow.publish_failure(message)
    end
  catch
    :exit, reason ->
      message = "Cannot schedule MCP inspection: #{inspect(reason)}"
      updated = McpSetupDrawer.set_error(drawer, GroupedDrawer.next_offer(), message)

      state
      |> replace(updated)
      |> NoticeWorkflow.publish_failure(message)
  end

  @spec schedule_apply(
          EditorState.t(),
          McpSetupDrawer.t(),
          [String.t()],
          String.t() | nil,
          String.t()
        ) :: EditorState.t()
  defp schedule_apply(
         %EditorState{effect_scheduler: nil} = state,
         _drawer,
         _targets,
         _scope,
         _lbl
       ) do
    NoticeWorkflow.publish(state, "Cannot run MCP setup: effect scheduler unavailable")
  end

  defp schedule_apply(%EditorState{} = state, drawer, targets, scope, label) do
    request =
      McpSetupEffect.apply_request(targets,
        scope: scope,
        project_dir: drawer.project_dir,
        executable: drawer.executable,
        runner: drawer.runner,
        label: label
      )

    case EffectScheduler.schedule(state.effect_scheduler, request) do
      {:ok, _id, _disposition} ->
        busy = McpSetupDrawer.mark_busy(drawer, GroupedDrawer.next_offer(), targets)

        state
        |> replace(busy)
        |> NoticeWorkflow.publish("Connecting #{label}...")

      {:error, reason} ->
        NoticeWorkflow.publish_failure(state, "Cannot schedule MCP setup: #{inspect(reason)}")
    end
  catch
    :exit, reason ->
      NoticeWorkflow.publish_failure(state, "Cannot schedule MCP setup: #{inspect(reason)}")
  end

  @spec target_entry(EditorState.t(), non_neg_integer()) :: McpSetupDrawer.row_entry() | nil
  defp target_entry(state, 0) do
    case shown(state) do
      %McpSetupDrawer{} = drawer -> McpSetupDrawer.selected_entry(drawer)
      nil -> nil
    end
  end

  defp target_entry(state, row_id) when row_id > 0 do
    case shown(state) do
      %McpSetupDrawer{} = drawer -> McpSetupDrawer.entry_by_id(drawer, row_id)
      nil -> nil
    end
  end

  @spec change_shown(EditorState.t(), (McpSetupDrawer.t() -> McpSetupDrawer.t())) ::
          EditorState.t()
  defp change_shown(state, fun) do
    case shown(state) do
      nil -> state
      drawer -> replace(state, fun.(drawer))
    end
  end

  @spec replace(EditorState.t(), McpSetupDrawer.t()) :: EditorState.t()
  defp replace(state, drawer),
    do: update(state, &TraditionalState.update_snapshot_drawer(&1, __MODULE__, drawer))

  @spec update(EditorState.t(), (TraditionalState.t() -> TraditionalState.t())) ::
          EditorState.t()
  defp update(state, fun), do: GroupedDrawer.update_traditional_state(state, fun)
end
