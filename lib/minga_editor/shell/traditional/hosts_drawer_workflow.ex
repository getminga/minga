defmodule MingaEditor.Shell.Traditional.HostsDrawerWorkflow do
  @moduledoc """
  Opens, refreshes, and handles keys and clicks for the Hosts bottom drawer (`:hosts`).

  Rendered over the existing generic `gui_structured_list` (`0xBB`) primitive using `surface_id: :install_output` without `FLAG_CONTIGUOUS_IDS`, and driven via `surface_action` (`0x89`) and `surface_action_payload` (`0x8A`).
  """

  alias Minga.Clipboard
  alias Minga.Distribution.ConnectionManager
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.Commands.RemoteMessages
  alias MingaEditor.Effects.RemoteStatusCheck
  alias MingaEditor.Effects.RemoteUpgrade
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.GroupedDrawer
  alias MingaEditor.Shell.Traditional.HostsDrawer
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState

  @doc "Opens Hosts without connecting. Inventory arrives asynchronously."
  @spec open(EditorState.t(), keyword()) :: EditorState.t()
  def open(%EditorState{} = state, opts \\ []) do
    drawer =
      HostsDrawer.snapshot(
        GroupedDrawer.next_offer(),
        Keyword.get(opts, :nodes, []),
        state.feedback,
        opts
      )

    state = update(state, &TraditionalState.open_hosts_drawer(&1, drawer))
    if Keyword.has_key?(opts, :nodes), do: state, else: refresh(state)
  end

  @doc "Closes the Hosts drawer and restores the drawer beneath it."
  @spec close(EditorState.t()) :: EditorState.t()
  def close(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = state) do
    offer = OutputDrawerWorkflow.offer_on_uncover(shell, :hosts)
    update(state, &TraditionalState.close_hosts_drawer(&1, offer))
  end

  def close(%EditorState{} = state), do: state

  @doc "Whether the Hosts drawer is on screen and owns keyboard focus."
  @spec focused?(EditorState.t()) :: boolean()
  def focused?(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: shell |> TraditionalState.drawers() |> Drawers.focused?(:hosts)

  def focused?(%EditorState{}), do: false

  @doc "Returns the visible Hosts drawer when it is on top of the drawer stack."
  @spec shown(EditorState.t()) :: HostsDrawer.t() | nil
  def shown(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: TraditionalState.hosts_drawer(shell)

  def shown(%EditorState{}), do: nil

  @doc "Returns the Hosts drawer whether on screen or covered by another drawer."
  @spec kept(EditorState.t()) :: HostsDrawer.t() | nil
  def kept(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: shell.hosts_drawer

  def kept(%EditorState{}), do: nil

  @doc "Reads the registry again, invalidating outstanding offers."
  @spec refresh(EditorState.t()) :: EditorState.t()
  def refresh(state) do
    case shown(state) do
      nil ->
        state

      %HostsDrawer{lookup: request} when is_integer(request) ->
        state

      drawer ->
        request_inventory(state, drawer)
    end
  end

  defp request_inventory(state, drawer) do
    case GenServer.whereis(state.remote.manager) do
      nil ->
        fail(state, HostsDrawer.error_message(:unavailable))

      manager ->
        offer = GroupedDrawer.next_offer()
        state = MingaEditor.Remote.Operation.watch_manager(state, manager)
        ConnectionManager.lookup({:drawer, offer}, manager)
        replace(state, HostsDrawer.retain(drawer, offer, nil))
    end
  end

  @doc "Reprojects the latest inventory when upgrade state changes, without I/O."
  @spec refresh_if_shown(EditorState.t(), keyword()) :: EditorState.t()
  def refresh_if_shown(state, opts \\ []) do
    case kept(state) do
      %HostsDrawer{lookup: nil, error: nil} = drawer ->
        rows = Keyword.get(opts, :nodes, drawer.sources)

        replace(
          state,
          HostsDrawer.refresh(drawer, GroupedDrawer.next_offer(), rows, state.feedback)
        )

      _ ->
        state
    end
  end

  @spec receive_result(EditorState.t(), term(), term()) :: EditorState.t()
  def receive_result(state, tag, result) do
    case kept(state) do
      %HostsDrawer{} = drawer
      when (is_integer(drawer.lookup) and tag == {:drawer, drawer.lookup}) or
             (tag == :changed and is_nil(drawer.lookup) and is_nil(drawer.error)) ->
        apply_inventory(state, drawer, tag, result)

      _ ->
        state
    end
  end

  @inventory_failure "remote-hosts:inventory"

  defp apply_inventory(state, drawer, tag, {:ok, rows}) do
    updated = HostsDrawer.refresh(drawer, GroupedDrawer.next_offer(), rows, state.feedback)
    # node_connected can admit the probe while the drawer still shows Connecting.
    probes =
      for %{name: name} = row <- rows,
          match?({_, ^row}, state.remote.effects[{:remote_status_check, name}]),
          into: updated.probes,
          do: {row, :pending}

    state =
      state
      |> NoticeWorkflow.retire_failure(@inventory_failure)
      |> replace(%{updated | probes: probes})

    if tag == :changed or drawer.conversation != nil do
      state
    else
      schedule_status_checks(state, rows)
    end
  end

  defp apply_inventory(state, _, _, {:error, reason}),
    do: fail(state, HostsDrawer.error_message(reason))

  @spec fail(EditorState.t(), String.t()) :: EditorState.t()
  def fail(state, message) do
    case kept(state) do
      nil ->
        state

      drawer ->
        retained = HostsDrawer.retain(drawer, GroupedDrawer.next_offer(), message)
        state = replace(state, %{retained | probes: %{}})
        report_inventory_failure(state, retained)
    end
  end

  # Empty drawers already show the recovery instructions in the empty-state body.
  defp report_inventory_failure(state, %{all_rows: []}), do: state

  defp report_inventory_failure(state, drawer),
    do:
      NoticeWorkflow.publish_failure(state, "Cannot refresh remote hosts: " <> drawer.error, [],
        id: @inventory_failure
      )

  @doc "Projects a health check only into a drawer still showing its exact endpoint."
  @spec probe(EditorState.t(), ConnectionManager.destination(), :pending | :ready | :unavailable) ::
          EditorState.t()
  def probe(state, destination, phase) do
    drawer = kept(state)

    if drawer && is_nil(drawer.error) && destination in drawer.sources do
      probes =
        if phase == :ready,
          do: Map.delete(drawer.probes, destination),
          else: Map.put(drawer.probes, destination, phase)

      replace(state, %{drawer | probes: probes, offer: GroupedDrawer.next_offer()})
    else
      state
    end
  end

  @doc "Moves selection one row up or down."
  @spec move(EditorState.t(), :next | :previous) :: EditorState.t()
  def move(%EditorState{} = state, direction),
    do: change_shown(state, &HostsDrawer.move(&1, direction))

  @doc "Switches the Hosts drawer filter (`:all`, `:upgrade_required`, `:connected`)."
  @spec set_filter(EditorState.t(), HostsDrawer.filter()) :: EditorState.t()
  def set_filter(%EditorState{} = state, filter),
    do: change_shown(state, &HostsDrawer.set_filter(&1, GroupedDrawer.next_offer(), filter))

  @doc "Cycles the Hosts drawer filter (`:all -> :upgrade_required -> :connected -> :all`)."
  @spec cycle_filter(EditorState.t()) :: EditorState.t()
  def cycle_filter(%EditorState{} = state),
    do: change_shown(state, &HostsDrawer.cycle_filter(&1, GroupedDrawer.next_offer()))

  @doc "Sets the Hosts drawer text filter query."
  @spec set_query(EditorState.t(), String.t(), pos_integer() | nil) :: EditorState.t()
  def set_query(%EditorState{} = state, query, source_offer \\ nil),
    do:
      change_shown(
        state,
        &HostsDrawer.set_query(&1, GroupedDrawer.next_offer(), query, source_offer)
      )

  @doc "Activates keyboard focus on the query filter input."
  @spec focus_query(EditorState.t()) :: EditorState.t()
  def focus_query(%EditorState{} = state),
    do: change_shown(state, &HostsDrawer.set_query_active(&1, GroupedDrawer.next_offer(), true))

  @doc "Finishes editing the query filter while keeping the current query text."
  @spec finish_filter(EditorState.t()) :: EditorState.t()
  def finish_filter(%EditorState{} = state),
    do: change_shown(state, &HostsDrawer.set_query_active(&1, GroupedDrawer.next_offer(), false))

  @doc "Clears the query filter and deactivates query editing."
  @spec clear_filter(EditorState.t()) :: EditorState.t()
  def clear_filter(%EditorState{} = state),
    do: change_shown(state, &HostsDrawer.clear_query(&1, GroupedDrawer.next_offer()))

  @doc "Triggers a tarball upgrade for the selected host, or copies the package-manager upgrade command when package-managed."
  @spec upgrade_host(EditorState.t(), non_neg_integer(), keyword()) :: EditorState.t()
  def upgrade_host(%EditorState{} = state, row_id \\ 0, opts \\ []) do
    case host_entry(state, row_id) do
      %{group: :available} ->
        state

      %{upgrade_command: command} when is_binary(command) ->
        copy_upgrade_cmd(state, row_id)

      %{status: :upgrading, name: name} ->
        NoticeWorkflow.publish(state, "Upgrade already in progress for #{name}")

      %{name: name, connected?: true, package_managed?: false, destination: row} ->
        RemoteUpgrade.schedule(
          state,
          name,
          if(row, do: Keyword.put(opts, :destination, row), else: opts)
        )

      _ ->
        state
    end
  end

  @doc "Copies the terminal upgrade command for the selected host to the clipboard."
  @spec copy_upgrade_cmd(EditorState.t(), non_neg_integer()) :: EditorState.t()
  def copy_upgrade_cmd(%EditorState{} = state, row_id \\ 0) do
    case host_entry(state, row_id) do
      %{name: name, upgrade_command: cmd} when is_binary(cmd) and cmd != "" ->
        Clipboard.write_async(cmd, state.interaction.clipboard_server)
        NoticeWorkflow.publish(state, "Copied upgrade command for #{name}: #{cmd}")

      _other ->
        state
    end
  end

  @doc "Closes the drawer and opens `[host] *Messages*` for the selected connected host."
  @spec open_messages(EditorState.t(), non_neg_integer()) :: EditorState.t()
  def open_messages(%EditorState{} = state, row_id \\ 0) do
    case host_entry(state, row_id) do
      %{connected?: true, name: name, node: peer, destination: row} ->
        state
        |> close()
        |> RemoteMessages.open_on_node(name, peer, destination: row)

      _ ->
        state
    end
  end

  @doc "Closes the drawer and starts a remote agent session on the selected connected host."
  @spec start_agent(EditorState.t(), non_neg_integer()) :: EditorState.t()
  def start_agent(%EditorState{} = state, row_id \\ 0) do
    case host_entry(state, row_id) do
      %{connected?: true, name: name, destination: %{status: :connected} = row} ->
        state
        |> close()
        |> AgentSession.start_remote_session(name, row)

      %{name: name} ->
        NoticeWorkflow.publish(state, "Upgrade #{name} before starting a remote agent session")

      nil ->
        state
    end
  end

  @doc "Runs the selected row's first offered action, or the action shown for an empty list."
  @spec activate(EditorState.t()) :: EditorState.t()
  def activate(%EditorState{} = state) do
    case shown(state) do
      %HostsDrawer{rows: [], query: q} when q != "" ->
        clear_filter(state)

      %HostsDrawer{rows: [], all_rows: [_ | _]} ->
        set_filter(state, :all)

      %HostsDrawer{rows: []} ->
        refresh(state)

      %HostsDrawer{} = drawer ->
        activate_entry(state, HostsDrawer.selected_entry(drawer))

      nil ->
        state
    end
  end

  @doc "Applies a frontend `surface_action` addressed to the Hosts drawer."
  @spec click(EditorState.t(), non_neg_integer(), String.t(), non_neg_integer()) ::
          EditorState.t()
  def click(%EditorState{} = state, offer, action_id, row_id) do
    case shown(state) do
      %HostsDrawer{} = drawer -> dispatch_if_allowed(state, drawer, offer, action_id, row_id)
      nil -> state
    end
  end

  @doc "Applies a frontend `surface_action_payload` addressed to the Hosts drawer."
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
      %HostsDrawer{} = drawer ->
        if GroupedDrawer.filter_offer_matches?(drawer, offer),
          do: set_query(state, query, offer),
          else: state

      nil ->
        state
    end
  end

  def payload(%EditorState{} = state, _offer, _action_id, _row_id, _aux_id, _payload), do: state

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec activate_entry(EditorState.t(), HostsDrawer.row_entry() | nil) :: EditorState.t()
  defp activate_entry(state, %{actions: [{_, id} | _]} = row) do
    if HostsDrawer.connection_key(id),
      do: connection_action(state, row, id),
      else: dispatch_click(state, id, row.id)
  end

  defp activate_entry(state, _), do: state

  @spec dispatch_if_allowed(
          EditorState.t(),
          HostsDrawer.t(),
          non_neg_integer(),
          String.t(),
          non_neg_integer()
        ) :: EditorState.t()
  defp dispatch_if_allowed(state, drawer, offer, action_id, 0)
       when action_id in ["finish_filter", "clear_filter"] do
    if GroupedDrawer.filter_offer_matches?(drawer, offer),
      do: dispatch_click(state, action_id, 0),
      else: state
  end

  defp dispatch_if_allowed(state, drawer, offer, "withdraw:" <> receipt, row_id)
       when row_id > 0 and offer > 0 do
    if destination = HostsDrawer.withdrawal(drawer, offer, row_id, receipt),
      do: ConnectionManager.disconnect(destination, state.remote.manager)

    state
  end

  defp dispatch_if_allowed(state, %HostsDrawer{offer: offer} = drawer, offer, "visit", row_id)
       when row_id > 0 do
    case HostsDrawer.select_id(drawer, row_id) do
      nil ->
        state

      selected ->
        focus(state, HostsDrawer.set_query_active(selected, GroupedDrawer.next_offer(), false))
    end
  end

  defp dispatch_if_allowed(
         state,
         %HostsDrawer{
           offer: offer,
           all_rows: [_ | _],
           filter: :all,
           query: "",
           query_active?: false
         } = drawer,
         offer,
         "focus_query",
         0
       ),
       do: focus(state, HostsDrawer.set_query_active(drawer, GroupedDrawer.next_offer(), true))

  defp dispatch_if_allowed(state, %HostsDrawer{offer: offer}, offer, action_id, row_id),
    do: dispatch_click(state, action_id, row_id)

  defp dispatch_if_allowed(state, _drawer, _offer, _action_id, _row_id), do: state

  @spec dispatch_click(EditorState.t(), String.t(), non_neg_integer()) :: EditorState.t()
  defp dispatch_click(state, "close", 0), do: close(state)
  defp dispatch_click(state, "filter_all", 0), do: set_filter(state, :all)

  defp dispatch_click(state, "filter_upgrade_required", 0),
    do: set_filter(state, :upgrade_required)

  defp dispatch_click(state, "filter_connected", 0), do: set_filter(state, :connected)
  defp dispatch_click(state, "finish_filter", 0), do: finish_filter(state)
  defp dispatch_click(state, "clear_filter", 0), do: clear_filter(state)
  defp dispatch_click(state, "refresh_hosts", 0), do: refresh(state)

  defp dispatch_click(state, id, row_id)
       when id in [
              "connect_host",
              "connect_session",
              "retry_host"
            ] and row_id > 0 do
    case target_entry(state, row_id) do
      nil ->
        state

      row ->
        if GroupedDrawer.has_action?(row.actions, id),
          do: connection_action(state, row, id),
          else: state
    end
  end

  defp dispatch_click(state, "upgrade_host", row_id), do: upgrade_host(state, row_id)
  defp dispatch_click(state, "copy_upgrade_cmd", row_id), do: copy_upgrade_cmd(state, row_id)
  defp dispatch_click(state, "open_messages", row_id), do: open_messages(state, row_id)
  defp dispatch_click(state, "start_agent", row_id), do: start_agent(state, row_id)

  defp dispatch_click(state, _unknown, _row_id), do: state

  @spec focus(EditorState.t(), HostsDrawer.t()) :: EditorState.t()
  defp focus(state, drawer) do
    update(state, fn shell ->
      shell |> TraditionalState.focus_drawer() |> TraditionalState.update_hosts_drawer(drawer)
    end)
  end

  @spec connection_key(EditorState.t(), non_neg_integer()) :: EditorState.t()
  def connection_key(state, key) do
    case target_entry(state, 0) do
      nil when key == ?r ->
        refresh(state)

      nil ->
        state

      row ->
        run_key(state, row, key)
    end
  end

  defp run_key(state, row, key) do
    case Enum.find(row.actions, fn {_, id} -> HostsDrawer.connection_key(id) == key end) do
      {_, id} -> connection_action(state, row, id)
      nil -> state
    end
  end

  defp connection_action(state, row, id) when id in ["cancel_host", "disconnect_host"] do
    ConnectionManager.disconnect(row.destination, state.remote.manager)
    state
  end

  defp connection_action(state, row, _id), do: connect(state, row)

  defp connect(state, row) do
    case shown(state).conversation do
      nil ->
        ConnectionManager.connect(row.destination, {:host, row.name}, state.remote.manager)
        state

      remote ->
        state |> close() |> MingaEditor.Commands.RemoteHosts.choose(remote, row.destination)
    end
  end

  @spec schedule_status_checks(EditorState.t(), [ConnectionManager.destination()]) ::
          EditorState.t()
  defp schedule_status_checks(state, nodes) do
    Enum.reduce(nodes, state, fn
      %{status: :connected} = row, acc ->
        RemoteStatusCheck.schedule_destination(acc, row)

      _other, acc ->
        acc
    end)
  end

  defp host_entry(state, row_id) do
    case shown(state) do
      %HostsDrawer{conversation: nil, lookup: nil, error: nil} -> target_entry(state, row_id)
      _ -> nil
    end
  end

  @spec target_entry(EditorState.t(), non_neg_integer()) :: HostsDrawer.row_entry() | nil
  defp target_entry(state, 0) do
    case shown(state) do
      %HostsDrawer{} = drawer -> HostsDrawer.selected_entry(drawer)
      nil -> nil
    end
  end

  defp target_entry(state, row_id) when row_id > 0 do
    case shown(state) do
      %HostsDrawer{} = drawer -> HostsDrawer.entry_by_id(drawer, row_id)
      nil -> nil
    end
  end

  @spec change_shown(EditorState.t(), (HostsDrawer.t() -> HostsDrawer.t())) :: EditorState.t()
  defp change_shown(state, fun) do
    case shown(state) do
      nil -> state
      drawer -> replace(state, fun.(drawer))
    end
  end

  @spec replace(EditorState.t(), HostsDrawer.t()) :: EditorState.t()
  defp replace(state, drawer),
    do: update(state, &TraditionalState.update_hosts_drawer(&1, drawer))

  @spec update(EditorState.t(), (TraditionalState.t() -> TraditionalState.t())) ::
          EditorState.t()
  defp update(state, fun), do: GroupedDrawer.update_traditional_state(state, fun)
end
