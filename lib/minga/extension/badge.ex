defmodule Minga.Extension.Badge do
  @moduledoc """
  Single-writer GenServer owning `:protected` ETS registries for extension-owned decorations on file tree entries and tabs.

  Extensions decorate file tree entries by path with either a small badge (colored dot, short text) or a semantic `level` (a 0..4 familiarity/heat bucket the frontend maps to a theme tint), and tabs by buffer PID. Multiple extensions decorating the same path compose by taking the maximum level.

  Each table stores a single atomic `:snapshot` row carrying `{epoch, rev}` with a fresh non-zero 64-bit random `epoch` allocated in `init/1`. Callers check `version/0` or `version/1` in `O(1)` via `:ets.lookup_element/4` without copying badge payloads. Every state change commits ETS before broadcasting `:extension_badges_changed` on `Minga.Events`.
  """

  use GenServer

  alias Minga.Events
  alias Minga.Extension.ContributionCleanup

  @file_table __MODULE__
  @tab_table Module.concat(__MODULE__, Tabs)

  @typedoc "Animation hint for badges."
  @type animation :: :static | :pulse

  @typedoc "Semantic decoration level (familiarity/heat bucket); frontend maps to a theme tint."
  @type level :: 0..4

  @typedoc "Monotonic store version carrying a fresh non-zero 64-bit random epoch and revision."
  @type version :: {pos_integer(), pos_integer()}

  @typedoc "A file tree decoration entry (badge and/or semantic level)."
  @type file_badge :: %{
          extension: atom(),
          path: String.t(),
          color: non_neg_integer(),
          text: String.t(),
          animation: animation(),
          level: level() | nil
        }

  @typedoc "A tab badge entry."
  @type tab_badge :: %{
          extension: atom(),
          buffer: pid(),
          color: non_neg_integer()
        }

  @type table :: atom()

  @typep file_key :: {atom(), String.t()}
  @typep tab_key :: {atom(), pid()}

  @typep state :: %{
           file_table: table(),
           tab_table: table(),
           epoch: pos_integer(),
           rev: pos_integer(),
           file_entries: %{file_key() => file_badge()},
           file_levels: %{String.t() => level()},
           tab_entries: %{tab_key() => tab_badge()},
           events_registry: Events.registry()
         }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc false
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :worker}
  end

  @doc "Returns the current `{epoch, rev}` version in `O(1)` without copying badge entries, or `nil` when unavailable."
  @spec version() :: version() | nil
  @spec version(table()) :: version() | nil
  def version(table \\ @file_table) do
    :ets.lookup_element(table, :snapshot, 2, nil)
  rescue
    ArgumentError -> nil
  end

  @spec set_file(atom(), String.t(), keyword()) :: :ok
  @spec set_file(table(), atom(), String.t(), keyword()) :: :ok
  def set_file(extension_name, path, opts \\ []),
    do: set_file(@file_table, extension_name, path, opts)

  def set_file(file_table, extension_name, path, opts)
      when is_atom(extension_name) and is_binary(path) do
    abs_path = Path.expand(path)

    entry = %{
      extension: extension_name,
      path: abs_path,
      color: Keyword.get(opts, :color, 0x51AFEF),
      text: Keyword.get(opts, :text, ""),
      animation: Keyword.get(opts, :animation, :static),
      level: normalize_level(Keyword.get(opts, :level))
    }

    GenServer.call(file_table, {:set_file, {extension_name, abs_path}, entry})
  end

  @spec set_tab(atom(), pid(), keyword()) :: :ok
  @spec set_tab(table(), atom(), pid(), keyword()) :: :ok
  def set_tab(extension_name, buffer_pid, opts \\ []),
    do: set_tab(@tab_table, extension_name, buffer_pid, opts)

  def set_tab(tab_table, extension_name, buffer_pid, opts)
      when is_atom(extension_name) and is_pid(buffer_pid) do
    entry = %{
      extension: extension_name,
      buffer: buffer_pid,
      color: Keyword.get(opts, :color, 0x51AFEF)
    }

    GenServer.call(
      server_for_tab_table(tab_table),
      {:set_tab, {extension_name, buffer_pid}, entry}
    )
  end

  @spec remove_file(atom(), String.t()) :: :ok
  @spec remove_file(table(), atom(), String.t()) :: :ok
  def remove_file(extension_name, path), do: remove_file(@file_table, extension_name, path)

  def remove_file(file_table, extension_name, path) when is_atom(extension_name) do
    GenServer.call(file_table, {:remove_file, {extension_name, Path.expand(path)}})
  end

  @spec remove_tab(atom(), pid()) :: :ok
  @spec remove_tab(table(), atom(), pid()) :: :ok
  def remove_tab(extension_name, buffer_pid),
    do: remove_tab(@tab_table, extension_name, buffer_pid)

  def remove_tab(tab_table, extension_name, buffer_pid) when is_atom(extension_name) do
    GenServer.call(server_for_tab_table(tab_table), {:remove_tab, {extension_name, buffer_pid}})
  end

  @spec badges_for_path(String.t()) :: [file_badge()]
  @spec badges_for_path(table(), String.t()) :: [file_badge()]
  def badges_for_path(path), do: badges_for_path(@file_table, path)

  def badges_for_path(file_table, path) when is_binary(path) do
    abs_path = Path.expand(path)

    file_table
    |> read_entries()
    |> Enum.reduce([], fn {_key, entry}, acc ->
      if entry.path == abs_path, do: [entry | acc], else: acc
    end)
  end

  @spec badges_for_buffer(pid()) :: [tab_badge()]
  @spec badges_for_buffer(table(), pid()) :: [tab_badge()]
  def badges_for_buffer(buffer_pid), do: badges_for_buffer(@tab_table, buffer_pid)

  def badges_for_buffer(tab_table, buffer_pid) when is_pid(buffer_pid) do
    tab_table
    |> read_entries()
    |> Enum.reduce([], fn {_key, entry}, acc ->
      if entry.buffer == buffer_pid, do: [entry | acc], else: acc
    end)
  end

  @spec all_file_badges() :: [file_badge()]
  @spec all_file_badges(table()) :: [file_badge()]
  def all_file_badges, do: all_file_badges(@file_table)

  def all_file_badges(file_table) do
    file_table |> read_entries() |> Map.values()
  end

  @doc """
  Returns a `%{abs_path => level}` map of all file decorations that carry a semantic level, taking the maximum level when several extensions decorate the same path.

  Reads the precomputed map from the atomic ETS snapshot in `O(1)` without scanning entries.
  """
  @spec file_levels_map() :: %{String.t() => level()}
  @spec file_levels_map(table()) :: %{String.t() => level()}
  def file_levels_map, do: file_levels_map(@file_table)

  def file_levels_map(file_table) do
    :ets.lookup_element(file_table, :snapshot, 4, %{})
  rescue
    ArgumentError -> %{}
  end

  @spec all_tab_badges() :: [tab_badge()]
  @spec all_tab_badges(table()) :: [tab_badge()]
  def all_tab_badges, do: all_tab_badges(@tab_table)

  def all_tab_badges(tab_table) do
    tab_table |> read_entries() |> Map.values()
  end

  @spec remove_all(atom()) :: :ok
  @spec remove_all(table(), table(), atom()) :: :ok
  def remove_all(extension_name), do: remove_all(@file_table, @tab_table, extension_name)

  def remove_all(file_table, _tab_table, extension_name) when is_atom(extension_name) do
    if is_pid(Process.whereis(file_table)) do
      GenServer.call(file_table, {:remove_all, extension_name})
    else
      :ok
    end
  end

  @spec unregister_source(ContributionCleanup.contribution_source()) :: :ok
  def unregister_source({:extension, name}) when is_atom(name), do: remove_all(name)
  def unregister_source(_source), do: :ok

  @impl true
  @spec init(keyword()) :: {:ok, state()}
  def init(opts) do
    file_table = Keyword.get(opts, :name, @file_table)
    tab_table = tabs_table(file_table)
    events_registry = Keyword.get(opts, :events_registry, Events.default_registry())
    epoch = new_epoch()

    create_owned_table(file_table)
    create_owned_table(tab_table)
    :ets.insert(file_table, {:snapshot, {epoch, 1}, %{}, %{}})
    :ets.insert(tab_table, {:snapshot, {epoch, 1}, %{}})

    ContributionCleanup.register(:extension_badges, fn source ->
      unregister_source(source)
    end)

    {:ok,
     %{
       file_table: file_table,
       tab_table: tab_table,
       epoch: epoch,
       rev: 1,
       file_entries: %{},
       file_levels: %{},
       tab_entries: %{},
       events_registry: events_registry
     }}
  end

  @impl true
  def handle_call({:set_file, key, entry}, _from, state) do
    if Map.get(state.file_entries, key) == entry do
      {:reply, :ok, state}
    else
      file_entries = Map.put(state.file_entries, key, entry)
      file_levels = compute_file_levels(file_entries)
      {:reply, :ok, commit_file(state, file_entries, file_levels)}
    end
  end

  def handle_call({:remove_file, key}, _from, state) do
    if Map.has_key?(state.file_entries, key) do
      file_entries = Map.delete(state.file_entries, key)
      file_levels = compute_file_levels(file_entries)
      {:reply, :ok, commit_file(state, file_entries, file_levels)}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call({:set_tab, key, entry}, _from, state) do
    if Map.get(state.tab_entries, key) == entry do
      {:reply, :ok, state}
    else
      tab_entries = Map.put(state.tab_entries, key, entry)
      {:reply, :ok, commit_tab(state, tab_entries)}
    end
  end

  def handle_call({:remove_tab, key}, _from, state) do
    if Map.has_key?(state.tab_entries, key) do
      tab_entries = Map.delete(state.tab_entries, key)
      {:reply, :ok, commit_tab(state, tab_entries)}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call({:remove_all, extension_name}, _from, state) do
    file_entries =
      Map.reject(state.file_entries, fn {{ext, _path}, _entry} -> ext == extension_name end)

    tab_entries =
      Map.reject(state.tab_entries, fn {{ext, _pid}, _entry} -> ext == extension_name end)

    file_changed? = map_size(file_entries) != map_size(state.file_entries)
    tab_changed? = map_size(tab_entries) != map_size(state.tab_entries)

    if file_changed? or tab_changed? do
      file_levels =
        if file_changed?, do: compute_file_levels(file_entries), else: state.file_levels

      rev = state.rev + 1
      version = {state.epoch, rev}
      :ets.insert(state.file_table, {:snapshot, version, file_entries, file_levels})
      :ets.insert(state.tab_table, {:snapshot, version, tab_entries})
      broadcast(state.events_registry, version, :all)

      {:reply, :ok,
       %{
         state
         | rev: rev,
           file_entries: file_entries,
           file_levels: file_levels,
           tab_entries: tab_entries
       }}
    else
      {:reply, :ok, state}
    end
  end

  @spec commit_file(state(), %{file_key() => file_badge()}, %{String.t() => level()}) :: state()
  defp commit_file(state, file_entries, file_levels) do
    rev = state.rev + 1
    version = {state.epoch, rev}
    :ets.insert(state.file_table, {:snapshot, version, file_entries, file_levels})
    broadcast(state.events_registry, version, :file)
    %{state | rev: rev, file_entries: file_entries, file_levels: file_levels}
  end

  @spec commit_tab(state(), %{tab_key() => tab_badge()}) :: state()
  defp commit_tab(state, tab_entries) do
    rev = state.rev + 1
    version = {state.epoch, rev}
    :ets.insert(state.tab_table, {:snapshot, version, tab_entries})
    :ets.insert(state.file_table, {:snapshot, version, state.file_entries, state.file_levels})
    broadcast(state.events_registry, version, :tab)
    %{state | rev: rev, tab_entries: tab_entries}
  end

  @spec broadcast(Events.registry(), version(), Events.ExtensionBadgesChangedEvent.scope()) :: :ok
  defp broadcast(events_registry, version, scope) do
    Events.broadcast(
      :extension_badges_changed,
      %Events.ExtensionBadgesChangedEvent{version: version, scope: scope},
      events_registry
    )
  end

  @spec compute_file_levels(%{file_key() => file_badge()}) :: %{String.t() => level()}
  defp compute_file_levels(file_entries) do
    Enum.reduce(file_entries, %{}, fn {_key, entry}, acc ->
      case entry do
        %{path: path, level: level} when level in 0..4 ->
          Map.update(acc, path, level, &max(&1, level))

        _other ->
          acc
      end
    end)
  end

  @spec normalize_level(term()) :: level() | nil
  defp normalize_level(nil), do: nil
  defp normalize_level(level) when level in 0..4, do: level
  defp normalize_level(_level), do: nil

  @spec read_entries(table()) :: map()
  defp read_entries(table) do
    :ets.lookup_element(table, :snapshot, 3, %{})
  rescue
    ArgumentError -> %{}
  end

  @spec tabs_table(table()) :: table()
  defp tabs_table(@file_table), do: @tab_table
  defp tabs_table(table), do: Module.concat(table, Tabs)

  @spec server_for_tab_table(table()) :: pid() | table()
  defp server_for_tab_table(@tab_table), do: @file_table

  defp server_for_tab_table(tab_table) do
    case :ets.info(tab_table, :owner) do
      pid when is_pid(pid) -> pid
      _undefined -> tab_table
    end
  end

  @spec create_owned_table(table()) :: :ok
  defp create_owned_table(table) do
    :ets.new(table, [:named_table, :set, :protected, read_concurrency: true])
    :ok
  end

  @spec new_epoch() :: pos_integer()
  defp new_epoch do
    case :crypto.strong_rand_bytes(8) do
      <<0::64>> -> new_epoch()
      <<epoch::64>> -> epoch
    end
  end
end
