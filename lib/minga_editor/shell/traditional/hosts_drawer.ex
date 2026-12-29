defmodule MingaEditor.Shell.Traditional.HostsDrawer do
  @moduledoc """
  The Hosts bottom drawer's state: registered remote hosts ordered by connection and upgrade state, active filter pill, query string, and selected host identity.

  Selection tracks the host string `name` so connection updates, version probes, and upgrade transitions never jump the highlight to a different host. When the list contents, active filter, or query change, `offer` advances so `StructuredListEncoder` replaces the resident rows on `surface_id: :install_output` (emitted without `FLAG_CONTIGUOUS_IDS`).
  """

  alias Minga.Distribution.ConnectionManager
  alias MingaEditor.Shell.Traditional.GroupedDrawer
  alias MingaEditor.State.Conversation.RemoteSession
  alias MingaEditor.State.Feedback

  @type source :: ConnectionManager.destination() | ConnectionManager.connected_node()

  @typedoc "Which rows the Hosts drawer filter pills select."
  @type filter :: :all | :upgrade_required | :connected

  @typedoc "Logical section ordering inside the drawer."
  @type group :: :upgrade_required | :connected | :available

  @typedoc "Derived health state for one remote host row."
  @type host_status ::
          :upgrade_required
          | :lagging
          | :upgrading
          | :connected
          | :disconnected
          | :connecting
          | :reconnecting
          | :failed

  @typedoc "One remote host row projected into the drawer snapshot."
  @type row_entry :: %{
          id: pos_integer(),
          destination: ConnectionManager.destination() | nil,
          name: String.t(),
          node: node(),
          group: group(),
          status: host_status(),
          glyph: :failed | :warning | :working | :done | :waiting,
          tone: :error | :warning | :muted | :success,
          edge_mark?: boolean(),
          connected?: boolean(),
          package_managed?: boolean(),
          package_kind: :desktop | :headless | nil,
          upgrade_command: String.t() | nil,
          active_tasks: non_neg_integer(),
          version: String.t() | nil,
          local_version: String.t() | nil,
          title: String.t(),
          subtitle: String.t(),
          meta: String.t(),
          actions: [{String.t(), String.t()}]
        }

  @type t :: %__MODULE__{
          offer: pos_integer(),
          withdrawal_keys: %{reference() => binary()},
          lookup: pos_integer() | nil,
          probes: %{ConnectionManager.destination() => :pending | :unavailable},
          error: String.t() | nil,
          conversation: RemoteSession.t() | nil,
          sources: [source()],
          filter_offer: pos_integer() | nil,
          filter: filter(),
          query: String.t(),
          query_active?: boolean(),
          selected: String.t() | nil,
          all_rows: [row_entry()],
          rows: [row_entry()]
        }

  @derive {Inspect, except: [:withdrawal_keys]}
  @enforce_keys [:offer]
  defstruct offer: 1,
            withdrawal_keys: %{},
            lookup: nil,
            probes: %{},
            error: nil,
            conversation: nil,
            sources: [],
            filter_offer: nil,
            filter: :all,
            query: "",
            query_active?: false,
            selected: nil,
            all_rows: [],
            rows: []

  @doc "Builds a fresh Hosts drawer snapshot from connected nodes and editor feedback."
  @spec snapshot(pos_integer(), [source()], Feedback.t(), keyword()) ::
          t()
  def snapshot(offer, nodes, %Feedback{} = feedback, opts \\ [])
      when is_integer(offer) and offer > 0 and is_list(nodes) do
    filter = Keyword.get(opts, :filter, :all)
    query = Keyword.get(opts, :query, "")
    query_active? = Keyword.get(opts, :query_active?, false)
    filter_offer = Keyword.get(opts, :filter_offer)
    conversation = Keyword.get(opts, :conversation)
    all_rows = build_rows(nodes, feedback, conversation)
    rows = apply_filters(all_rows, filter, query)
    selected = GroupedDrawer.keep_selection(rows, Keyword.get(opts, :selected))

    %__MODULE__{
      offer: offer,
      withdrawal_keys: withdrawal_keys(rows, Keyword.get(opts, :withdrawal_keys, %{})),
      sources: nodes,
      probes: Keyword.get(opts, :probes, %{}),
      conversation: conversation,
      filter_offer: if(all_rows != [], do: filter_offer),
      filter: filter,
      query: query,
      query_active?: all_rows != [] and query_active?,
      selected: selected,
      all_rows: all_rows,
      rows: rows
    }
  end

  @doc "Refreshes drawer rows in place while preserving filter, query, `filter_offer`, and selection."
  @spec refresh(t(), pos_integer(), [source()], Feedback.t()) :: t()
  def refresh(%__MODULE__{} = drawer, offer, nodes, %Feedback{} = feedback)
      when is_integer(offer) and offer > 0 and is_list(nodes) do
    snapshot(offer, nodes, feedback,
      probes: Map.take(drawer.probes, nodes),
      withdrawal_keys: drawer.withdrawal_keys,
      conversation: drawer.conversation,
      filter: drawer.filter,
      query: drawer.query,
      query_active?: drawer.query_active?,
      filter_offer: drawer.filter_offer,
      selected: drawer.selected
    )
  end

  # A retry can move a row across another host before its displayed Cancel
  # arrives. Sign the original coordinates, never reinterpret an old row ID.
  # Only visible grants retain a key, not an ever-growing history of offers.
  @withdrawals ["cancel_host", "disconnect_host"]

  @doc "Retains last known rows while reading the registry or after a failed read. Only exact withdrawals remain actionable."
  @spec retain(t(), pos_integer(), String.t() | nil) :: t()
  def retain(drawer, offer, error) do
    all =
      Enum.map(drawer.all_rows, fn entry ->
        %{entry | actions: Enum.filter(entry.actions, fn {_, verb} -> verb in @withdrawals end)}
      end)

    %{
      drawer
      | offer: offer,
        lookup: if(is_nil(error), do: offer),
        error: error,
        all_rows: all,
        rows: apply_filters(all, drawer.filter, drawer.query)
    }
  end

  defp withdrawal_keys(rows, previous) do
    for %{destination: %{revision: revision}, actions: [{_, verb} | _]} <- rows,
        verb in @withdrawals,
        into: %{} do
      {revision, Map.get_lazy(previous, revision, fn -> :crypto.strong_rand_bytes(32) end)}
    end
  end

  @doc "Issues a receipt only for an advertised withdrawal, leaving other actions unchanged."
  @spec wire_action(t(), row_entry(), String.t()) :: String.t()
  def wire_action(drawer, row, verb) when verb in @withdrawals do
    "withdraw:" <> verb <> ":" <> sign(drawer, row.destination, drawer.offer, row.id, verb)
  end

  def wire_action(_, _, verb), do: verb

  @doc "Resolves an original button against the same still-visible grant, not its old position."
  @spec withdrawal(t(), pos_integer(), pos_integer(), binary()) ::
          ConnectionManager.destination() | nil
  def withdrawal(drawer, offer, row_id, receipt) do
    case :binary.split(receipt, ":") do
      [verb, mac] when verb in @withdrawals and byte_size(mac) == 43 ->
        find_grant(drawer, offer, row_id, verb, mac)

      _ ->
        nil
    end
  end

  defp find_grant(drawer, offer, row_id, verb, mac) do
    Enum.find_value(drawer.rows, fn
      %{destination: %{revision: revision} = destination}
      when is_map_key(drawer.withdrawal_keys, revision) ->
        expected = sign(drawer, destination, offer, row_id, verb)
        if :crypto.hash_equals(mac, expected), do: destination

      _ ->
        nil
    end)
  end

  defp sign(drawer, destination, offer, row_id, verb) do
    %{owner: owner, revision: revision, name: name, node: node} = destination
    key = Map.fetch!(drawer.withdrawal_keys, revision)
    message = :erlang.term_to_binary({owner, revision, name, node, offer, row_id, verb})
    :crypto.mac(:hmac, :sha256, key, message) |> Base.url_encode64(padding: false)
  end

  defp refilter(%{offer: offer}, %{offer: offer} = next), do: next
  defp refilter(_, next), do: %{next | withdrawal_keys: withdrawal_keys(next.rows, %{})}

  @doc "Changes the active filter (`:all`, `:upgrade_required`, `:connected`) and bumps `offer`."
  @spec set_filter(t(), pos_integer(), filter()) :: t()
  def set_filter(%__MODULE__{filter: filter} = drawer, _offer, filter), do: drawer

  def set_filter(%__MODULE__{} = drawer, offer, filter)
      when filter in [:all, :upgrade_required, :connected] and is_integer(offer) and offer > 0 do
    rows = apply_filters(drawer.all_rows, filter, drawer.query)
    selected = GroupedDrawer.keep_selection(rows, drawer.selected)

    refilter(drawer, %{
      drawer
      | offer: offer,
        filter_offer: nil,
        filter: filter,
        rows: rows,
        selected: selected
    })
  end

  @doc "Cycles the active filter forward: `:all -> :upgrade_required -> :connected -> :all`."
  @spec cycle_filter(t(), pos_integer()) :: t()
  def cycle_filter(%__MODULE__{filter: :all} = drawer, offer),
    do: set_filter(drawer, offer, :upgrade_required)

  def cycle_filter(%__MODULE__{filter: :upgrade_required} = drawer, offer),
    do: set_filter(drawer, offer, :connected)

  def cycle_filter(%__MODULE__{filter: :connected} = drawer, offer),
    do: set_filter(drawer, offer, :all)

  @doc "Sets the filter query string, bumping `offer` while preserving the source offer for rapid filter edits."
  @spec set_query(t(), pos_integer(), String.t(), pos_integer() | nil) :: t()
  def set_query(drawer, offer, query, source_offer \\ nil),
    do:
      refilter(
        drawer,
        GroupedDrawer.set_query(drawer, offer, query, source_offer, &apply_filters/3)
      )

  @doc "Activates or deactivates keyboard focus on the query filter input."
  @spec set_query_active(t(), pos_integer(), boolean()) :: t()
  def set_query_active(%__MODULE__{all_rows: []} = drawer, _offer, true), do: drawer

  def set_query_active(drawer, offer, active),
    do: refilter(drawer, GroupedDrawer.set_query_active(drawer, offer, active))

  @doc "Clears the query string and deactivates query focus."
  @spec clear_query(t(), pos_integer()) :: t()
  def clear_query(drawer, offer),
    do: refilter(drawer, GroupedDrawer.clear_query(drawer, offer, &apply_filters/3))

  @doc "Moves selection one row up or down."
  @spec move(t(), :next | :previous) :: t()
  def move(%__MODULE__{} = drawer, direction), do: GroupedDrawer.move(drawer, direction)

  @doc "Selects a visible row, or returns nil when the click names no row."
  @spec select_id(t(), pos_integer()) :: t() | nil
  def select_id(%__MODULE__{} = drawer, row_id) do
    case entry_by_id(drawer, row_id) do
      %{name: name} -> %{drawer | selected: name}
      nil -> nil
    end
  end

  @doc "The shortcut for a connection verb, before the wire action is bound to its grant."
  @spec connection_key(String.t()) :: non_neg_integer() | nil
  def connection_key("connect_host"), do: ?c
  def connection_key("connect_session"), do: ?c
  def connection_key("cancel_host"), do: ?p
  def connection_key("retry_host"), do: ?r
  def connection_key("disconnect_host"), do: ?d
  def connection_key(_), do: nil

  @doc "Returns the wire row ID of the currently selected entry, or 0 when empty."
  @spec selected_id(t()) :: non_neg_integer()
  def selected_id(%__MODULE__{} = drawer) do
    case selected_entry(drawer) do
      %{id: id} -> id
      nil -> 0
    end
  end

  @doc "Returns the currently selected visible host entry, or nil when empty."
  @spec selected_entry(t()) :: row_entry() | nil
  def selected_entry(%__MODULE__{rows: rows, selected: selected}),
    do: GroupedDrawer.selected_entry(rows, selected)

  @doc "Looks up a visible host entry by its wire `row_id`."
  @spec entry_by_id(t(), pos_integer()) :: row_entry() | nil
  def entry_by_id(%__MODULE__{rows: rows}, row_id) when is_integer(row_id),
    do: Enum.find(rows, &(&1.id == row_id))

  @doc "Returns `{total, upgrade_required, connected}` counts across all rows."
  @spec counts(t()) :: {non_neg_integer(), non_neg_integer(), non_neg_integer()}
  def counts(%__MODULE__{all_rows: all_rows}) do
    total = length(all_rows)
    upgrade_required = Enum.count(all_rows, &(&1.group == :upgrade_required))
    connected = Enum.count(all_rows, &(&1.group == :connected))
    {total, upgrade_required, connected}
  end

  # ── Row construction ────────────────────────────────────────────────────────

  @spec build_rows([source()], Feedback.t(), RemoteSession.t() | nil) :: [row_entry()]
  defp build_rows(nodes, feedback, conversation) do
    nodes
    |> Enum.flat_map(&project(&1, feedback, conversation))
    |> Enum.sort_by(&sort_key/1)
    |> GroupedDrawer.assign_wire_ids()
  end

  defp project(%{name: name} = destination, feedback, %RemoteSession{server_name: name}) do
    row = live_entry(destination, feedback)
    [%{row | actions: [{"Connect", "connect_session"}]}]
  end

  defp project(_, _, %RemoteSession{}), do: []
  defp project(%{} = destination, feedback, nil), do: [live_entry(destination, feedback)]

  defp project({_, _, status} = node, feedback, nil)
       when status in [:connected, :upgrade_required],
       do: [build_entry(node, feedback, nil)]

  defp project(_, _, nil), do: []

  defp live_entry(%{name: name, node: node, status: status} = destination, feedback) do
    row = build_entry({name, node, status}, feedback, destination)
    row = %{row | destination: destination}

    case status do
      :connected -> %{row | actions: [{"Disconnect", "disconnect_host"} | row.actions]}
      :upgrade_required -> %{row | actions: [{"Retry", "retry_host"} | row.actions]}
      _ -> offline(row, destination)
    end
  end

  defp offline(row, %{status: status, error: error}) do
    {glyph, tone, meta, action} =
      case status do
        :disconnected -> {:waiting, :muted, "Offline", {"Connect", "connect_host"}}
        :connecting -> {:working, :muted, "Connecting", {"Cancel", "cancel_host"}}
        :reconnecting -> {:working, :muted, "Reconnecting", {"Cancel", "cancel_host"}}
        :failed -> {:failed, :error, "Failed · #{error_message(error)}", {"Retry", "retry_host"}}
      end

    %{
      row
      | group: :available,
        status: status,
        glyph: glyph,
        tone: tone,
        subtitle: Atom.to_string(row.node),
        meta: meta,
        actions: [action],
        edge_mark?: status == :failed
    }
  end

  @spec sort_key(map()) :: {non_neg_integer(), String.t()}
  defp sort_key(%{group: :available, name: name}), do: {4, name}
  defp sort_key(%{status: :upgrade_required, name: name}), do: {0, name}
  defp sort_key(%{status: :upgrading, name: name}), do: {1, name}
  defp sort_key(%{status: :lagging, name: name}), do: {2, name}
  defp sort_key(%{name: name}), do: {3, name}

  defp build_entry({name, remote_node, conn_status}, feedback, destination) do
    version_info =
      case feedback.remote_versions[name] do
        %{destination: previous} when previous != destination -> nil
        info -> info
      end

    package_info = Feedback.remote_package_managed(feedback, name, remote_node)
    upgrading? = Feedback.remote_upgrade_in_flight?(feedback, name)

    incompatible? =
      conn_status == :upgrade_required or Map.has_key?(feedback.remote_upgrade_required, name)

    lagging? = match?(%{lagging?: true}, version_info)
    connected? = conn_status == :connected

    status = classify_status(upgrading?, incompatible?, lagging?)

    group =
      if status in [:upgrade_required, :upgrading, :lagging],
        do: :upgrade_required,
        else: :connected

    package_managed? = package_info != nil
    package_kind = package_info && package_info.package
    upgrade_command = upgrade_command(package_info, status, connected?, name)
    active_tasks = if is_map(version_info), do: version_info.active_tasks, else: 0
    version = if is_map(version_info), do: version_info.version
    local_version = if is_map(version_info), do: version_info.local_version

    {glyph, tone, edge_mark?, meta} = row_presentation(status, package_managed?)

    %{
      name: name,
      node: remote_node,
      destination: nil,
      group: group,
      status: status,
      glyph: glyph,
      tone: tone,
      edge_mark?: edge_mark?,
      connected?: connected?,
      package_managed?: package_managed?,
      package_kind: package_kind,
      upgrade_command: upgrade_command,
      active_tasks: active_tasks,
      version: version,
      local_version: local_version,
      title: name,
      subtitle:
        row_subtitle(
          remote_node,
          version,
          local_version,
          active_tasks,
          package_info
        ),
      meta: meta,
      actions: row_actions(status, connected?, package_managed?, upgrade_command)
    }
  end

  defp upgrade_command(info, :upgrade_required, false, name),
    do: MingaEditor.Remote.HostDrift.terminal_upgrade_command(name, info)

  defp upgrade_command(%{command: command}, _, _, _), do: command
  defp upgrade_command(_, _, _, _), do: nil

  @spec classify_status(boolean(), boolean(), boolean()) :: host_status()
  defp classify_status(true, _incompatible?, _lagging?), do: :upgrading
  defp classify_status(false, true, _lagging?), do: :upgrade_required
  defp classify_status(false, false, true), do: :lagging
  defp classify_status(false, false, false), do: :connected

  @spec row_presentation(host_status(), boolean()) ::
          {:failed | :warning | :working | :done, :error | :warning | :muted | :success,
           boolean(), String.t()}
  defp row_presentation(:upgrade_required, _pkg?), do: {:failed, :error, true, "upgrade required"}
  defp row_presentation(:upgrading, _pkg?), do: {:working, :muted, true, "upgrading..."}
  defp row_presentation(:lagging, _pkg?), do: {:warning, :warning, true, "update available"}

  defp row_presentation(:connected, true),
    do: {:done, :success, false, "Online · package-managed"}

  defp row_presentation(:connected, false), do: {:done, :success, false, "Online"}

  @spec row_subtitle(
          node(),
          String.t() | nil,
          String.t() | nil,
          non_neg_integer(),
          Feedback.remote_package_info() | nil
        ) :: String.t()
  defp row_subtitle(remote_node, _version, _local_version, _active_tasks, %{command: ""} = info) do
    "#{remote_node} · #{Minga.Remote.Bootstrap.format_package_managed_error(info)}"
  end

  defp row_subtitle(remote_node, version, local_version, active_tasks, package_info) do
    node_str = Atom.to_string(remote_node)

    version_part =
      cond do
        is_binary(version) and is_binary(local_version) and version != local_version ->
          "#{version} → #{local_version}"

        is_binary(version) ->
          version

        true ->
          nil
      end

    tasks_part =
      case active_tasks do
        0 -> nil
        1 -> "1 task"
        count -> "#{count} tasks"
      end

    package_part =
      case package_info do
        %{package: :desktop} -> "desktop pkg"
        %{} -> "pkg"
        nil -> nil
      end

    [node_str, version_part, tasks_part, package_part]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  @spec row_actions(host_status(), boolean(), boolean(), String.t() | nil) ::
          [{String.t(), String.t()}]
  defp row_actions(:upgrading, connected?, _pkg?, _cmd) do
    if connected?, do: [{"Messages", "open_messages"}], else: []
  end

  defp row_actions(status, connected?, package?, upgrade_command)
       when status in [:upgrade_required, :lagging] and (package? or not connected?) do
    base =
      if is_binary(upgrade_command) and upgrade_command != "",
        do: [{"Copy cmd", "copy_upgrade_cmd"}],
        else: []

    if connected?,
      do: base ++ [{"Messages", "open_messages"}, {"Start Agent", "start_agent"}],
      else: base
  end

  defp row_actions(status, connected?, false, _cmd)
       when status in [:upgrade_required, :lagging] do
    base = [{"Upgrade", "upgrade_host"}]

    if connected?,
      do: base ++ [{"Messages", "open_messages"}, {"Start Agent", "start_agent"}],
      else: base
  end

  defp row_actions(:connected, true, _pkg?, _cmd) do
    [{"Messages", "open_messages"}, {"Start Agent", "start_agent"}]
  end

  defp row_actions(_status, _connected?, _pkg?, _cmd), do: []

  @spec apply_filters([row_entry()], filter(), String.t()) :: [row_entry()]
  defp apply_filters(rows, filter, query) do
    rows
    |> filter_by_pill(filter)
    |> filter_by_query(query)
  end

  @spec filter_by_pill([row_entry()], filter()) :: [row_entry()]
  defp filter_by_pill(rows, :all), do: rows

  defp filter_by_pill(rows, :upgrade_required),
    do: Enum.filter(rows, &(&1.group == :upgrade_required))

  defp filter_by_pill(rows, :connected), do: Enum.filter(rows, &(&1.group == :connected))

  @spec filter_by_query([row_entry()], String.t()) :: [row_entry()]
  defp filter_by_query(rows, query) do
    needle = query |> String.trim() |> String.downcase()

    if needle == "" do
      rows
    else
      Enum.filter(rows, fn row ->
        haystack =
          [row.title, Atom.to_string(row.node), row.subtitle, row.meta, row.upgrade_command || ""]
          |> Enum.join(" ")
          |> String.downcase()

        String.contains?(haystack, needle)
      end)
    end
  end

  @spec error_message(term()) :: String.t()
  def error_message(:unreachable), do: "Check the address, server and cookie."
  def error_message(:timeout), do: "No response. Check the host and try again."
  def error_message(:destination_changed), do: "Destination changed. Refresh Remote Hosts."

  def error_message(:incompatible_distribution),
    do: "The running node allows implicit connections or uses a different name."

  def error_message(:distribution_failed),
    do: "Could not start distribution. Check the node name."

  def error_message(:upgrade_required), do: "Upgrade the server with minga remote upgrade."

  def error_message(:cookie_not_preloaded),
    do: "Restart Minga with a strong cookie installed at VM startup."

  def error_message(:busy), do: "The previous connection is still closing."
  def error_message(:safe_mode), do: Minga.Distribution.Config.message(:safe_mode)

  def error_message({kind, _} = reason) when kind in [:malformed_config, :unreadable_config],
    do: Minga.Distribution.Config.message(reason)

  def error_message(_), do: "Remote hosts unavailable. Retry outside safe or minimal mode."
end
