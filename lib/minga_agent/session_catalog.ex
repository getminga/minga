defmodule MingaAgent.SessionCatalog do
  @moduledoc """
  Evented ETS catalog for saved agent session metadata (ADR-0013 Decision 2).

  Separates bounded session metadata (used by the Sessions sidebar and `SPC '` / `SPC a a` quick switchers) from multi-megabyte JSON transcript blobs on disk. Each tracked sessions directory is stored as a single atomic ETS row `{dir, {epoch, rev}, %{sessions: sessions, recoverable: recoverable}}` in a `:protected` table with `read_concurrency: true`.

  Readers never block on the GenServer: `version/2` reads only `{epoch, rev}` via `:ets.lookup_element/4`, while `snapshot/2` and `recoverable_snapshot/2` read the version and bounded entry list atomically via `:ets.lookup/2`. A fresh non-zero 64-bit random `epoch` is minted in `init/1` so a supervisor or VM restart never collides with cached `{epoch, 1}` pairs.

  Writes follow write-before-notify: `MingaAgent.SessionStore` commits durably to disk first, then passes pre-extracted in-memory metadata here. Per-file `{mtime, size, inode}` stamps live in GenServer state (no `:ets.match_object` scans) so unchanged files are never re-read and same-second atomic replacements with identical byte size are caught by inode.
  """

  use GenServer

  alias Minga.Events
  alias MingaAgent.SessionCatalog.ChangedEvent
  alias MingaAgent.SessionStore

  @default_table __MODULE__

  @typedoc "Epoch and monotonic revision identifying a published catalog snapshot."
  @type version :: {pos_integer(), non_neg_integer()}

  @typedoc "Sorted bounded metadata lists stored atomically for one sessions directory."
  @type payload :: %{
          sessions: [SessionStore.session_meta()],
          recoverable: [SessionStore.recovery_entry()]
        }

  @typedoc "Bounded metadata pair for a single session record file."
  @type catalog_entry :: {SessionStore.session_meta() | nil, SessionStore.recovery_entry() | nil}

  @typedoc "Options for starting or addressing a `SessionCatalog` instance."
  @type option ::
          {:name, atom()}
          | {:server, GenServer.server()}
          | {:table, atom()}
          | {:events_registry, Events.registry()}
          | {:read_entry, (String.t(), integer() -> catalog_entry())}
          | {:default_dirs, [String.t() | nil]}

  @typep stamp :: {integer(), non_neg_integer(), non_neg_integer()}
  @typep file_entry ::
           {stamp(), SessionStore.session_meta() | nil, SessionStore.recovery_entry() | nil}
  @typep dir_state :: %{
           rev: non_neg_integer(),
           files: %{String.t() => file_entry()},
           payload: payload()
         }
  @typep state :: %{
           table: atom(),
           epoch: pos_integer(),
           events_registry: Events.registry(),
           read_entry: (String.t(), integer() -> catalog_entry()),
           default_dirs: [String.t() | nil],
           dirs: %{String.t() => dir_state()}
         }

  @doc "Starts the session catalog GenServer and allocates a fresh non-zero 64-bit random `epoch`."
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Returns true when the target catalog process and ETS table are live."
  @spec running?([option()]) :: boolean()
  def running?(opts \\ []) do
    server = server(opts)
    table = table(opts)

    pid =
      case server do
        p when is_pid(p) -> p
        name when is_atom(name) -> Process.whereis(name)
        _other -> nil
      end

    is_pid(pid) and Process.alive?(pid) and :ets.whereis(table) != :undefined
  end

  @doc "Returns only `{epoch, rev}` for `config_dir` via `:ets.lookup_element/4`, or `nil` when absent."
  @spec version(String.t() | nil, [option()]) :: version() | nil
  def version(config_dir \\ nil, opts \\ []) do
    dir = normalize_dir(config_dir)
    :ets.lookup_element(table(opts), dir, 2, nil)
  rescue
    ArgumentError -> nil
  end

  @doc "Returns `{version, sessions}` atomically from a single `:ets.lookup/2`, with zero disk I/O."
  @spec snapshot(String.t() | nil, [option()]) :: {version() | nil, [SessionStore.session_meta()]}
  def snapshot(config_dir \\ nil, opts \\ []) do
    dir = normalize_dir(config_dir)

    case :ets.lookup(table(opts), dir) do
      [{^dir, ver, %{sessions: sessions}}] -> {ver, sessions}
      [] -> {nil, []}
    end
  rescue
    ArgumentError -> {nil, []}
  end

  @doc "Returns `{version, recoverable}` atomically from a single `:ets.lookup/2`, with zero disk I/O."
  @spec recoverable_snapshot(String.t() | nil, [option()]) ::
          {version() | nil, [SessionStore.recovery_entry()]}
  def recoverable_snapshot(config_dir \\ nil, opts \\ []) do
    dir = normalize_dir(config_dir)

    case :ets.lookup(table(opts), dir) do
      [{^dir, ver, %{recoverable: recoverable}}] -> {ver, recoverable}
      [] -> {nil, []}
    end
  rescue
    ArgumentError -> {nil, []}
  end

  @doc """
  Reconciles `config_dir` against disk by raw `{mtime, size, inode}` stat tuples.

  Unchanged files are never re-read or JSON-decoded. Publishes a new atomic ETS row and broadcasts `:session_catalog_changed` only when visible metadata or recovery entries changed.
  """
  @spec reconcile(String.t() | nil, [option()]) :: {version(), payload()}
  def reconcile(config_dir \\ nil, opts \\ []) do
    dir = normalize_dir(config_dir)
    GenServer.call(server(opts), {:reconcile, dir}, :infinity)
  end

  @doc """
  Records pre-extracted metadata for a durably committed session file without re-reading JSON from disk.

  Updates the atomic ETS row and broadcasts `:session_catalog_changed` only when visible metadata or recovery entries changed. If `path`'s directory has not been reconciled yet, sibling files are reconciled once while `path` itself uses the supplied in-memory entry.
  """
  @spec notify_file_changed(String.t(), catalog_entry(), [option()]) :: :ok
  def notify_file_changed(path, {meta, recovery}, opts \\ []) when is_binary(path) do
    if running?(opts) do
      GenServer.call(
        server(opts),
        {:file_changed, Path.expand(path), {meta, recovery}},
        :infinity
      )
    else
      :ok
    end
  end

  @doc "Refreshes the cached `{mtime, size, inode}` stamp for a tracked file after a draft-only write that did not change catalog metadata."
  @spec refresh_stamp(String.t(), [option()]) :: :ok
  def refresh_stamp(path, opts \\ []) when is_binary(path) do
    if running?(opts) do
      GenServer.call(server(opts), {:refresh_stamp, Path.expand(path)}, :infinity)
    else
      :ok
    end
  end

  @doc "Removes a durably deleted session file from its directory catalog, bumping revision and broadcasting if it was listed."
  @spec notify_file_deleted(String.t(), [option()]) :: :ok
  def notify_file_deleted(path, opts \\ []) when is_binary(path) do
    if running?(opts) do
      GenServer.call(server(opts), {:file_deleted, Path.expand(path)}, :infinity)
    else
      :ok
    end
  end

  @doc "Returns the normalized sessions directory key used for ETS rows and events."
  @spec normalize_dir(String.t() | nil) :: String.t()
  def normalize_dir(config_dir) do
    base =
      config_dir ||
        System.get_env("XDG_CONFIG_HOME") ||
        Path.join(System.user_home!(), ".config")

    [base, "minga", "agent", "sessions"]
    |> Path.join()
    |> Path.expand()
  end

  # ── Server ─────────────────────────────────────────────────────────────────

  @impl true
  @spec init([option()]) :: {:ok, state(), {:continue, :reconcile_default_dirs}}
  def init(opts) do
    table_name = table(opts)
    table = :ets.new(table_name, [:set, :protected, :named_table, read_concurrency: true])

    state = %{
      table: table,
      epoch: generate_epoch(),
      events_registry: Keyword.get(opts, :events_registry, Events.default_registry()),
      read_entry: Keyword.get(opts, :read_entry, &SessionStore.read_catalog_entry/2),
      default_dirs: Keyword.get(opts, :default_dirs, [nil]),
      dirs: %{}
    }

    # Reconcile off the render path after init/1 returns so restarts repopulate ETS and wake open sidebars.
    {:ok, state, {:continue, :reconcile_default_dirs}}
  end

  @impl true
  def handle_continue(:reconcile_default_dirs, state) do
    state =
      Enum.reduce(state.default_dirs, state, fn config_dir, acc ->
        {next_state, _result} = reconcile_dir(acc, normalize_dir(config_dir), %{})
        next_state
      end)

    {:noreply, state}
  end

  @impl true
  def handle_call({:reconcile, dir}, _from, state) do
    {state, result} = reconcile_dir(state, dir, %{})
    {:reply, result, state}
  end

  def handle_call({:file_changed, path, entry}, _from, state) do
    {:reply, :ok, apply_file_changed(state, path, entry)}
  end

  def handle_call({:refresh_stamp, path}, _from, state) do
    {:reply, :ok, apply_refresh_stamp(state, path)}
  end

  def handle_call({:file_deleted, path}, _from, state) do
    {:reply, :ok, apply_file_deleted(state, path)}
  end

  # ── Internal ───────────────────────────────────────────────────────────────

  @spec reconcile_dir(state(), String.t(), %{String.t() => file_entry()}) ::
          {state(), {version(), payload()}}
  defp reconcile_dir(state, dir, seed) do
    dir_state = Map.get(state.dirs, dir)
    prev_files = if dir_state, do: dir_state.files, else: %{}
    next_files = scan_dir_files(dir, prev_files, seed, state.read_entry)

    cond do
      dir_state == nil and not any_visible?(next_files) ->
        payload = %{sessions: [], recoverable: []}
        :ets.insert(state.table, {dir, {state.epoch, 0}, payload})
        next_dir_state = %{rev: 0, files: next_files, payload: payload}
        {%{state | dirs: Map.put(state.dirs, dir, next_dir_state)}, {{state.epoch, 0}, payload}}

      dir_state != nil and not visible_changed?(prev_files, next_files) ->
        next_dir_state = %{dir_state | files: next_files}
        state = %{state | dirs: Map.put(state.dirs, dir, next_dir_state)}
        {state, {{state.epoch, dir_state.rev}, dir_state.payload}}

      true ->
        base_rev = if dir_state, do: dir_state.rev, else: 0
        publish_dir(state, dir, base_rev, next_files)
    end
  end

  @spec scan_dir_files(
          String.t(),
          %{String.t() => file_entry()},
          %{String.t() => file_entry()},
          (String.t(), integer() -> catalog_entry())
        ) :: %{String.t() => file_entry()}
  defp scan_dir_files(dir, prev_files, seed, read_entry) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&session_filename?/1)
        |> Enum.reduce(%{}, &put_reconciled_file(&2, dir, &1, prev_files, seed, read_entry))

      {:error, _reason} ->
        %{}
    end
  end

  @spec put_reconciled_file(
          %{String.t() => file_entry()},
          String.t(),
          String.t(),
          %{String.t() => file_entry()},
          %{String.t() => file_entry()},
          (String.t(), integer() -> catalog_entry())
        ) :: %{String.t() => file_entry()}
  defp put_reconciled_file(acc, dir, filename, prev_files, seed, read_entry) do
    case reconcile_file(dir, filename, prev_files, seed, read_entry) do
      nil -> acc
      entry -> Map.put(acc, filename, entry)
    end
  end

  @spec reconcile_file(
          String.t(),
          String.t(),
          %{String.t() => file_entry()},
          %{String.t() => file_entry()},
          (String.t(), integer() -> catalog_entry())
        ) :: file_entry() | nil
  defp reconcile_file(dir, filename, prev_files, seed, read_entry) do
    path = Path.join(dir, filename)

    case file_stamp(path) do
      {:ok, stamp} -> resolve_file_entry(path, filename, stamp, prev_files, seed, read_entry)
      {:error, _reason} -> nil
    end
  end

  @spec resolve_file_entry(
          String.t(),
          String.t(),
          stamp(),
          %{String.t() => file_entry()},
          %{String.t() => file_entry()},
          (String.t(), integer() -> catalog_entry())
        ) :: file_entry()
  defp resolve_file_entry(
         path,
         filename,
         {mtime, _size, _inode} = stamp,
         prev_files,
         seed,
         read_entry
       ) do
    case {Map.get(seed, filename), Map.get(prev_files, filename)} do
      {{^stamp, _meta, _recovery} = seeded, _prev} ->
        seeded

      {_seed, {^stamp, _meta, _recovery} = cached} ->
        cached

      _changed ->
        {meta, recovery} = read_entry.(path, mtime)
        {stamp, meta, recovery}
    end
  end

  @spec apply_file_changed(state(), String.t(), catalog_entry()) :: state()
  defp apply_file_changed(state, path, {meta, recovery}) do
    dir = Path.dirname(path)
    filename = Path.basename(path)

    case file_stamp(path) do
      {:ok, stamp} ->
        case Map.get(state.dirs, dir) do
          nil ->
            seed = %{filename => {stamp, meta, recovery}}
            {state, _result} = reconcile_dir(state, dir, seed)
            state

          dir_state ->
            update_dir_entry(state, dir, dir_state, filename, {stamp, meta, recovery})
        end

      {:error, :enoent} ->
        apply_file_deleted(state, path)

      {:error, _reason} ->
        state
    end
  end

  @spec update_dir_entry(state(), String.t(), dir_state(), String.t(), file_entry()) :: state()
  defp update_dir_entry(state, dir, dir_state, filename, entry) do
    prev = Map.get(dir_state.files, filename)
    files = Map.put(dir_state.files, filename, entry)

    if visible_entry(prev) == visible_entry(entry) do
      next_dir_state = %{dir_state | files: files}
      %{state | dirs: Map.put(state.dirs, dir, next_dir_state)}
    else
      {state, _result} = publish_dir(state, dir, dir_state.rev, files)
      state
    end
  end

  @spec apply_refresh_stamp(state(), String.t()) :: state()
  defp apply_refresh_stamp(state, path) do
    dir = Path.dirname(path)
    filename = Path.basename(path)

    with %{} = dir_state <- Map.get(state.dirs, dir),
         {_old_stamp, meta, recovery} <- Map.get(dir_state.files, filename),
         {:ok, {mtime, _size, _inode} = stamp} <- file_stamp(path) do
      updated_recovery = refresh_draft_timestamp(recovery, mtime)
      update_dir_entry(state, dir, dir_state, filename, {stamp, meta, updated_recovery})
    else
      _other -> state
    end
  end

  @spec refresh_draft_timestamp(SessionStore.recovery_entry() | nil, integer()) ::
          SessionStore.recovery_entry() | nil
  defp refresh_draft_timestamp({:draft_only, id, old_ts} = recovery, mtime) do
    case DateTime.from_unix(mtime) do
      {:ok, time} ->
        new_ts = DateTime.to_iso8601(time)
        if new_ts == old_ts, do: recovery, else: {:draft_only, id, new_ts}

      _other ->
        recovery
    end
  end

  defp refresh_draft_timestamp(recovery, _mtime), do: recovery

  @spec apply_file_deleted(state(), String.t()) :: state()
  defp apply_file_deleted(state, path) do
    dir = Path.dirname(path)
    filename = Path.basename(path)

    with %{} = dir_state <- Map.get(state.dirs, dir),
         {removed, files} when is_tuple(removed) <- Map.pop(dir_state.files, filename) do
      commit_file_deletion(state, dir, dir_state, removed, files)
    else
      _other -> state
    end
  end

  @spec commit_file_deletion(state(), String.t(), dir_state(), file_entry(), %{
          String.t() => file_entry()
        }) :: state()
  defp commit_file_deletion(state, dir, dir_state, removed, files) do
    if visible_entry(removed) == nil do
      %{state | dirs: Map.put(state.dirs, dir, %{dir_state | files: files})}
    else
      {state, _result} = publish_dir(state, dir, dir_state.rev, files)
      state
    end
  end

  @spec publish_dir(state(), String.t(), non_neg_integer(), %{String.t() => file_entry()}) ::
          {state(), {version(), payload()}}
  defp publish_dir(state, dir, prev_rev, files) do
    rev = prev_rev + 1
    version = {state.epoch, rev}
    payload = build_payload(files)

    :ets.insert(state.table, {dir, version, payload})

    event = %ChangedEvent{dir: dir, epoch: state.epoch, revision: rev}
    Events.broadcast(:session_catalog_changed, event, state.events_registry)

    dir_state = %{rev: rev, files: files, payload: payload}
    {%{state | dirs: Map.put(state.dirs, dir, dir_state)}, {version, payload}}
  end

  @spec build_payload(%{String.t() => file_entry()}) :: payload()
  defp build_payload(files) do
    {sessions, recoverable} =
      Enum.reduce(files, {[], []}, fn {_name, {_stamp, meta, recovery}}, {sess_acc, rec_acc} ->
        sess_acc = if meta, do: [meta | sess_acc], else: sess_acc
        rec_acc = if recovery, do: [recovery | rec_acc], else: rec_acc
        {sess_acc, rec_acc}
      end)

    %{
      sessions: Enum.sort_by(sessions, & &1.last_message_at, :desc),
      recoverable: Enum.sort_by(recoverable, &recovery_timestamp/1, :desc)
    }
  end

  @spec recovery_timestamp(SessionStore.recovery_entry()) :: String.t()
  defp recovery_timestamp({:conversation, meta}), do: meta.last_message_at
  defp recovery_timestamp({:draft_only, _id, timestamp}), do: timestamp

  @spec visible_entry(file_entry() | nil) :: catalog_entry() | nil
  defp visible_entry(nil), do: nil
  defp visible_entry({_stamp, nil, nil}), do: nil
  defp visible_entry({_stamp, meta, recovery}), do: {meta, recovery}

  @spec any_visible?(%{String.t() => file_entry()}) :: boolean()
  defp any_visible?(files) do
    Enum.any?(files, fn {_name, entry} -> visible_entry(entry) != nil end)
  end

  @spec visible_changed?(%{String.t() => file_entry()}, %{String.t() => file_entry()}) ::
          boolean()
  defp visible_changed?(prev_files, next_files) do
    prev_visible =
      for {name, entry} <- prev_files, vis = visible_entry(entry), vis != nil, into: %{} do
        {name, vis}
      end

    next_visible =
      for {name, entry} <- next_files, vis = visible_entry(entry), vis != nil, into: %{} do
        {name, vis}
      end

    prev_visible != next_visible
  end

  @spec session_filename?(String.t()) :: boolean()
  defp session_filename?(name) do
    String.ends_with?(name, ".json") and not String.ends_with?(name, ".tmp")
  end

  @spec file_stamp(String.t()) :: {:ok, stamp()} | {:error, term()}
  defp file_stamp(path) do
    case :file.read_file_info(String.to_charlist(path), [:raw, time: :posix]) do
      {:ok, info} ->
        stat = File.Stat.from_record(info)
        {:ok, {stat.mtime, stat.size, stat.inode}}

      {:error, _reason} = error ->
        error
    end
  end

  @spec generate_epoch() :: pos_integer()
  defp generate_epoch do
    case :crypto.strong_rand_bytes(8) do
      <<0::64>> -> generate_epoch()
      <<epoch::unsigned-big-integer-size(64)>> -> epoch
    end
  end

  @spec server([option()]) :: GenServer.server()
  defp server(opts), do: Keyword.get(opts, :server, Keyword.get(opts, :name, __MODULE__))

  @spec table([option()]) :: atom()
  defp table(opts) do
    case Keyword.get(opts, :table) do
      name when is_atom(name) and not is_nil(name) -> name
      _other -> default_table_name(Keyword.get(opts, :server, Keyword.get(opts, :name)))
    end
  end

  @spec default_table_name(term()) :: atom()
  defp default_table_name(name) when is_atom(name) and not is_nil(name), do: name
  defp default_table_name(_other), do: @default_table
end
