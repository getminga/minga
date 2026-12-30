defmodule Minga.Project do
  @moduledoc """
  Owns the active explicit directory workspace and its project services.

  Tracks the current workspace root, caches the file list, and persists a
  known-projects list to `~/.config/minga/known-projects` so that `SPC p p`
  works across editor sessions.

  ## State

  * `workspace` — one atomic typed root, relative file inventory, and rebuild status
  * `known_projects` — list of all project roots the user has visited, persisted to disk
  * `recent_files` — per-project list of recently opened files, most recent first, persisted to disk
  * `command_frecency` — command execution timestamps used to rank the empty command palette
  * rebuild PID, monitor, and timer fields — operational discovery lifecycle state

  ## File cache

  The cached file list lives in GenServer state (not ETS). Only one consumer
  (the picker, running inside the Editor process) reads it at a time, so a
  GenServer is simpler and sufficient. Cache rebuilds run in a supervised
  `Task` to keep the GenServer responsive during the shell-out to `fd` or
  `git ls-files`.
  """

  use GenServer

  alias Minga.Command
  alias Minga.Config.Options
  alias Minga.Project.Root
  alias Minga.Project.WorkspaceSnapshot

  defstruct workspace: nil,
            known_projects: [],
            project_visits: %{},
            recent_files: %{},
            frecency_events: %{},
            command_frecency: %{},
            command_frecency_path: nil,
            rebuild_pid: nil,
            rebuild_ref: nil,
            rebuild_timer_ref: nil,
            rebuild_timeout_ms: 30_000,
            file_find_module: Minga.Project.FileFind,
            events_registry: Minga.Events.default_registry(),
            options_server: Options

  @typedoc "Per-project recent files map: project root => list of relative paths (most recent first)."
  @type recent_files_map :: %{String.t() => [String.t()]}

  @typedoc "Per-file access event history (most recent first, unix seconds)."
  @type file_accesses_map :: %{String.t() => [non_neg_integer()]}

  @typedoc "Per-project frecency map: project root => %{relative_path => access_timestamps}."
  @type frecency_events_map :: %{String.t() => file_accesses_map()}

  @typedoc "Per-command execution event history (most recent first, unix seconds)."
  @type command_frecency_map :: %{atom() => [non_neg_integer()]}

  @typedoc "Project GenServer state."
  @type t :: %__MODULE__{
          workspace: WorkspaceSnapshot.t() | nil,
          known_projects: [String.t()],
          project_visits: %{String.t() => non_neg_integer()},
          recent_files: recent_files_map(),
          frecency_events: frecency_events_map(),
          command_frecency: command_frecency_map(),
          command_frecency_path: String.t() | nil,
          rebuild_pid: pid() | nil,
          rebuild_ref: reference() | nil,
          rebuild_timer_ref: reference() | nil,
          rebuild_timeout_ms: pos_integer(),
          file_find_module: module(),
          events_registry: Minga.Events.registry(),
          options_server: Options.server()
        }

  @known_projects_file "known-projects"
  @recent_files_file "recent-files"
  @frecency_file "frecency"
  @command_frecency_file "command-frecency"
  @frecency_events_per_file_limit 10
  @command_frecency_events_limit 20
  @root_cache_table :minga_project_roots

  # ── Client API ──────────────────────────────────────────────────────────────

  @doc "Creates the shared ETS table used by `cached_root/1` for lock-free root reads."
  @spec init_root_cache() :: :ok
  def init_root_cache do
    if :ets.whereis(@root_cache_table) == :undefined do
      :ets.new(@root_cache_table, [:named_table, :set, :public, read_concurrency: true])
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Returns the last published project root without calling the Project process."
  @spec cached_root(GenServer.server()) :: String.t() | nil
  def cached_root(server \\ __MODULE__) do
    case resolve_local_pid(server) do
      pid when is_pid(pid) -> lookup_cached_root(pid)
      nil -> nil
    end
  end

  @spec resolve_local_pid(GenServer.server()) :: pid() | nil
  defp resolve_local_pid(pid) when is_pid(pid), do: pid

  defp resolve_local_pid(server) do
    case GenServer.whereis(server) do
      pid when is_pid(pid) -> pid
      _other -> nil
    end
  end

  @spec lookup_cached_root(pid()) :: String.t() | nil
  defp lookup_cached_root(pid) do
    if (node(pid) != node() or Process.alive?(pid)) and
         :ets.whereis(@root_cache_table) != :undefined do
      case :ets.lookup(@root_cache_table, pid) do
        [{^pid, root, _seq}] -> root
        [] -> nil
      end
    else
      nil
    end
  rescue
    ArgumentError -> nil
  end

  @spec next_root_seq() :: integer()
  defp next_root_seq, do: System.unique_integer([:monotonic])

  @spec clear_cached_root(GenServer.server(), integer()) :: :ok
  defp clear_cached_root(server, seq) do
    case resolve_local_pid(server) do
      pid when is_pid(pid) ->
        init_root_cache()
        put_cached_root_if_newer(pid, nil, seq)

      nil ->
        :ok
    end
  end

  @spec put_cached_root_if_newer(pid(), String.t() | nil, integer()) :: :ok
  defp put_cached_root_if_newer(pid, root, seq) do
    case :ets.lookup(@root_cache_table, pid) do
      [{^pid, _existing, existing_seq}] when existing_seq > seq ->
        :ok

      _absent_or_older ->
        :ets.insert(@root_cache_table, {pid, root, seq})
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Starts the project GenServer.

  `:options_server` supplies project and recent-file history settings. `:command_frecency_path` sets the file for command history, or `nil` to keep it in memory.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Returns the current project root, or nil if none is detected."
  @spec root(GenServer.server()) :: String.t() | nil
  def root(server \\ __MODULE__) do
    GenServer.call(server, :root)
  end

  @doc "Returns the active project root without inventing a cwd fallback."
  @spec resolve_root() :: String.t() | nil
  def resolve_root do
    root()
  catch
    :exit, _ -> nil
  end

  @doc "Returns the explicit directory workspace root used by recursive project features."
  @spec workspace_root(GenServer.server()) :: Root.t() | nil
  def workspace_root(server \\ __MODULE__) do
    GenServer.call(server, :workspace_root)
  end

  @doc "Atomically returns the active typed workspace and its cached inventory state."
  @spec snapshot(GenServer.server()) :: WorkspaceSnapshot.t() | nil
  def snapshot(server \\ __MODULE__) do
    GenServer.call(server, :snapshot)
  end

  @doc """
  Returns whether the cached inventory leaves out the files the workspace's ignore rules name (`.gitignore` and the like), so `list_files_with_ignored/2` would scan wider.
  """
  @spec inventory_skips_ignored?(GenServer.server()) :: boolean()
  def inventory_skips_ignored?(server \\ __MODULE__) do
    case GenServer.call(server, :file_finder) do
      {module, %Root{} = root, _activation_id} ->
        exports?(module, :skips_ignored?, 1) and module.skips_ignored?(root)

      {_module, nil, nil} ->
        false
    end
  end

  @doc """
  Lists the active workspace's files, including the ones its ignore rules name, without touching the cached inventory.

  The scan runs in the caller with the same bounds as discovery, and only for the activation the caller read, so a project switch in between is an error rather than another project's files.
  """
  @spec list_files_with_ignored(GenServer.server(), WorkspaceSnapshot.activation_id()) ::
          Minga.Project.FileFind.result()
  def list_files_with_ignored(server, activation_id) do
    case GenServer.call(server, :file_finder) do
      {module, %Root{} = root, ^activation_id} ->
        if exports?(module, :list_files, 2),
          do: module.list_files(root, include_ignored: true),
          else: {:error, "Ignored files cannot be listed here"}

      {_module, _root, _activation_id} ->
        {:error, "Directory workspace is no longer active"}
    end
  end

  @spec exports?(module(), atom(), arity()) :: boolean()
  defp exports?(module, function, arity),
    do: Code.ensure_loaded?(module) and function_exported?(module, function, arity)

  @doc "Returns the active directory identity without copying its cached inventory."
  @spec workspace_identity(GenServer.server()) ::
          {String.t(), WorkspaceSnapshot.activation_id()} | nil
  def workspace_identity(server \\ __MODULE__) do
    GenServer.call(server, :workspace_identity)
  end

  @doc "Expands a leading `~` to the home directory without normalizing the rest of the path."
  @spec expand_home(String.t()) :: String.t()
  def expand_home("~" <> rest), do: Path.expand("~") <> rest
  def expand_home(path) when is_binary(path), do: path

  @doc "Returns the cached file list for the current project."
  @spec files(GenServer.server()) :: [String.t()]
  def files(server \\ __MODULE__) do
    GenServer.call(server, :files)
  end

  @doc "Returns true when `path` (normalized for leading `./`) is in the cached project inventory."
  @spec known_file?(String.t(), GenServer.server()) :: boolean()
  def known_file?(path, server \\ __MODULE__) when is_binary(path) do
    GenServer.call(server, {:known_file?, path})
  end

  @doc "Returns the list of known project roots."
  @spec known_projects(GenServer.server()) :: [String.t()]
  def known_projects(server \\ __MODULE__) do
    GenServer.call(server, :known_projects)
  end

  @doc "Known projects with their last recorded visit, newest first. Legacy entries have no visit time."
  @spec recent_projects(GenServer.server()) :: [{String.t(), non_neg_integer() | nil}]
  def recent_projects(server \\ __MODULE__), do: GenServer.call(server, :recent_projects)

  @doc """
  Synchronously installs an authorized directory workspace and starts discovery.

  The returned snapshot is installed before this call returns. File discovery
  continues asynchronously and later replaces the inventory in one atomic
  snapshot transition.
  """
  @spec activate(Root.t()) :: {:ok, WorkspaceSnapshot.t()} | {:error, Root.error()}
  def activate(%Root{} = root), do: activate(__MODULE__, root)

  @spec activate(GenServer.server(), Root.t()) ::
          {:ok, WorkspaceSnapshot.t()} | {:error, Root.error()}
  def activate(server, %Root{kind: :directory} = root) do
    GenServer.call(server, {:activate, root, next_root_seq()})
  end

  def activate(_server, %Root{}), do: {:error, :not_a_directory_root}

  @doc "Switches to an explicit directory workspace, triggering one cache rebuild."
  @spec switch(String.t() | Root.t()) :: :ok
  def switch(root), do: switch(__MODULE__, root, [])

  @spec switch(String.t(), keyword()) :: :ok
  def switch(root_path, opts) when is_binary(root_path) and is_list(opts),
    do: switch(__MODULE__, root_path, opts)

  @spec switch(GenServer.server(), String.t() | Root.t()) :: :ok
  def switch(server, root), do: switch(server, root, [])

  @spec switch(GenServer.server(), String.t() | Root.t(), keyword()) :: :ok
  def switch(server, %Root{kind: :directory} = root, _opts) do
    GenServer.cast(server, {:switch, root, next_root_seq()})
  end

  def switch(server, %Root{} = root, _opts) do
    GenServer.cast(server, {:switch_rejected, root.path, :not_a_directory_root})
  end

  def switch(server, root_path, opts) when is_binary(root_path) and is_list(opts) do
    case Root.directory(root_path, opts) do
      {:ok, root} -> GenServer.cast(server, {:switch, root, next_root_seq()})
      {:error, reason} -> GenServer.cast(server, {:switch_rejected, root_path, reason})
    end
  end

  @doc "Closes the active directory workspace and cancels file discovery."
  @spec close(GenServer.server()) :: :ok
  def close(server \\ __MODULE__) do
    seq = next_root_seq()
    clear_cached_root(server, seq)
    GenServer.cast(server, {:close, seq})
  end

  @doc "Invalidates the file cache and triggers a rebuild."
  @spec invalidate(GenServer.server()) :: :ok
  def invalidate(server \\ __MODULE__) do
    GenServer.cast(server, :invalidate)
  end

  @doc "Adds a directory as a known project."
  @spec add(GenServer.server(), String.t()) :: :ok
  def add(server \\ __MODULE__, root_path) when is_binary(root_path) do
    GenServer.cast(server, {:add, root_path})
  end

  @doc "Removes a project from the known-projects list."
  @spec remove(GenServer.server(), String.t()) :: :ok
  def remove(server \\ __MODULE__, root_path) when is_binary(root_path) do
    GenServer.cast(server, {:remove, root_path})
  end

  @doc """
  Records a file as recently opened in the current project.

  The file path should be absolute. It is stored relative to the project root.
  Most recent files appear first. Duplicates are moved to the front.
  No-op if no project root is set or the file is outside the current project.
  """
  @spec record_file(GenServer.server(), String.t()) :: :ok
  def record_file(server \\ __MODULE__, file_path) when is_binary(file_path) do
    GenServer.cast(server, {:record_file, file_path})
  end

  @doc """
  Records a workspace-relative file under its captured project root.

  Unlike `record_file/2`, this does not consult the active workspace. The path
  is re-authorized through the supplied root before that project's recent-file
  and frecency history is updated.
  """
  @spec record_file_for_root(GenServer.server(), Root.t(), String.t()) :: :ok
  def record_file_for_root(server \\ __MODULE__, %Root{kind: :directory} = root, relative_path)
      when is_binary(relative_path) do
    GenServer.cast(server, {:record_file_for_root, root, relative_path})
  end

  @doc "Returns the list of recently opened files for the current project (relative paths, most recent first)."
  @spec recent_files(GenServer.server()) :: [String.t()]
  def recent_files(server \\ __MODULE__) do
    GenServer.call(server, :recent_files)
  end

  @doc "Returns recent paths together with the workspace that owns them."
  @spec recent_file_candidates(GenServer.server()) ::
          {Root.t(), WorkspaceSnapshot.activation_id(), [String.t()]} | nil
  def recent_file_candidates(server), do: GenServer.call(server, :recent_file_candidates)

  @doc """
  Returns the current project's recently opened files with the time of each one's last visit (relative path and Unix seconds, most recent first).

  A file whose visit time is not known has `nil`.
  """
  @spec recent_visits(GenServer.server()) :: [{String.t(), non_neg_integer() | nil}]
  def recent_visits(server \\ __MODULE__) do
    GenServer.call(server, :recent_visits)
  end

  @doc "Returns frecency scores for files in the current project (relative path => score)."
  @spec frecency_scores(GenServer.server()) :: %{String.t() => non_neg_integer()}
  def frecency_scores(server \\ __MODULE__) do
    GenServer.call(server, :frecency_scores)
  end

  @doc "Records a command execution for command palette frecency ranking."
  @spec record_command(GenServer.server(), atom()) :: :ok
  def record_command(server \\ __MODULE__, command_name)

  def record_command(__MODULE__, command_name) when is_atom(command_name) do
    case Process.whereis(__MODULE__) do
      nil ->
        Minga.Log.warning(
          :editor,
          "Command frecency not recorded, Project unavailable: #{command_name}"
        )

        :ok

      _pid ->
        GenServer.cast(__MODULE__, {:record_command, command_name})
    end
  end

  def record_command(server, command_name) when is_atom(command_name) do
    GenServer.cast(server, {:record_command, command_name})
  end

  @doc "Returns frecency scores for command palette commands (command name => score)."
  @spec command_frecency_scores(GenServer.server()) :: %{atom() => non_neg_integer()}
  def command_frecency_scores(server \\ __MODULE__) do
    GenServer.call(server, :command_frecency_scores)
  end

  @doc "Returns true while a background file-cache rebuild is in progress."
  @spec rebuilding?(GenServer.server()) :: boolean()
  def rebuilding?(server \\ __MODULE__) do
    GenServer.call(server, :rebuilding?)
  end

  @doc "Returns the raw command frecency map (command name => timestamp list)."
  @spec command_frecency(GenServer.server()) :: command_frecency_map()
  def command_frecency(server \\ __MODULE__) do
    GenServer.call(server, :command_frecency)
  end

  @doc "Scores a file's access timestamps using frecency decay buckets."
  @spec score_accesses([non_neg_integer()], non_neg_integer()) :: non_neg_integer()
  def score_accesses(timestamps, now_unix) when is_list(timestamps) and is_integer(now_unix) do
    Enum.reduce(timestamps, 0, fn ts, score -> score + bucket_points(now_unix - ts) end)
  end

  # ── GenServer Callbacks ─────────────────────────────────────────────────────

  @impl true
  @spec init(keyword()) :: {:ok, t()}
  def init(opts) do
    # Buffer-open events record recency only when an explicit directory workspace is active.
    # Tests pass subscribe: false to avoid cross-test event contamination.
    events_registry = Keyword.get(opts, :events_registry, Minga.Events.default_registry())

    unless Keyword.get(opts, :subscribe) == false do
      Minga.Events.subscribe(:buffer_opened, events_registry)
    end

    options = Keyword.get(opts, :options_server, Options)
    persist_projects? = Options.get(options, :persist_known_projects)
    persist_files? = Options.get(options, :persist_recent_files)

    known = if persist_projects?, do: load_known_projects(), else: []
    project_visits = if persist_projects?, do: load_project_visits(known), else: %{}
    recent = if persist_files?, do: load_recent_files(), else: %{}
    frecency = if persist_files?, do: load_frecency_events(), else: %{}

    command_frecency_path =
      Keyword.get_lazy(opts, :command_frecency_path, &command_frecency_path/0)

    command_frecency =
      Keyword.get_lazy(opts, :command_frecency, fn ->
        load_command_frecency(command_frecency_path)
      end)

    state = %__MODULE__{
      known_projects: known,
      project_visits: project_visits,
      recent_files: recent,
      frecency_events: frecency,
      command_frecency: command_frecency,
      command_frecency_path: command_frecency_path,
      rebuild_timeout_ms: Keyword.get(opts, :rebuild_timeout_ms, 30_000),
      file_find_module: Keyword.get(opts, :file_find_module, Minga.Project.FileFind),
      events_registry: events_registry,
      options_server: options
    }

    {:ok,
     state
     |> install_startup_workspace(Keyword.get(opts, :startup_directory))
     |> publish_root()}
  end

  @spec install_startup_workspace(t(), String.t() | nil) :: t()
  defp install_startup_workspace(state, nil), do: state

  defp install_startup_workspace(state, path) do
    case Root.directory(path) do
      {:ok, root} ->
        install_workspace(state, root)

      {:error, reason} ->
        Minga.Log.warning(:editor, "Startup project refused #{path}: #{inspect(reason)}")
        state
    end
  end

  @impl true
  @spec handle_call(term(), GenServer.from(), t()) :: {:reply, term(), t()}
  def handle_call({:activate, %Root{kind: :directory} = root, seq}, _from, state) do
    {reply, state} = activate_workspace(state, root, seq)
    {:reply, reply, state}
  end

  def handle_call({:activate, %Root{kind: :directory} = root}, _from, state) do
    {reply, state} = activate_workspace(state, root, next_root_seq())
    {:reply, reply, state}
  end

  def handle_call(:root, _from, state) do
    {:reply, workspace_path(state.workspace), state}
  end

  def handle_call(:workspace_root, _from, state) do
    {:reply, snapshot_root(state.workspace), state}
  end

  def handle_call(:snapshot, _from, state) do
    {:reply, state.workspace, state}
  end

  def handle_call(:file_finder, _from, %{workspace: nil} = state),
    do: {:reply, {state.file_find_module, nil, nil}, state}

  def handle_call(:file_finder, _from, %{workspace: workspace} = state),
    do: {:reply, {state.file_find_module, workspace.root, workspace.activation_id}, state}

  def handle_call(
        :workspace_identity,
        _from,
        %{workspace: %WorkspaceSnapshot{root: %{path: root}, activation_id: id}} = state
      ),
      do: {:reply, {root, id}, state}

  def handle_call(:workspace_identity, _from, state), do: {:reply, nil, state}

  def handle_call(:files, _from, state) do
    {:reply, workspace_files(state.workspace), state}
  end

  def handle_call({:known_file?, path}, _from, state) do
    {:reply, WorkspaceSnapshot.known_file?(state.workspace, path), state}
  end

  def handle_call(:known_projects, _from, state) do
    {:reply, state.known_projects, state}
  end

  def handle_call(:recent_projects, _from, state) do
    visits = Enum.map(state.known_projects, &{&1, Map.get(state.project_visits, &1)})
    {:reply, visits, state}
  end

  def handle_call(:recent_files, _from, %{workspace: nil} = state) do
    {:reply, [], state}
  end

  def handle_call(:recent_files, _from, state) do
    files = Map.get(state.recent_files, workspace_path(state.workspace), [])
    {:reply, files, state}
  end

  def handle_call(
        :recent_file_candidates,
        _from,
        %{workspace: %WorkspaceSnapshot{root: root, activation_id: id}} = state
      ) do
    {:reply, {root, id, Map.get(state.recent_files, root.path, [])}, state}
  end

  def handle_call(:recent_file_candidates, _from, state), do: {:reply, nil, state}

  def handle_call(:recent_visits, _from, %{workspace: nil} = state) do
    {:reply, [], state}
  end

  def handle_call(:recent_visits, _from, state) do
    root = workspace_path(state.workspace)
    accesses = Map.get(state.frecency_events, root, %{})

    visits =
      for path <- Map.get(state.recent_files, root, []) do
        {path, accesses |> Map.get(path, []) |> List.first()}
      end

    {:reply, visits, state}
  end

  def handle_call(:frecency_scores, _from, %{workspace: nil} = state) do
    {:reply, %{}, state}
  end

  def handle_call(:frecency_scores, _from, state) do
    root = workspace_path(state.workspace)
    now_unix = System.system_time(:second)

    scores =
      state.frecency_events
      |> Map.get(root, %{})
      |> Map.new(fn {rel_path, timestamps} ->
        {rel_path, score_accesses(timestamps, now_unix)}
      end)

    {:reply, scores, state}
  end

  def handle_call(:rebuilding?, _from, state) do
    {:reply, workspace_rebuilding?(state.workspace), state}
  end

  def handle_call(:command_frecency, _from, state) do
    {:reply, state.command_frecency, state}
  end

  def handle_call(:command_frecency_scores, _from, state) do
    now_unix = System.system_time(:second)

    scores =
      Map.new(state.command_frecency, fn {command_name, timestamps} ->
        {command_name, score_accesses(timestamps, now_unix)}
      end)

    {:reply, scores, state}
  end

  @impl true
  @spec handle_cast(term(), t()) :: {:noreply, t()}
  def handle_cast({:switch, %Root{kind: :directory} = root, seq}, state) do
    {:noreply, install_workspace(state, root, seq)}
  end

  def handle_cast({:switch, %Root{kind: :directory} = root}, state) do
    {:noreply, install_workspace(state, root, next_root_seq())}
  end

  def handle_cast({:switch_rejected, root_path, reason}, state) do
    Minga.Log.warning(
      :editor,
      "Project.switch rejected #{Path.expand(root_path)}: #{inspect(reason)}"
    )

    {:noreply, state}
  end

  def handle_cast({:close, seq}, state) do
    state = cancel_rebuild(state)
    {:noreply, publish_root(%{state | workspace: nil}, seq)}
  end

  def handle_cast(:close, state) do
    state = cancel_rebuild(state)
    {:noreply, publish_root(%{state | workspace: nil}, next_root_seq())}
  end

  def handle_cast(:invalidate, %{workspace: nil} = state), do: {:noreply, state}

  def handle_cast(:invalidate, state) do
    state = cancel_rebuild(state)
    state = %{state | workspace: WorkspaceSnapshot.invalidate(state.workspace)}
    {:noreply, start_rebuild(state)}
  end

  def handle_cast({:add, root_path}, state) do
    expanded = Path.expand(root_path)

    if File.dir?(expanded) do
      state = add_to_known(state, expanded)
      {:noreply, state}
    else
      Minga.Log.warning(:editor, "Project.add: directory not found: #{expanded}")
      {:noreply, state}
    end
  end

  def handle_cast({:record_file, _file_path}, %{workspace: nil} = state) do
    {:noreply, state}
  end

  def handle_cast({:record_file, file_path}, state) do
    {:noreply, do_record_file(state, file_path)}
  end

  def handle_cast({:record_file_for_root, root, relative_path}, state) do
    {:noreply, do_record_file_for_root(state, root, relative_path)}
  end

  def handle_cast({:record_command, command_name}, state) do
    {:noreply, do_record_command(state, command_name)}
  end

  def handle_cast({:remove, root_path}, state) do
    expanded = Path.expand(root_path)
    new_known = Enum.reject(state.known_projects, &(&1 == expanded))
    visits = Map.delete(state.project_visits, expanded)

    if Options.get(state.options_server, :persist_known_projects) do
      persist_known_projects(new_known)
      persist_project_visits(visits)
    end

    {:noreply, %{state | known_projects: new_known, project_visits: visits}}
  end

  @impl true
  @spec handle_info(term(), t()) :: {:noreply, t()}
  def handle_info({:file_find_done, pid, result}, %{rebuild_pid: pid} = state) do
    state = clear_rebuild(state)
    root = workspace_path(state.workspace)
    workspace = complete_discovery(state.workspace, result)

    case result do
      {:ok, _files} ->
        Minga.Events.broadcast(
          :project_rebuilt,
          %Minga.Events.ProjectRebuiltEvent{root: root},
          state.events_registry
        )

      {:error, reason} ->
        broadcast_rebuild_failed(state, root, to_string(reason))
    end

    {:noreply, %{state | workspace: workspace}}
  end

  def handle_info(
        {:DOWN, ref, :process, pid, reason},
        %{rebuild_pid: pid, rebuild_ref: ref} = state
      ) do
    if reason != :normal do
      Minga.Log.warning(:editor, "Project file cache rebuild failed: #{inspect(reason)}")
    end

    root = workspace_path(state.workspace)
    state = clear_rebuild(state)
    workspace = fail_workspace_rebuild(state.workspace, "Project file cache rebuild failed")

    broadcast_rebuild_failed(state, root, "Project file cache rebuild failed: #{inspect(reason)}")

    {:noreply, %{state | workspace: workspace}}
  end

  def handle_info({:rebuild_timeout, pid}, %{rebuild_pid: pid} = state) do
    cancel_discovery(state, pid)
    Minga.Log.warning(:editor, "Project file cache rebuild timed out")
    root = workspace_path(state.workspace)
    state = clear_rebuild(state)
    workspace = fail_workspace_rebuild(state.workspace, "Project file cache rebuild timed out")

    broadcast_rebuild_failed(state, root, "Project file cache rebuild timed out")

    {:noreply, %{state | workspace: workspace}}
  end

  def handle_info(
        {:minga_event, :buffer_opened,
         %Minga.Events.BufferEvent{history_attribution: :caller_managed}},
        state
      ) do
    {:noreply, state}
  end

  # A buffer opened only for Minga's edits is not a file you opened, so it is not a recent file.
  def handle_info(
        {:minga_event, :buffer_opened, %Minga.Events.BufferEvent{author: author}},
        state
      )
      when author != :you do
    {:noreply, state}
  end

  def handle_info({:minga_event, :buffer_opened, %Minga.Events.BufferEvent{path: path}}, state) do
    {:noreply, do_record_file(state, path)}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @impl true
  @spec terminate(term(), t()) :: :ok
  def terminate(_reason, state) do
    if is_pid(state.rebuild_pid), do: cancel_discovery(state, state.rebuild_pid)

    if :ets.whereis(@root_cache_table) != :undefined do
      :ets.delete(@root_cache_table, self())
    end

    :ok
  end

  @spec publish_root(t(), integer()) :: t()
  defp publish_root(%__MODULE__{workspace: workspace} = state, seq \\ next_root_seq()) do
    init_root_cache()
    put_cached_root_if_newer(self(), workspace_path(workspace), seq)
    state
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec workspace_path(WorkspaceSnapshot.t() | nil) :: String.t() | nil
  defp workspace_path(nil), do: nil
  defp workspace_path(%WorkspaceSnapshot{root: %Root{path: path}}), do: path

  @spec snapshot_root(WorkspaceSnapshot.t() | nil) :: Root.t() | nil
  defp snapshot_root(nil), do: nil
  defp snapshot_root(%WorkspaceSnapshot{root: root}), do: root

  @spec workspace_files(WorkspaceSnapshot.t() | nil) :: [String.t()]
  defp workspace_files(nil), do: []
  defp workspace_files(%WorkspaceSnapshot{files: files}), do: files

  @spec workspace_rebuilding?(WorkspaceSnapshot.t() | nil) :: boolean()
  defp workspace_rebuilding?(nil), do: false
  defp workspace_rebuilding?(%WorkspaceSnapshot{rebuilding?: rebuilding?}), do: rebuilding?

  @spec stop_workspace_rebuild(WorkspaceSnapshot.t() | nil) :: WorkspaceSnapshot.t() | nil
  defp stop_workspace_rebuild(nil), do: nil

  defp stop_workspace_rebuild(%WorkspaceSnapshot{} = workspace),
    do: WorkspaceSnapshot.stop_rebuild(workspace)

  @spec do_record_file(t(), String.t()) :: t()
  defp do_record_file(%{workspace: nil} = state, _file_path), do: state

  defp do_record_file(state, file_path) do
    root = workspace_path(state.workspace)

    with {:ok, canonical_path} <- Root.canonical_path(file_path),
         rel_path when is_binary(rel_path) <- make_relative(canonical_path, root) do
      update_file_history(state, root, rel_path)
    else
      _invalid_or_outside_path -> state
    end
  end

  @spec do_record_file_for_root(t(), Root.t(), String.t()) :: t()
  defp do_record_file_for_root(state, %Root{kind: :directory} = root, relative_path) do
    with {:ok, safe_relative} when safe_relative != "" <- Path.safe_relative(relative_path),
         {:ok, _canonical_path} <- Root.resolve_file(root, safe_relative) do
      update_file_history(state, root.path, safe_relative)
    else
      _invalid_or_missing_path -> state
    end
  end

  @spec update_file_history(t(), String.t(), String.t()) :: t()
  defp update_file_history(state, root, rel_path) do
    limit = Options.get(state.options_server, :recent_files_limit)
    existing = Map.get(state.recent_files, root, [])
    updated = [rel_path | Enum.reject(existing, &(&1 == rel_path))]
    updated = Enum.take(updated, limit)
    new_recent = Map.put(state.recent_files, root, updated)

    now_unix = System.system_time(:second)

    new_frecency =
      state.frecency_events
      |> Map.get(root, %{})
      |> Map.update(rel_path, [now_unix], fn timestamps ->
        [now_unix | timestamps] |> Enum.take(@frecency_events_per_file_limit)
      end)
      |> then(&Map.put(state.frecency_events, root, &1))

    state = %{state | recent_files: new_recent, frecency_events: new_frecency}

    if Options.get(state.options_server, :persist_recent_files) do
      persist_recent_files(new_recent)
      persist_frecency_events(new_frecency)
    end

    state
  end

  @spec do_record_command(t(), atom()) :: t()
  defp do_record_command(state, command_name) when is_atom(command_name) do
    now_unix = System.system_time(:second)

    command_frecency =
      Map.update(state.command_frecency, command_name, [now_unix], fn timestamps ->
        [now_unix | timestamps] |> Enum.take(@command_frecency_events_limit)
      end)

    state = %{state | command_frecency: command_frecency}
    persist_command_frecency(state.command_frecency_path, command_frecency)
    state
  end

  @spec activate_workspace(t(), Root.t(), integer()) ::
          {{:ok, WorkspaceSnapshot.t()} | {:error, Root.error()}, t()}
  defp activate_workspace(state, %Root{kind: :directory} = root, seq) do
    case Root.inventory_path(root) do
      {:ok, _path} ->
        state = install_workspace(state, root, seq)
        {{:ok, state.workspace}, state}

      {:error, reason} ->
        {{:error, reason}, state}
    end
  end

  @spec install_workspace(t(), Root.t(), integer()) :: t()
  defp install_workspace(state, %Root{kind: :directory} = root, seq \\ next_root_seq()) do
    state
    |> cancel_rebuild()
    |> then(&%{&1 | workspace: WorkspaceSnapshot.activate(root)})
    |> publish_root(seq)
    |> add_to_known(root.path)
    |> start_rebuild()
  end

  @spec add_to_known(t(), String.t()) :: t()
  defp add_to_known(state, root) do
    if persistable_known_project?(root) do
      new_known = [root | Enum.reject(state.known_projects, &(&1 == root))]
      visits = Map.put(state.project_visits, root, System.system_time(:second))

      if Options.get(state.options_server, :persist_known_projects) do
        persist_known_projects(new_known)
        persist_project_visits(visits)
      end

      %{state | known_projects: new_known, project_visits: visits}
    else
      state
    end
  end

  @spec start_rebuild(t()) :: t()
  defp start_rebuild(%{workspace: nil} = state), do: state

  defp start_rebuild(state) do
    case state.file_find_module.start(state.workspace.root, self()) do
      {:ok, pid} ->
        ref = Process.monitor(pid)
        timer_ref = Process.send_after(self(), {:rebuild_timeout, pid}, state.rebuild_timeout_ms)

        %{
          state
          | workspace: WorkspaceSnapshot.begin_rebuild(state.workspace),
            rebuild_pid: pid,
            rebuild_ref: ref,
            rebuild_timer_ref: timer_ref
        }

      # A refused start is a failed rebuild too: a picker that waited on a cancelled rebuild must leave loading.
      {:error, reason} ->
        message = to_string(reason)
        Minga.Log.warning(:editor, "Project file cache rebuild rejected: #{message}")
        broadcast_rebuild_failed(state, workspace_path(state.workspace), message)
        %{state | workspace: fail_workspace_rebuild(state.workspace, message)}
    end
  end

  @spec broadcast_rebuild_failed(t(), String.t() | nil, String.t()) :: :ok
  defp broadcast_rebuild_failed(state, root, reason) do
    Minga.Events.broadcast(
      :project_rebuild_failed,
      %Minga.Events.ProjectRebuildFailedEvent{root: root, reason: reason},
      state.events_registry
    )
  end

  @spec cancel_rebuild(t()) :: t()
  defp cancel_rebuild(%{rebuild_pid: nil} = state), do: state

  defp cancel_rebuild(state) do
    cancel_discovery(state, state.rebuild_pid)
    clear_rebuild(state)
  end

  @spec cancel_discovery(t(), pid()) :: :ok
  defp cancel_discovery(state, pid) do
    case state.file_find_module.cancel(pid) do
      :ok ->
        :ok

      {:error, reason} ->
        Minga.Log.error(:editor, "Project file discovery cancellation failed: #{reason}")

      other ->
        Minga.Log.error(
          :editor,
          "Project file discovery cancellation returned: #{inspect(other)}"
        )
    end
  end

  @spec clear_rebuild(t()) :: t()
  defp clear_rebuild(state) do
    if is_reference(state.rebuild_ref), do: Process.demonitor(state.rebuild_ref, [:flush])
    if is_reference(state.rebuild_timer_ref), do: Process.cancel_timer(state.rebuild_timer_ref)

    %{
      state
      | workspace: stop_workspace_rebuild(state.workspace),
        rebuild_pid: nil,
        rebuild_ref: nil,
        rebuild_timer_ref: nil
    }
  end

  @spec complete_discovery(WorkspaceSnapshot.t(), Minga.Project.FileFind.result()) ::
          WorkspaceSnapshot.t()
  defp complete_discovery(workspace, {:ok, files}),
    do: WorkspaceSnapshot.complete_rebuild(workspace, files)

  defp complete_discovery(workspace, {:error, reason}) do
    Minga.Log.warning(:editor, "Project file cache rebuild failed: #{reason}")
    WorkspaceSnapshot.fail_rebuild(workspace, to_string(reason))
  end

  @spec fail_workspace_rebuild(WorkspaceSnapshot.t() | nil, String.t()) ::
          WorkspaceSnapshot.t() | nil
  defp fail_workspace_rebuild(nil, _message), do: nil

  defp fail_workspace_rebuild(%WorkspaceSnapshot{} = workspace, message),
    do: WorkspaceSnapshot.fail_rebuild(workspace, message)

  # ── Persistence ─────────────────────────────────────────────────────────────

  @spec project_state_path(String.t()) :: String.t()
  defp project_state_path(filename), do: Path.join(Minga.UserPaths.config_dir!(), filename)

  @spec known_projects_path() :: String.t()
  defp known_projects_path do
    filename = Application.get_env(:minga, :known_projects_filename, @known_projects_file)
    project_state_path(filename)
  end

  @spec load_known_projects() :: [String.t()]
  defp load_known_projects do
    path = known_projects_path()

    case File.read(path) do
      {:ok, content} ->
        content
        |> String.split("\n", trim: true)
        |> Enum.filter(&(File.dir?(&1) and persistable_known_project?(&1)))

      {:error, _} ->
        []
    end
  end

  @spec load_project_visits([String.t()]) :: %{String.t() => non_neg_integer()}
  defp load_project_visits(known) do
    case File.read(known_projects_path() <> ".visits") do
      {:ok, content} ->
        roots = MapSet.new(known)

        for line <- String.split(content, "\n", trim: true),
            [timestamp, root] <- [String.split(line, "\t", parts: 2)],
            {at, ""} when at >= 0 <- [Integer.parse(timestamp)],
            MapSet.member?(roots, root),
            into: %{},
            do: {root, at}

      {:error, _} ->
        %{}
    end
  end

  @spec persist_project_visits(%{String.t() => non_neg_integer()}) :: :ok
  defp persist_project_visits(visits) do
    path = known_projects_path() <> ".visits"
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Enum.map(visits, fn {root, at} -> "#{at}\t#{root}\n" end))
    :ok
  rescue
    e ->
      Minga.Log.warning(:editor, "Failed to persist project visits: #{Exception.message(e)}")
      :ok
  end

  @spec persistable_known_project?(String.t()) :: boolean()
  defp persistable_known_project?(root) when is_binary(root) do
    root
    |> Path.split()
    |> test_fixture_project_segments?()
    |> Kernel.not()
  end

  @spec test_fixture_project_segments?([String.t()]) :: boolean()
  defp test_fixture_project_segments?(["tmp", module_dir | rest]) do
    test_fixture_module_dir?(module_dir) or test_fixture_project_segments?([module_dir | rest])
  end

  defp test_fixture_project_segments?([_head | rest]), do: test_fixture_project_segments?(rest)
  defp test_fixture_project_segments?([]), do: false

  @spec test_fixture_module_dir?(String.t()) :: boolean()
  defp test_fixture_module_dir?("MingaEditor." <> _rest), do: true
  defp test_fixture_module_dir?(_module_dir), do: false

  @spec make_relative(String.t(), String.t()) :: String.t() | nil
  defp make_relative(abs_path, root) do
    root_prefix = root <> "/"

    if String.starts_with?(abs_path, root_prefix) do
      String.replace_prefix(abs_path, root_prefix, "")
    else
      nil
    end
  end

  @spec persist_known_projects([String.t()]) :: :ok
  defp persist_known_projects(projects) do
    path = known_projects_path()
    dir = Path.dirname(path)
    File.mkdir_p!(dir)
    content = Enum.join(projects, "\n") <> "\n"
    File.write!(path, content)
    :ok
  rescue
    e ->
      Minga.Log.warning(:editor, "Failed to persist known projects: #{Exception.message(e)}")
      :ok
  end

  # ── Recent files persistence ────────────────────────────────────────────────
  # Format: one line per entry, tab-separated: root\trelative_path
  # Most recent entries first. Loaded into a map keyed by root.

  @spec recent_files_path() :: String.t()
  defp recent_files_path, do: project_state_path(@recent_files_file)

  @spec load_recent_files() :: recent_files_map()
  defp load_recent_files do
    path = recent_files_path()

    case File.read(path) do
      {:ok, content} -> parse_recent_files(content)
      {:error, _} -> %{}
    end
  end

  @spec parse_recent_files(String.t()) :: recent_files_map()
  defp parse_recent_files(content) do
    # Build lists with prepend (O(1)), then reverse to restore file order.
    reversed =
      content
      |> String.split("\n", trim: true)
      |> Enum.reduce(%{}, fn line, acc ->
        case String.split(line, "\t", parts: 2) do
          [root, rel_path] ->
            Map.update(acc, root, [rel_path], fn existing -> [rel_path | existing] end)

          _ ->
            acc
        end
      end)

    Map.new(reversed, fn {root, files} -> {root, Enum.reverse(files)} end)
  end

  @spec persist_recent_files(recent_files_map()) :: :ok
  defp persist_recent_files(recent_map) do
    path = recent_files_path()
    dir = Path.dirname(path)
    File.mkdir_p!(dir)

    lines =
      Enum.flat_map(recent_map, fn {root, files} ->
        Enum.map(files, fn rel -> "#{root}\t#{rel}" end)
      end)

    content = Enum.join(lines, "\n") <> "\n"
    File.write!(path, content)
    :ok
  rescue
    e ->
      Minga.Log.warning(:editor, "Failed to persist recent files: #{Exception.message(e)}")
      :ok
  end

  @spec frecency_path() :: String.t()
  defp frecency_path, do: project_state_path(@frecency_file)

  @spec load_frecency_events() :: frecency_events_map()
  defp load_frecency_events do
    path = frecency_path()

    case File.read(path) do
      {:ok, content} -> parse_frecency_events(content)
      {:error, _} -> %{}
    end
  end

  @spec parse_frecency_events(String.t()) :: frecency_events_map()
  defp parse_frecency_events(content) do
    content
    |> String.split("\n", trim: true)
    |> Enum.reduce(%{}, fn line, acc ->
      case parse_frecency_line(line) do
        {:ok, root, rel_path, timestamp} -> update_frecency_event(acc, root, rel_path, timestamp)
        :error -> acc
      end
    end)
  end

  @spec parse_frecency_line(String.t()) ::
          {:ok, String.t(), String.t(), non_neg_integer()} | :error
  defp parse_frecency_line(line) do
    case String.split(line, "\t", parts: 3) do
      [root, rel_path, ts] -> parse_frecency_timestamp(root, rel_path, ts)
      _ -> :error
    end
  end

  @spec parse_frecency_timestamp(String.t(), String.t(), String.t()) ::
          {:ok, String.t(), String.t(), non_neg_integer()} | :error
  defp parse_frecency_timestamp(root, rel_path, ts) do
    case Integer.parse(ts) do
      {timestamp, ""} when timestamp >= 0 -> {:ok, root, rel_path, timestamp}
      _ -> :error
    end
  end

  @spec update_frecency_event(frecency_events_map(), String.t(), String.t(), non_neg_integer()) ::
          frecency_events_map()
  defp update_frecency_event(events, root, rel_path, timestamp) do
    root_map = Map.get(events, root, %{})

    updated_root_map =
      Map.update(root_map, rel_path, [timestamp], fn timestamps ->
        timestamps
        |> Kernel.++([timestamp])
        |> Enum.take(@frecency_events_per_file_limit)
      end)

    Map.put(events, root, updated_root_map)
  end

  @spec persist_frecency_events(frecency_events_map()) :: :ok
  defp persist_frecency_events(frecency_events) do
    path = frecency_path()
    dir = Path.dirname(path)
    File.mkdir_p!(dir)

    content = frecency_lines(frecency_events) |> Enum.join("\n") |> Kernel.<>("\n")
    File.write!(path, content)
    :ok
  rescue
    e ->
      Minga.Log.warning(:editor, "Failed to persist frecency data: #{Exception.message(e)}")
      :ok
  end

  @spec frecency_lines(frecency_events_map()) :: [String.t()]
  defp frecency_lines(frecency_events) do
    Enum.flat_map(frecency_events, fn {root, file_accesses} ->
      file_accesses_to_lines(root, file_accesses)
    end)
  end

  @spec file_accesses_to_lines(String.t(), file_accesses_map()) :: [String.t()]
  defp file_accesses_to_lines(root, file_accesses) do
    Enum.flat_map(file_accesses, fn {rel_path, timestamps} ->
      Enum.map(timestamps, fn ts -> "#{root}\t#{rel_path}\t#{ts}" end)
    end)
  end

  # ── Command frecency persistence ───────────────────────────────────────────

  @spec command_frecency_path() :: String.t()
  defp command_frecency_path, do: project_state_path(@command_frecency_file)

  @spec load_command_frecency(String.t() | nil) :: command_frecency_map()
  defp load_command_frecency(nil), do: %{}

  defp load_command_frecency(path) do
    case read_persisted_file(path, "command frecency") do
      {:ok, content} -> parse_command_frecency(content)
      :missing -> %{}
      {:error, _reason} -> %{}
    end
  end

  @spec read_persisted_file(String.t(), String.t()) ::
          {:ok, String.t()} | :missing | {:error, term()}
  defp read_persisted_file(path, label) do
    case File.read(path) do
      {:ok, content} ->
        {:ok, content}

      {:error, :enoent} ->
        :missing

      {:error, reason} ->
        Minga.Log.warning(:editor, "Failed to read #{label} from #{path}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @spec parse_command_frecency(String.t()) :: command_frecency_map()
  defp parse_command_frecency(content) do
    content
    |> String.split("\n", trim: true)
    |> Enum.with_index(1)
    |> Enum.reduce(%{}, fn {line, line_number}, acc ->
      case parse_command_frecency_line(line) do
        {:ok, command_name, timestamp} ->
          update_command_frecency(acc, command_name, timestamp)

        {:error, reason} ->
          Minga.Log.warning(
            :editor,
            "Skipping invalid command frecency line #{line_number}: #{line} (#{reason})"
          )

          acc
      end
    end)
  end

  @spec parse_command_frecency_line(String.t()) ::
          {:ok, atom(), non_neg_integer()} | {:error, atom()}
  defp parse_command_frecency_line(line) do
    case String.split(line, "\t", parts: 2) do
      [command_name, ts] ->
        with {:ok, command_atom} <- parse_command_frecency_command_name(command_name),
             {:ok, timestamp} <- parse_command_frecency_timestamp(ts),
             :ok <- validate_command_frecency_command(command_atom) do
          {:ok, command_atom, timestamp}
        end

      _ ->
        {:error, :invalid_format}
    end
  end

  @spec parse_command_frecency_command_name(String.t()) :: {:ok, atom()} | {:error, atom()}
  defp parse_command_frecency_command_name(command_name) do
    {:ok, String.to_existing_atom(command_name)}
  rescue
    ArgumentError -> {:error, :unknown_command_name}
  end

  @spec parse_command_frecency_timestamp(String.t()) ::
          {:ok, non_neg_integer()} | {:error, atom()}
  defp parse_command_frecency_timestamp(ts) do
    case Integer.parse(ts) do
      {timestamp, ""} when timestamp >= 0 -> {:ok, timestamp}
      _ -> {:error, :invalid_timestamp}
    end
  end

  @spec validate_command_frecency_command(atom()) :: :ok | {:error, atom()}
  defp validate_command_frecency_command(command_name) do
    case Process.whereis(Minga.Command.Registry) do
      nil ->
        {:error, :command_registry_unavailable}

      _pid ->
        case Command.lookup(command_name) do
          {:ok, _cmd} -> :ok
          :error -> {:error, :stale_command}
        end
    end
  catch
    :exit, _ -> {:error, :command_registry_unavailable}
  end

  @spec update_command_frecency(command_frecency_map(), atom(), non_neg_integer()) ::
          command_frecency_map()
  defp update_command_frecency(events, command_name, timestamp) do
    Map.update(events, command_name, [timestamp], fn timestamps ->
      Enum.concat(timestamps, [timestamp]) |> Enum.take(@command_frecency_events_limit)
    end)
  end

  @spec persist_command_frecency(String.t() | nil, command_frecency_map()) :: :ok
  defp persist_command_frecency(nil, _command_frecency), do: :ok

  defp persist_command_frecency(path, command_frecency) do
    dir = Path.dirname(path)
    File.mkdir_p!(dir)

    content = command_frecency_lines(command_frecency) |> Enum.join("\n") |> Kernel.<>("\n")
    File.write!(path, content)
    :ok
  rescue
    e ->
      Minga.Log.warning(
        :editor,
        "Failed to persist command frecency data: #{Exception.message(e)}"
      )

      :ok
  end

  @spec command_frecency_lines(command_frecency_map()) :: [String.t()]
  defp command_frecency_lines(command_frecency) do
    Enum.flat_map(command_frecency, fn {command_name, timestamps} ->
      Enum.map(timestamps, fn ts -> "#{command_name}\t#{ts}" end)
    end)
  end

  @spec bucket_points(integer()) :: non_neg_integer()
  defp bucket_points(age_seconds) when age_seconds <= 4 * 60 * 60, do: 100
  defp bucket_points(age_seconds) when age_seconds <= 24 * 60 * 60, do: 80
  defp bucket_points(age_seconds) when age_seconds <= 7 * 24 * 60 * 60, do: 60
  defp bucket_points(age_seconds) when age_seconds <= 30 * 24 * 60 * 60, do: 40
  defp bucket_points(_age_seconds), do: 20

  # ── Domain delegates ──────────────────────────────────────────────────────

  @doc "Lists all files under an explicit directory workspace root."
  @spec list_files(Root.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  defdelegate list_files(root), to: Minga.Project.FileFind

  @doc "Finds alternate files (test <> implementation) for the given file."
  @spec alternate_candidates(String.t(), atom(), String.t()) :: [String.t()]
  defdelegate alternate_candidates(file_path, filetype, project_root),
    to: Minga.Project.AlternateFile,
    as: :candidates

  @doc "Detects the test runner for a project."
  @spec detect_test_runner(atom(), String.t()) ::
          {:ok, Minga.Project.TestRunner.Runner.t()} | :none
  defdelegate detect_test_runner(filetype, project_root),
    to: Minga.Project.TestRunner,
    as: :detect

  @doc "Generates a command to run all tests."
  @spec test_all_command(Minga.Project.TestRunner.Runner.t()) :: String.t()
  defdelegate test_all_command(runner), to: Minga.Project.TestRunner, as: :all_command

  @doc "Generates a command to run tests in a file."
  @spec test_file_command(Minga.Project.TestRunner.Runner.t(), String.t()) :: String.t() | nil
  defdelegate test_file_command(runner, path), to: Minga.Project.TestRunner, as: :file_command

  @doc "Generates a command to run test at cursor position."
  @spec test_at_point_command(Minga.Project.TestRunner.Runner.t(), String.t(), pos_integer()) ::
          String.t() | nil
  defdelegate test_at_point_command(runner, path, line),
    to: Minga.Project.TestRunner,
    as: :at_point_command
end
