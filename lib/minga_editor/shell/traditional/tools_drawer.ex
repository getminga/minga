defmodule MingaEditor.Shell.Traditional.ToolsDrawer do
  @moduledoc """
  The Tools bottom drawer's state: tool recipes ordered by status group (`Installing`, `Update Available`, `Failed`, `Installed`, `Available`), active filter pill, query string, and selected tool identity.

  Selection tracks the tool's atom `name` so background install and update transitions never jump the highlight to a different tool. When the list contents, active filter, or query change, `offer` advances so `StructuredListEncoder` replaces the resident rows on `surface_id: :install_output` (emitted without `FLAG_CONTIGUOUS_IDS`).
  """

  alias Minga.Tool.Manager, as: ToolManager
  alias MingaEditor.Shell.Traditional.GroupedDrawer

  @typedoc "Which rows the Tools drawer filter pills select."
  @type filter :: :all | :installing | :updates | :installed

  @typedoc "Logical section ordering inside the drawer."
  @type group :: :installing | :update_available | :failed | :installed | :available

  @typedoc "One tool row projected into the drawer snapshot."
  @type row_entry :: %{
          id: pos_integer(),
          name: atom(),
          label: String.t(),
          group: group(),
          status: ToolManager.tool_status(),
          install_stage: atom() | nil,
          installed_version: String.t() | nil,
          latest_version: String.t() | nil,
          languages: String.t(),
          description: String.t(),
          glyph: :working | :warning | :failed | :done | :hint,
          tone: :muted | :warning | :error | :success,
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
          selected: atom() | nil,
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

  @doc "Builds a fresh Tools drawer snapshot from tool status entries and available updates."
  @spec new(pos_integer(), [map()], filter()) :: t()
  def new(offer, statuses, initial_filter \\ :all)
      when is_integer(offer) and offer > 0 and is_list(statuses) and
             initial_filter in [:all, :installing, :updates, :installed] do
    all_rows = build_rows(statuses)
    rows = apply_filters(all_rows, initial_filter, "")
    selected = rows |> List.first() |> then(&(&1 && &1.name))

    %__MODULE__{
      offer: offer,
      filter_offer: nil,
      filter: initial_filter,
      query: "",
      query_active?: false,
      selected: selected,
      all_rows: all_rows,
      rows: rows
    }
  end

  @doc "Rebuilds rows from updated tool statuses while preserving filter, query, and selection by tool name."
  @spec refresh(t(), pos_integer(), [map()]) :: t()
  def refresh(%__MODULE__{} = drawer, offer, statuses)
      when is_integer(offer) and offer > 0 and is_list(statuses) do
    all_rows = build_rows(statuses)
    rows = apply_filters(all_rows, drawer.filter, drawer.query)
    selected = keep_selection(rows, drawer.selected)

    %{
      drawer
      | offer: offer,
        all_rows: all_rows,
        rows: rows,
        selected: selected
    }
  end

  @doc "Changes the active filter (`:all`, `:installing`, `:updates`, `:installed`) and bumps `offer`."
  @spec set_filter(t(), pos_integer(), filter()) :: t()
  def set_filter(%__MODULE__{filter: filter} = drawer, _offer, filter), do: drawer

  def set_filter(%__MODULE__{} = drawer, offer, filter)
      when filter in [:all, :installing, :updates, :installed] and is_integer(offer) and offer > 0 do
    rows = apply_filters(drawer.all_rows, filter, drawer.query)
    selected = keep_selection(rows, drawer.selected)
    %{drawer | offer: offer, filter_offer: nil, filter: filter, rows: rows, selected: selected}
  end

  @doc "Cycles the active filter forward: `:all -> :installing -> :updates -> :installed -> :all`."
  @spec cycle_filter(t(), pos_integer()) :: t()
  def cycle_filter(%__MODULE__{filter: :all} = drawer, offer),
    do: set_filter(drawer, offer, :installing)

  def cycle_filter(%__MODULE__{filter: :installing} = drawer, offer),
    do: set_filter(drawer, offer, :updates)

  def cycle_filter(%__MODULE__{filter: :updates} = drawer, offer),
    do: set_filter(drawer, offer, :installed)

  def cycle_filter(%__MODULE__{filter: :installed} = drawer, offer),
    do: set_filter(drawer, offer, :all)

  @doc "Sets the filter query string, bumping `offer` while preserving the source offer for rapid filter exits."
  @spec set_query(t(), pos_integer(), String.t(), pos_integer() | nil) :: t()
  def set_query(drawer, offer, query, source_offer \\ nil)

  def set_query(%__MODULE__{query: query} = drawer, _offer, query, source_offer) do
    if is_integer(source_offer) and source_offer > 0 do
      %{drawer | filter_offer: source_offer, query_active?: true}
    else
      drawer
    end
  end

  def set_query(%__MODULE__{} = drawer, offer, query, source_offer)
      when is_integer(offer) and offer > 0 and is_binary(query) do
    rows = apply_filters(drawer.all_rows, drawer.filter, query)
    selected = keep_selection(rows, drawer.selected)

    filter_offer =
      if is_integer(source_offer) and source_offer > 0 do
        source_offer
      else
        drawer.filter_offer
      end

    query_active? = drawer.query_active? or (is_integer(source_offer) and source_offer > 0)

    %{
      drawer
      | offer: offer,
        filter_offer: filter_offer,
        query: query,
        query_active?: query_active?,
        rows: rows,
        selected: selected
    }
  end

  @doc "Activates or deactivates keyboard focus on the query filter input."
  @spec set_query_active(t(), pos_integer(), boolean()) :: t()
  def set_query_active(
        %__MODULE__{query_active?: active, filter_offer: nil} = drawer,
        _offer,
        active
      )
      when active == false,
      do: drawer

  def set_query_active(%__MODULE__{query_active?: true} = drawer, _offer, true), do: drawer

  def set_query_active(%__MODULE__{} = drawer, offer, true)
      when is_integer(offer) and offer > 0 do
    %{drawer | offer: offer, filter_offer: offer, query_active?: true}
  end

  def set_query_active(%__MODULE__{} = drawer, offer, false)
      when is_integer(offer) and offer > 0 do
    %{drawer | offer: offer, filter_offer: nil, query_active?: false}
  end

  @doc "Clears the query string and deactivates query focus."
  @spec clear_query(t(), pos_integer()) :: t()
  def clear_query(
        %__MODULE__{query: "", query_active?: false, filter_offer: nil} = drawer,
        _offer
      ),
      do: drawer

  def clear_query(%__MODULE__{} = drawer, offer) when is_integer(offer) and offer > 0 do
    rows = apply_filters(drawer.all_rows, drawer.filter, "")
    selected = keep_selection(rows, drawer.selected)

    %{
      drawer
      | offer: offer,
        filter_offer: nil,
        query: "",
        query_active?: false,
        rows: rows,
        selected: selected
    }
  end

  @doc "Moves selection one row up or down."
  @spec move(t(), :next | :previous) :: t()
  def move(%__MODULE__{rows: []} = drawer, _direction), do: drawer

  def move(%__MODULE__{rows: rows, selected: selected} = drawer, direction),
    do: %{drawer | selected: GroupedDrawer.move_selection(rows, selected, direction)}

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

  @doc "Returns `{total, installing, updates, installed}` counts across all known tools."
  @spec counts(t()) ::
          {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()}
  def counts(%__MODULE__{all_rows: all_rows}) do
    installing = Enum.count(all_rows, &(&1.group == :installing))
    updates = Enum.count(all_rows, &(&1.group == :update_available))
    installed = Enum.count(all_rows, &(&1.group in [:installed, :update_available]))
    {length(all_rows), installing, updates, installed}
  end

  @doc "Returns the selected row's numeric wire ID, or `0` when no row is selected."
  @spec selected_id(t()) :: non_neg_integer()
  def selected_id(%__MODULE__{} = drawer) do
    case selected_entry(drawer) do
      %{id: id} -> id
      nil -> 0
    end
  end

  @spec build_rows([map()]) :: [row_entry()]
  defp build_rows(statuses) do
    now = System.monotonic_time(:second)

    statuses
    |> Enum.map(&build_entry(&1, now))
    |> Enum.sort_by(fn entry -> {group_rank(entry.group), String.downcase(entry.title)} end)
    |> assign_wire_ids()
  end

  @spec assign_wire_ids([map()]) :: [row_entry()]
  defp assign_wire_ids(entries) do
    entries
    |> Enum.with_index(1)
    # Even IDs leave strictly ascending odd slots (`id - 1`) for section headers on the wire.
    |> Enum.map(fn {entry, idx} -> Map.put(entry, :id, idx * 2) end)
  end

  @spec group_rank(group()) :: 0 | 1 | 2 | 3 | 4
  defp group_rank(:installing), do: 0
  defp group_rank(:update_available), do: 1
  defp group_rank(:failed), do: 2
  defp group_rank(:installed), do: 3
  defp group_rank(:available), do: 4

  @spec build_entry(map(), integer()) :: map()
  defp build_entry(%{recipe: recipe, status: :installing} = item, now) do
    stage = Map.get(item, :install_stage) || :installing
    started_at = Map.get(item, :install_started_at)
    languages = format_languages(recipe.languages)
    elapsed = elapsed_suffix(started_at, now)

    %{
      name: recipe.name,
      label: recipe.label,
      group: :installing,
      status: :installing,
      install_stage: stage,
      installed_version: nil,
      latest_version: nil,
      languages: languages,
      description: recipe.description,
      glyph: :working,
      tone: :muted,
      edge_mark?: false,
      title: recipe.label,
      subtitle: join_parts([languages, recipe.description, elapsed]),
      meta: stage_word(stage),
      actions: [{"Output", "show_output"}]
    }
  end

  defp build_entry(%{recipe: recipe, status: :update_available} = item, _now) do
    installed_ver = item.installed_version
    latest_ver = latest_update_version(recipe.name, item)
    languages = format_languages(recipe.languages)
    meta = format_update_meta(installed_ver, latest_ver)

    %{
      name: recipe.name,
      label: recipe.label,
      group: :update_available,
      status: :update_available,
      install_stage: nil,
      installed_version: installed_ver,
      latest_version: latest_ver,
      languages: languages,
      description: recipe.description,
      glyph: :warning,
      tone: :warning,
      edge_mark?: false,
      title: recipe.label,
      subtitle: join_parts([languages, recipe.description]),
      meta: meta,
      actions: [{"Update", "update_tool"}, {"Uninstall", "uninstall_tool"}]
    }
  end

  defp build_entry(%{recipe: recipe, status: :failed} = item, _now) do
    languages = format_languages(recipe.languages)
    reason = Map.get(item, :error_reason) || "install failed"

    %{
      name: recipe.name,
      label: recipe.label,
      group: :failed,
      status: :failed,
      install_stage: :failed,
      installed_version: nil,
      latest_version: nil,
      languages: languages,
      description: recipe.description,
      glyph: :failed,
      tone: :error,
      edge_mark?: true,
      title: recipe.label,
      subtitle: join_parts([languages, reason]),
      meta: "Failed",
      actions: [{"Retry", "retry_tool"}, {"Output", "show_output"}]
    }
  end

  defp build_entry(%{recipe: recipe, status: :installed} = item, _now) do
    languages = format_languages(recipe.languages)
    version = format_version(item.installed_version)

    %{
      name: recipe.name,
      label: recipe.label,
      group: :installed,
      status: :installed,
      install_stage: nil,
      installed_version: item.installed_version,
      latest_version: nil,
      languages: languages,
      description: recipe.description,
      glyph: :done,
      tone: :success,
      edge_mark?: false,
      title: recipe.label,
      subtitle: join_parts([languages, recipe.description]),
      meta: version,
      actions: [{"Uninstall", "uninstall_tool"}]
    }
  end

  defp build_entry(%{recipe: recipe} = _item, _now) do
    languages = format_languages(recipe.languages)

    %{
      name: recipe.name,
      label: recipe.label,
      group: :available,
      status: :not_installed,
      install_stage: nil,
      installed_version: nil,
      latest_version: nil,
      languages: languages,
      description: recipe.description,
      glyph: :hint,
      tone: :muted,
      edge_mark?: false,
      title: recipe.label,
      subtitle: join_parts([languages, recipe.description]),
      meta: "available",
      actions: [{"Install", "install_tool"}]
    }
  end

  @spec latest_update_version(atom(), map()) :: String.t() | nil
  defp latest_update_version(name, item) do
    case Map.get(item, :latest_version) do
      ver when is_binary(ver) and ver != "" ->
        ver

      _ ->
        try do
          case ToolManager.available_update(name) do
            {_current, latest} -> latest
            nil -> nil
          end
        rescue
          ArgumentError -> nil
        end
    end
  end

  @spec format_update_meta(String.t() | nil, String.t() | nil) :: String.t()
  defp format_update_meta(installed, latest) when is_binary(installed) and is_binary(latest),
    do: "#{format_version(installed)} → #{format_version(latest)}"

  defp format_update_meta(installed, _latest), do: format_version(installed)

  @spec format_version(String.t() | nil) :: String.t()
  defp format_version(nil), do: "installed"
  defp format_version(""), do: "installed"
  defp format_version("v" <> _ = version), do: version
  defp format_version(version), do: "v#{version}"

  @spec format_languages([atom()]) :: String.t()
  defp format_languages(languages), do: Enum.map_join(languages, ", ", &Atom.to_string/1)

  @spec elapsed_suffix(integer() | nil, integer()) :: String.t() | nil
  defp elapsed_suffix(started_at, now) when is_integer(started_at) and now >= started_at do
    "#{now - started_at}s elapsed"
  end

  defp elapsed_suffix(_started_at, _now), do: nil

  @spec join_parts([String.t() | nil]) :: String.t()
  defp join_parts(parts) do
    parts
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  @spec stage_word(atom()) :: String.t()
  defp stage_word(:downloading), do: "Downloading"
  defp stage_word(:extracting), do: "Extracting"
  defp stage_word(:verifying), do: "Verifying"
  defp stage_word(:linking), do: "Linking"
  defp stage_word(:compiling), do: "Compiling"
  defp stage_word(:resolving), do: "Resolving"
  defp stage_word(:installing), do: "Installing"
  defp stage_word(stage) when is_atom(stage), do: stage |> Atom.to_string() |> String.capitalize()

  @spec apply_filters([row_entry()], filter(), String.t()) :: [row_entry()]
  defp apply_filters(rows, filter, query) do
    rows
    |> filter_by_pill(filter)
    |> filter_by_query(query)
  end

  @spec filter_by_pill([row_entry()], filter()) :: [row_entry()]
  defp filter_by_pill(rows, :all), do: rows
  defp filter_by_pill(rows, :installing), do: Enum.filter(rows, &(&1.group == :installing))
  defp filter_by_pill(rows, :updates), do: Enum.filter(rows, &(&1.group == :update_available))

  defp filter_by_pill(rows, :installed),
    do: Enum.filter(rows, &(&1.group in [:installed, :update_available]))

  @spec filter_by_query([row_entry()], String.t()) :: [row_entry()]
  defp filter_by_query(rows, query) do
    needle = query |> String.trim() |> String.downcase()

    if needle == "" do
      rows
    else
      Enum.filter(rows, fn row ->
        haystack =
          [
            row.title,
            Atom.to_string(row.name),
            row.meta,
            row.subtitle,
            row.languages,
            row.description
          ]
          |> Enum.join(" ")
          |> String.downcase()

        String.contains?(haystack, needle)
      end)
    end
  end

  @spec keep_selection([row_entry()], atom() | nil) :: atom() | nil
  defp keep_selection([], _selected), do: nil

  defp keep_selection(rows, selected) do
    if Enum.any?(rows, &(&1.name == selected)) do
      selected
    else
      hd(rows).name
    end
  end
end
