defmodule MingaEditor.Shell.Traditional.McpSetupDrawer do
  @moduledoc """
  The MCP Setup bottom drawer's state: external MCP harnesses ordered by group (`Detected`, `Other`), active filter pill, query string, connection status, and selected harness identity.

  Selection tracks the harness string `name` (its canonical ID such as `"claude"`, `"codex"`, `"omp"`, `"cursor"`, etc.) so inspect and connect updates never jump the highlight to a different harness. When the list contents, active filter, or query change, `offer` advances so `StructuredListEncoder` replaces the resident rows on `surface_id: :install_output` (emitted without `FLAG_CONTIGUOUS_IDS`).
  """

  alias MingaEditor.Effects.McpSetup, as: McpSetupEffect
  alias MingaEditor.Shell.Traditional.GroupedDrawer

  @typedoc "Which rows the MCP Setup drawer filter pills select."
  @type filter :: :all | :detected | :connected

  @typedoc "Logical section ordering inside the drawer."
  @type group :: :detected | :other

  @typedoc "One external MCP harness row projected into the drawer snapshot."
  @type row_entry :: %{
          id: pos_integer(),
          name: String.t(),
          group: group(),
          scope: String.t(),
          kind: String.t(),
          detected?: boolean(),
          cli_available?: boolean(),
          registered?: boolean(),
          connectable?: boolean(),
          target: String.t(),
          command: String.t(),
          error: String.t() | nil,
          busy?: boolean(),
          glyph: :done | :waiting | :working | :failed,
          tone: :success | :muted | :error,
          edge_mark?: boolean(),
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
          loading?: boolean(),
          error: String.t() | nil,
          mcp_server_enabled?: boolean(),
          project_dir: String.t() | nil,
          executable: String.t() | nil,
          runner: McpSetupEffect.runner() | nil,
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
            loading?: false,
            error: nil,
            mcp_server_enabled?: true,
            project_dir: nil,
            executable: nil,
            runner: nil,
            all_rows: [],
            rows: []

  @doc "Builds a fresh MCP Setup drawer snapshot, optionally starting in the loading state."
  @spec new(pos_integer(), keyword()) :: t()
  def new(offer, opts \\ []) when is_integer(offer) and offer > 0 do
    %__MODULE__{
      offer: offer,
      filter_offer: nil,
      filter: Keyword.get(opts, :filter, :all),
      query: "",
      query_active?: false,
      selected: nil,
      loading?: Keyword.get(opts, :loading?, true),
      error: nil,
      mcp_server_enabled?: Keyword.get(opts, :mcp_server_enabled?, true),
      project_dir: Keyword.get(opts, :project_dir),
      executable: Keyword.get(opts, :executable),
      runner: Keyword.get(opts, :runner),
      all_rows: [],
      rows: []
    }
  end

  @doc "Replaces drawer rows from a completed `minga-mcp setup --json` inspect report while preserving filter, query, and selection."
  @spec apply_inspect_report(t(), pos_integer(), map(), keyword()) :: t()
  def apply_inspect_report(%__MODULE__{} = drawer, offer, report, opts \\ [])
      when is_integer(offer) and offer > 0 and is_map(report) do
    harnesses = Map.get(report, "harnesses", [])
    mcp_enabled? = get_in(report, ["config", "enabled"]) == true
    all_rows = build_rows(harnesses)
    rows = apply_filters(all_rows, drawer.filter, drawer.query)
    selected = GroupedDrawer.keep_selection(rows, drawer.selected)

    %{
      drawer
      | offer: offer,
        loading?: false,
        error: nil,
        mcp_server_enabled?: mcp_enabled?,
        project_dir: Keyword.get(opts, :project_dir, drawer.project_dir),
        executable: Keyword.get(opts, :executable, drawer.executable),
        runner: Keyword.get(opts, :runner, drawer.runner),
        all_rows: all_rows,
        rows: rows,
        selected: selected
    }
  end

  @doc "Updates matching harness rows in place from a completed `minga-mcp setup --apply --json` report."
  @spec apply_setup_report(t(), pos_integer(), map()) :: t()
  def apply_setup_report(%__MODULE__{} = drawer, offer, report)
      when is_integer(offer) and offer > 0 and is_map(report) do
    results_by_id =
      report
      |> Map.get("harnesses", [])
      |> Map.new(fn item -> {Map.get(item, "id"), item} end)

    all_rows =
      Enum.map(drawer.all_rows, fn row ->
        case Map.get(results_by_id, row.name) do
          nil -> %{row | busy?: false} |> decorate_row()
          result -> merge_apply_result(row, result)
        end
      end)

    rows = apply_filters(all_rows, drawer.filter, drawer.query)
    selected = GroupedDrawer.keep_selection(rows, drawer.selected)
    mcp_enabled? = report_enabled(report, drawer.mcp_server_enabled?)

    %{
      drawer
      | offer: offer,
        loading?: false,
        mcp_server_enabled?: mcp_enabled?,
        all_rows: all_rows,
        rows: rows,
        selected: selected
    }
  end

  @doc "Marks the drawer as refreshing without clearing existing rows or stealing selection."
  @spec set_loading(t(), pos_integer(), boolean()) :: t()
  def set_loading(%__MODULE__{} = drawer, offer, loading?)
      when is_integer(offer) and offer > 0 and is_boolean(loading?) do
    %{drawer | offer: offer, loading?: loading?, error: if(loading?, do: nil, else: drawer.error)}
  end

  @doc "Marks the given harness IDs as busy while an apply effect runs."
  @spec mark_busy(t(), pos_integer(), [String.t()]) :: t()
  def mark_busy(%__MODULE__{} = drawer, offer, target_ids)
      when is_integer(offer) and offer > 0 and is_list(target_ids) do
    targets = MapSet.new(target_ids)

    all_rows =
      Enum.map(drawer.all_rows, fn row ->
        if MapSet.member?(targets, row.name) do
          row |> Map.put(:busy?, true) |> Map.put(:error, nil) |> decorate_row()
        else
          row
        end
      end)

    rows = apply_filters(all_rows, drawer.filter, drawer.query)
    %{drawer | offer: offer, all_rows: all_rows, rows: rows}
  end

  @doc "Records an inspect or apply failure on the drawer and clears busy markers."
  @spec set_error(t(), pos_integer(), String.t()) :: t()
  def set_error(%__MODULE__{} = drawer, offer, message)
      when is_integer(offer) and offer > 0 and is_binary(message) do
    all_rows = Enum.map(drawer.all_rows, &(&1 |> Map.put(:busy?, false) |> decorate_row()))
    rows = apply_filters(all_rows, drawer.filter, drawer.query)
    %{drawer | offer: offer, loading?: false, error: message, all_rows: all_rows, rows: rows}
  end

  @doc "Changes the active filter (`:all`, `:detected`, `:connected`) and bumps `offer`."
  @spec set_filter(t(), pos_integer(), filter()) :: t()
  def set_filter(%__MODULE__{filter: filter} = drawer, _offer, filter), do: drawer

  def set_filter(%__MODULE__{} = drawer, offer, filter)
      when filter in [:all, :detected, :connected] and is_integer(offer) and offer > 0 do
    rows = apply_filters(drawer.all_rows, filter, drawer.query)
    selected = GroupedDrawer.keep_selection(rows, drawer.selected)
    %{drawer | offer: offer, filter_offer: nil, filter: filter, rows: rows, selected: selected}
  end

  @doc "Cycles the active filter forward: `:all -> :detected -> :connected -> :all`."
  @spec cycle_filter(t(), pos_integer()) :: t()
  def cycle_filter(%__MODULE__{filter: :all} = drawer, offer),
    do: set_filter(drawer, offer, :detected)

  def cycle_filter(%__MODULE__{filter: :detected} = drawer, offer),
    do: set_filter(drawer, offer, :connected)

  def cycle_filter(%__MODULE__{filter: :connected} = drawer, offer),
    do: set_filter(drawer, offer, :all)

  @doc "Sets the filter query string, bumping `offer` while preserving the source offer for rapid filter exits."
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
  def select_id(%__MODULE__{} = drawer, row_id) when is_integer(row_id),
    do: GroupedDrawer.select_id(drawer, row_id)

  @doc "Returns the currently selected visible row entry, or nil."
  @spec selected_entry(t()) :: row_entry() | nil
  def selected_entry(%__MODULE__{rows: rows, selected: selected}),
    do: GroupedDrawer.selected_entry(rows, selected)

  @doc "Returns the visible row entry for `row_id`, or nil."
  @spec entry_by_id(t(), pos_integer()) :: row_entry() | nil
  def entry_by_id(%__MODULE__{rows: rows}, row_id) when is_integer(row_id),
    do: Enum.find(rows, &(&1.id == row_id))

  @doc "Returns `{total, detected, connected}` counts across all known harnesses."
  @spec counts(t()) :: {non_neg_integer(), non_neg_integer(), non_neg_integer()}
  def counts(%__MODULE__{all_rows: all_rows}) do
    detected = Enum.count(all_rows, & &1.detected?)
    connected = Enum.count(all_rows, & &1.registered?)
    {length(all_rows), detected, connected}
  end

  @doc "Returns IDs of detected, unregistered, connectable harnesses."
  @spec connectable_ids(t()) :: [String.t()]
  def connectable_ids(%__MODULE__{all_rows: all_rows}) do
    for row <- all_rows,
        row.detected?,
        not row.registered?,
        row.connectable? do
      row.name
    end
  end

  @doc "Returns the selected row's numeric wire ID, or `0` when no row is selected."
  @spec selected_id(t()) :: non_neg_integer()
  def selected_id(%__MODULE__{} = drawer) do
    case selected_entry(drawer) do
      %{id: id} -> id
      nil -> 0
    end
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec build_rows([map()]) :: [row_entry()]
  defp build_rows(harnesses) do
    {detected, other} = Enum.split_with(harnesses, &(Map.get(&1, "detected") == true))

    (detected ++ other)
    |> Enum.map(&build_entry/1)
    |> GroupedDrawer.assign_wire_ids()
  end

  @spec build_entry(map()) :: map()
  defp build_entry(harness) do
    id = Map.fetch!(harness, "id")
    kind = Map.get(harness, "kind", "json")
    detected? = Map.get(harness, "detected") == true
    cli_available? = Map.get(harness, "cli_available") == true
    registered? = Map.get(harness, "registered") == true
    scope = Map.get(harness, "selected_scope", "user")

    %{
      name: id,
      group: if(detected?, do: :detected, else: :other),
      scope: scope,
      kind: kind,
      detected?: detected?,
      cli_available?: cli_available?,
      registered?: registered?,
      connectable?: kind != "cli" or cli_available?,
      target: Map.get(harness, "target", ""),
      command: Map.get(harness, "command", ""),
      error: nil,
      busy?: false,
      title: Map.get(harness, "name", id),
      meta: scope
    }
    |> decorate_row()
  end

  @spec merge_apply_result(row_entry(), map()) :: row_entry()
  defp merge_apply_result(row, result) do
    updated =
      case Map.get(result, "status") do
        "configured" ->
          %{row | registered?: true, error: nil, busy?: false}

        "failed" ->
          err = Map.get(result, "error") || "setup failed"
          %{row | error: err, busy?: false}

        _other ->
          %{row | busy?: false}
      end

    decorate_row(updated)
  end

  @spec decorate_row(map()) :: map()
  defp decorate_row(row) do
    {glyph, tone, edge_mark?} = row_status_mark(row)
    action_label = if row.registered?, do: "Reconnect", else: "Connect"

    row
    |> Map.put(:glyph, glyph)
    |> Map.put(:tone, tone)
    |> Map.put(:edge_mark?, edge_mark?)
    |> Map.put(:subtitle, row_subtitle(row))
    |> Map.put(:actions, [{action_label, "connect_harness"}])
  end

  @spec row_status_mark(map()) :: {:done | :waiting | :working | :failed, atom(), boolean()}
  defp row_status_mark(%{busy?: true}), do: {:working, :muted, false}

  defp row_status_mark(%{error: err}) when is_binary(err) and err != "",
    do: {:failed, :error, true}

  defp row_status_mark(%{registered?: true}), do: {:done, :success, false}

  defp row_status_mark(%{detected?: true, kind: "cli", cli_available?: false}),
    do: {:failed, :error, true}

  defp row_status_mark(_row), do: {:waiting, :muted, false}

  @spec row_subtitle(map()) :: String.t()
  defp row_subtitle(row) do
    location = harness_location(row.target, row.command)

    cond do
      is_binary(row.error) and row.error != "" ->
        prefix_location(row.error, location)

      missing_cli?(row) ->
        prefix_location("CLI missing", location)

      true ->
        location
    end
  end

  @spec missing_cli?(map()) :: boolean()
  defp missing_cli?(%{detected?: true, registered?: false, kind: "cli", cli_available?: false}),
    do: true

  defp missing_cli?(_row), do: false

  @spec prefix_location(String.t(), String.t()) :: String.t()
  defp prefix_location(prefix, ""), do: prefix
  defp prefix_location(prefix, location), do: "#{prefix} · #{location}"

  @spec harness_location(String.t(), String.t()) :: String.t()
  defp harness_location("", ""), do: ""
  defp harness_location(target, ""), do: target
  defp harness_location("", command), do: command
  defp harness_location(target, command), do: "#{target} (#{command})"

  @spec report_enabled(map(), boolean()) :: boolean()
  defp report_enabled(%{"config" => %{"enabled" => enabled}}, _default) when is_boolean(enabled),
    do: enabled

  defp report_enabled(_report, default), do: default

  @spec apply_filters([row_entry()], filter(), String.t()) :: [row_entry()]
  defp apply_filters(rows, filter, query) do
    rows
    |> filter_by_pill(filter)
    |> filter_by_query(query)
  end

  @spec filter_by_pill([row_entry()], filter()) :: [row_entry()]
  defp filter_by_pill(rows, :all), do: rows
  defp filter_by_pill(rows, :detected), do: Enum.filter(rows, & &1.detected?)
  defp filter_by_pill(rows, :connected), do: Enum.filter(rows, & &1.registered?)

  @spec filter_by_query([row_entry()], String.t()) :: [row_entry()]
  defp filter_by_query(rows, query) do
    needle = query |> String.trim() |> String.downcase()

    if needle == "" do
      rows
    else
      Enum.filter(rows, fn row ->
        haystack =
          [row.title, row.name, row.scope, row.target, row.command, row.subtitle]
          |> Enum.join(" ")
          |> String.downcase()

        String.contains?(haystack, needle)
      end)
    end
  end
end
