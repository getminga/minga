defmodule MingaEditor.Shell.Traditional.ExtensionsDrawer do
  @moduledoc """
  The Extensions bottom drawer's state: configured extensions ordered by install group (Installing, Failed, Installed), active filter, and selected extension identity.

  Selection tracks the extension's atom `name` so background install transitions never jump the highlight to a different extension. When the list contents or active filter change, `offer` advances so `StructuredListEncoder` replaces the resident rows on `surface_id: :install_output` (emitted without `FLAG_CONTIGUOUS_IDS`).
  """

  alias Minga.Extension.BackgroundInstall
  alias Minga.Extension.Entry
  alias Minga.Extension.InstallJob
  alias Minga.Extension.Registry, as: ExtRegistry
  alias Minga.Extension.Supervisor, as: ExtSupervisor
  alias MingaEditor.Shell.Traditional.GroupedDrawer

  @typedoc "Which rows the Extensions drawer shows."
  @type filter :: :all | :installing | :failed

  @typedoc "Logical section ordering inside the drawer."
  @type group :: :installing | :failed | :installed

  @typedoc "One extension row projected into the drawer snapshot."
  @type row_entry :: %{
          id: pos_integer(),
          name: atom(),
          group: group(),
          install_stage: InstallJob.stage() | nil,
          status: atom(),
          version: String.t(),
          source: String.t(),
          glyph: :waiting | :working | :failed | :done,
          tone: :muted | :error | :success,
          edge_mark?: boolean(),
          title: String.t(),
          subtitle: String.t(),
          meta: String.t(),
          actions: [{String.t(), String.t()}]
        }

  @type t :: %__MODULE__{
          offer: pos_integer(),
          filter: filter(),
          selected: atom() | nil,
          empty_selected: non_neg_integer(),
          all_rows: [row_entry()],
          rows: [row_entry()]
        }

  @enforce_keys [:offer]
  defstruct offer: 1,
            filter: :all,
            selected: nil,
            empty_selected: 0,
            all_rows: [],
            rows: []

  @doc "Builds a fresh Extensions drawer snapshot from the extension registry and active install jobs."
  @spec new(pos_integer(), GenServer.server(), [InstallJob.t()]) :: t()
  def new(offer, registry, jobs) when is_integer(offer) and offer > 0 and is_list(jobs) do
    all_rows = build_rows(registry, jobs)
    rows = apply_filter(all_rows, :all)
    selected = rows |> List.first() |> then(&(&1 && &1.name))

    %__MODULE__{
      offer: offer,
      filter: :all,
      selected: selected,
      empty_selected: 0,
      all_rows: all_rows,
      rows: rows
    }
  end

  @doc "Rebuilds rows from updated registry/install state while preserving filter and selection by name."
  @spec refresh(t(), pos_integer(), GenServer.server(), [InstallJob.t()]) :: t()
  def refresh(%__MODULE__{} = drawer, offer, registry, jobs)
      when is_integer(offer) and offer > 0 and is_list(jobs) do
    all_rows = build_rows(registry, jobs)
    rows = apply_filter(all_rows, drawer.filter)
    selected = keep_selection(rows, drawer.selected)

    %{
      drawer
      | offer: offer,
        all_rows: all_rows,
        rows: rows,
        selected: selected,
        empty_selected: clamp_empty(drawer.empty_selected, all_rows)
    }
  end

  @doc "Changes the active filter (`:all`, `:installing`, `:failed`) and bumps `offer`."
  @spec set_filter(t(), pos_integer(), filter()) :: t()
  def set_filter(%__MODULE__{filter: filter} = drawer, _offer, filter), do: drawer

  def set_filter(%__MODULE__{} = drawer, offer, filter)
      when filter in [:all, :installing, :failed] and is_integer(offer) and offer > 0 do
    rows = apply_filter(drawer.all_rows, filter)
    selected = keep_selection(rows, drawer.selected)
    %{drawer | offer: offer, filter: filter, rows: rows, selected: selected, empty_selected: 0}
  end

  @doc "Cycles the active filter forward: `:all -> :installing -> :failed -> :all`."
  @spec cycle_filter(t(), pos_integer()) :: t()
  def cycle_filter(%__MODULE__{filter: :all} = drawer, offer),
    do: set_filter(drawer, offer, :installing)

  def cycle_filter(%__MODULE__{filter: :installing} = drawer, offer),
    do: set_filter(drawer, offer, :failed)

  def cycle_filter(%__MODULE__{filter: :failed} = drawer, offer),
    do: set_filter(drawer, offer, :all)

  @doc "Moves selection one row (or empty-state action) up or down."
  @spec move(t(), :next | :previous) :: t()
  def move(%__MODULE__{rows: [], all_rows: []} = drawer, direction) do
    next_idx =
      case direction do
        :next -> min(drawer.empty_selected + 1, 1)
        :previous -> max(drawer.empty_selected - 1, 0)
      end

    %{drawer | empty_selected: next_idx}
  end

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

  @doc "Returns the logical extension targets of the two selection-dependent toolbar controls."
  @spec toolbar_targets(t()) :: {atom() | nil, atom() | nil}
  def toolbar_targets(%__MODULE__{} = drawer) do
    case selected_entry(drawer) do
      %{name: name, install_stage: stage, group: group} ->
        {if(stage != nil, do: name), if(group == :failed, do: name)}

      nil ->
        {nil, nil}
    end
  end

  @doc "Returns the visible row entry for `row_id`, or nil."
  @spec entry_by_id(t(), pos_integer()) :: row_entry() | nil
  def entry_by_id(%__MODULE__{rows: rows}, row_id) when is_integer(row_id),
    do: Enum.find(rows, &(&1.id == row_id))

  @doc "Returns `{total, installing, failed}` counts across all configured extensions."
  @spec counts(t()) :: {non_neg_integer(), non_neg_integer(), non_neg_integer()}
  def counts(%__MODULE__{all_rows: all_rows}) do
    installing = Enum.count(all_rows, &(&1.group == :installing))
    failed = Enum.count(all_rows, &(&1.group == :failed))
    {length(all_rows), installing, failed}
  end

  @doc "Returns the selected row's numeric wire ID, or `0` when no row is selected."
  @spec selected_id(t()) :: non_neg_integer()
  def selected_id(%__MODULE__{} = drawer) do
    case selected_entry(drawer) do
      %{id: id} -> id
      nil -> 0
    end
  end

  @spec build_rows(GenServer.server(), [InstallJob.t()]) :: [row_entry()]
  defp build_rows(registry, jobs) do
    versions =
      registry
      |> ExtSupervisor.list_extensions()
      |> Map.new(fn {name, version, status} -> {name, {version, status}} end)

    jobs_by_name = Map.new(jobs, &{&1.name, &1})

    registry
    |> ExtRegistry.in_config_order()
    |> Enum.map(fn {name, entry} ->
      build_entry(
        name,
        entry,
        Map.get(jobs_by_name, name),
        Map.get(versions, name, {"unknown", :stopped})
      )
    end)
    |> Enum.sort_by(&group_rank(&1.group))
    |> Enum.with_index(1)
    # Even IDs leave strictly ascending odd slots (`id - 1`) for section headers on the wire.
    |> Enum.map(fn {entry, idx} -> Map.put(entry, :id, idx * 2) end)
  end

  @spec group_rank(group()) :: 0 | 1 | 2
  defp group_rank(:installing), do: 0
  defp group_rank(:failed), do: 1
  defp group_rank(:installed), do: 2

  @spec build_entry(atom(), Entry.t(), InstallJob.t() | nil, {String.t(), atom()}) :: map()
  defp build_entry(name, entry, %InstallJob{stage: stage} = job, _ver) do
    source = source_label(entry)
    title = Atom.to_string(name)

    cond do
      InstallJob.active?(job) ->
        %{
          name: name,
          group: :installing,
          install_stage: stage,
          status: stage,
          version: "",
          source: source,
          glyph: if(stage == :waiting, do: :waiting, else: :working),
          tone: :muted,
          edge_mark?: false,
          title: title,
          subtitle: source,
          meta: stage_word(stage),
          actions: [{"Output", "output"}]
        }

      stage == :failed ->
        reason = BackgroundInstall.reason_line(job)
        subtitle = if reason == "", do: source, else: reason

        %{
          name: name,
          group: :failed,
          install_stage: :failed,
          status: :failed,
          version: "",
          source: source,
          glyph: :failed,
          tone: :error,
          edge_mark?: true,
          title: title,
          subtitle: subtitle,
          meta: "Failed",
          actions: [{"Retry", "retry_extension"}, {"Output", "output"}]
        }

      true ->
        %{
          name: name,
          group: :installed,
          install_stage: :ready,
          status: :ready,
          version: "Ready",
          source: source,
          glyph: :done,
          tone: :success,
          edge_mark?: false,
          title: title,
          subtitle: "ready · #{source}",
          meta: "Ready",
          actions: prepend_update_action(entry, [{"Output", "output"}, {"Config", "config"}])
        }
    end
  end

  defp build_entry(name, entry, nil, {version, status}) do
    source = source_label(entry)
    version_label = if String.starts_with?(version, "v"), do: version, else: "v#{version}"

    %{
      name: name,
      group: :installed,
      install_stage: nil,
      status: status,
      version: version_label,
      source: source,
      glyph: :done,
      tone: :success,
      edge_mark?: false,
      title: Atom.to_string(name),
      subtitle: if(status == :running, do: "running · #{source}", else: source),
      meta: version_label,
      actions: prepend_update_action(entry, [{"Config", "config"}])
    }
  end

  @spec prepend_update_action(Entry.t(), [{String.t(), String.t()}]) ::
          [{String.t(), String.t()}]
  defp prepend_update_action(%{source: {:module, _module}}, rest), do: rest
  defp prepend_update_action(_entry, rest), do: [{"Update", "update_extension"} | rest]

  @spec stage_word(InstallJob.stage()) :: String.t()
  defp stage_word(:waiting), do: "Waiting"
  defp stage_word(:resolving), do: "Resolving"
  defp stage_word(:downloading), do: "Downloading"
  defp stage_word(:compiling), do: "Compiling"
  defp stage_word(:ready), do: "Ready"
  defp stage_word(:failed), do: "Failed"

  @spec apply_filter([row_entry()], filter()) :: [row_entry()]
  defp apply_filter(rows, :all), do: rows
  defp apply_filter(rows, :installing), do: Enum.filter(rows, &(&1.group == :installing))
  defp apply_filter(rows, :failed), do: Enum.filter(rows, &(&1.group == :failed))

  @spec keep_selection([row_entry()], atom() | nil) :: atom() | nil
  defp keep_selection([], _selected), do: nil

  defp keep_selection(rows, selected) do
    if Enum.any?(rows, &(&1.name == selected)) do
      selected
    else
      hd(rows).name
    end
  end

  @spec clamp_empty(non_neg_integer(), [row_entry()]) :: non_neg_integer()
  defp clamp_empty(_idx, [_ | _]), do: 0
  defp clamp_empty(idx, []), do: min(idx, 1)

  @spec source_label(Entry.t()) :: String.t()
  defp source_label(%{source: {:path, path}}), do: "path · #{path}"
  defp source_label(%{source: {:git, %{url: url}}}), do: "git · #{url}"
  defp source_label(%{source: {:hex, %{package: pkg}}}), do: "hex · #{pkg}"
  defp source_label(%{source: {:module, _module}}), do: "built-in"
  defp source_label(_entry), do: "unknown source"
end
