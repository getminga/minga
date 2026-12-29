defmodule MingaEditor.Shell.Traditional.HostsDrawer do
  @moduledoc """
  The Hosts bottom drawer's state: connected and lagging remote Minga hosts ordered by group (`Upgrade Required`, `Connected`), active filter pill, query string, and selected host identity.

  Selection tracks the host string `name` so connection updates, version probes, and upgrade transitions never jump the highlight to a different host. When the list contents, active filter, or query change, `offer` advances so `StructuredListEncoder` replaces the resident rows on `surface_id: :install_output` (emitted without `FLAG_CONTIGUOUS_IDS`).
  """

  alias Minga.Distribution.ConnectionManager
  alias MingaEditor.Shell.Traditional.GroupedDrawer
  alias MingaEditor.State.Feedback

  @typedoc "Which rows the Hosts drawer filter pills select."
  @type filter :: :all | :upgrade_required | :connected

  @typedoc "Logical section ordering inside the drawer."
  @type group :: :upgrade_required | :connected

  @typedoc "Derived health state for one remote host row."
  @type host_status :: :upgrade_required | :lagging | :upgrading | :connected

  @typedoc "One remote host row projected into the drawer snapshot."
  @type row_entry :: %{
          id: pos_integer(),
          name: String.t(),
          node: node(),
          group: group(),
          status: host_status(),
          glyph: :failed | :warning | :working | :done,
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
          filter_offer: pos_integer() | nil,
          filter: filter(),
          query: String.t(),
          query_active?: boolean(),
          selected: String.t() | nil,
          all_rows: [row_entry()],
          rows: [row_entry()]
        }

  @enforce_keys [:offer]
  defstruct offer: 1,
            filter_offer: nil,
            filter: :all,
            query: "",
            query_active?: false,
            selected: nil,
            all_rows: [],
            rows: []

  @doc "Builds a fresh Hosts drawer snapshot from connected nodes and editor feedback."
  @spec snapshot(pos_integer(), [ConnectionManager.connected_node()], Feedback.t(), keyword()) ::
          t()
  def snapshot(offer, nodes, %Feedback{} = feedback, opts \\ [])
      when is_integer(offer) and offer > 0 and is_list(nodes) do
    filter = Keyword.get(opts, :filter, :all)
    query = Keyword.get(opts, :query, "")
    query_active? = Keyword.get(opts, :query_active?, false)
    filter_offer = Keyword.get(opts, :filter_offer)
    all_rows = build_rows(nodes, feedback)
    rows = apply_filters(all_rows, filter, query)
    selected = GroupedDrawer.keep_selection(rows, Keyword.get(opts, :selected))

    %__MODULE__{
      offer: offer,
      filter_offer: filter_offer,
      filter: filter,
      query: query,
      query_active?: query_active?,
      selected: selected,
      all_rows: all_rows,
      rows: rows
    }
  end

  @doc "Refreshes drawer rows in place while preserving filter, query, `filter_offer`, and selection."
  @spec refresh(t(), pos_integer(), [ConnectionManager.connected_node()], Feedback.t()) :: t()
  def refresh(%__MODULE__{} = drawer, offer, nodes, %Feedback{} = feedback)
      when is_integer(offer) and offer > 0 and is_list(nodes) do
    snapshot(offer, nodes, feedback,
      filter: drawer.filter,
      query: drawer.query,
      query_active?: drawer.query_active?,
      filter_offer: drawer.filter_offer,
      selected: drawer.selected
    )
  end

  @doc "Changes the active filter (`:all`, `:upgrade_required`, `:connected`) and bumps `offer`."
  @spec set_filter(t(), pos_integer(), filter()) :: t()
  def set_filter(%__MODULE__{filter: filter} = drawer, _offer, filter), do: drawer

  def set_filter(%__MODULE__{} = drawer, offer, filter)
      when filter in [:all, :upgrade_required, :connected] and is_integer(offer) and offer > 0 do
    rows = apply_filters(drawer.all_rows, filter, drawer.query)
    selected = GroupedDrawer.keep_selection(rows, drawer.selected)
    %{drawer | offer: offer, filter_offer: nil, filter: filter, rows: rows, selected: selected}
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
    do: GroupedDrawer.set_query(drawer, offer, query, source_offer, &apply_filters/3)

  @doc "Activates or deactivates keyboard focus on the query filter input."
  @spec set_query_active(t(), pos_integer(), boolean()) :: t()
  def set_query_active(drawer, offer, active),
    do: GroupedDrawer.set_query_active(drawer, offer, active)

  @doc "Clears the query string and deactivates query focus."
  @spec clear_query(t(), pos_integer()) :: t()
  def clear_query(drawer, offer),
    do: GroupedDrawer.clear_query(drawer, offer, &apply_filters/3)

  @doc "Moves selection one row up or down."
  @spec move(t(), :next | :previous) :: t()
  def move(%__MODULE__{} = drawer, direction), do: GroupedDrawer.move(drawer, direction)

  @doc "Selects the visible row matching `row_id`."
  @spec select_id(t(), pos_integer()) :: t()
  def select_id(%__MODULE__{} = drawer, row_id), do: GroupedDrawer.select_id(drawer, row_id)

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

  @spec build_rows([ConnectionManager.connected_node()], Feedback.t()) :: [row_entry()]
  defp build_rows(nodes, feedback) do
    entries =
      nodes
      |> Enum.filter(fn {_name, _node, conn_status} ->
        conn_status in [:connected, :upgrade_required]
      end)
      |> Enum.uniq_by(&elem(&1, 0))
      |> Enum.map(&build_entry(&1, feedback))
      |> Enum.sort_by(&sort_key/1)

    GroupedDrawer.assign_wire_ids(entries)
  end

  @spec sort_key(map()) :: {non_neg_integer(), String.t()}
  defp sort_key(%{status: :upgrade_required, name: name}), do: {0, name}
  defp sort_key(%{status: :upgrading, name: name}), do: {1, name}
  defp sort_key(%{status: :lagging, name: name}), do: {2, name}
  defp sort_key(%{name: name}), do: {3, name}

  @spec build_entry(ConnectionManager.connected_node(), Feedback.t()) :: map()
  defp build_entry({name, remote_node, conn_status}, feedback) do
    version_info = Map.get(feedback.remote_versions, name)
    package_info = Feedback.remote_package_managed(feedback, name)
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
    upgrade_command = package_info && package_info.command
    active_tasks = if is_map(version_info), do: version_info.active_tasks, else: 0
    version = if is_map(version_info), do: version_info.version
    local_version = if is_map(version_info), do: version_info.local_version

    {glyph, tone, edge_mark?, meta} = row_presentation(status, package_managed?)

    %{
      name: name,
      node: remote_node,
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
          package_managed?,
          package_kind
        ),
      meta: meta,
      actions: row_actions(status, connected?, package_managed?, upgrade_command)
    }
  end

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
  defp row_presentation(:connected, true), do: {:done, :success, false, "package-managed"}
  defp row_presentation(:connected, false), do: {:done, :success, false, "connected"}

  @spec row_subtitle(
          node(),
          String.t() | nil,
          String.t() | nil,
          non_neg_integer(),
          boolean(),
          :desktop | :headless | nil
        ) :: String.t()
  defp row_subtitle(remote_node, version, local_version, active_tasks, pkg?, package_kind) do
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
      case {pkg?, package_kind} do
        {true, :desktop} -> "desktop pkg"
        {true, _headless} -> "pkg"
        {false, _} -> nil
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

  defp row_actions(status, connected?, true, upgrade_command)
       when status in [:upgrade_required, :lagging] do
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
end
