defmodule Minga.Git.Tracker do
  @moduledoc """
  Manages git buffer lifecycle by subscribing to the event bus.

  Starts a `Git.Buffer` for a file in a repository and replaces the
  binding when the buffer adopts a different path or reloads a different
  target through the same alias. Saves and checkout changes invalidate the
  cached HEAD version and refresh the authored-row comparison.

  Maintains an ETS table (`Minga.Git.Tracker.Registry`) mapping buffer
  pids to git buffer pids. The renderer and git commands look up git
  buffer pids from this table instead of the Editor state.

  Monitors source buffers and retires their bindings when they close.

  A buffer opened only for Minga's edits gets no git buffer: it has no window to show signs in (ADR-0012, decision 8). If you open it later, its new `:buffer_opened` event starts tracking.
  """

  use GenServer

  alias Minga.Buffer
  alias Minga.Events
  alias Minga.Git
  alias Minga.Git.Buffer, as: GitBuffer
  alias Minga.Git.Metadata

  @registry_table __MODULE__.Registry

  # ── Client API ─────────────────────────────────────────────────────────

  @typedoc "Monotonic store version carrying a fresh non-zero 64-bit random epoch and revision."
  @type version :: {pos_integer(), pos_integer()}

  @doc "Starts the git tracker."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Returns the current `{epoch, rev}` version in `O(1)` via `:ets.lookup_element/4`, or `nil` if unavailable."
  @spec version(atom()) :: version() | nil
  def version(registry_table \\ @registry_table) do
    :ets.lookup_element(registry_table, :version, 2, nil)
  rescue
    ArgumentError -> nil
  end

  @doc """
  Returns a consistent `{{epoch, rev}, entries}` snapshot of tracked `{buffer_pid, git_pid}` mappings sorted by buffer PID, or `nil` if unavailable.
  """
  @spec snapshot(atom()) :: {version(), [{pid(), pid()}]} | nil
  def snapshot(registry_table \\ @registry_table) do
    read_consistent_snapshot(registry_table, 8)
  rescue
    ArgumentError -> nil
  end

  @spec read_consistent_snapshot(atom(), non_neg_integer()) ::
          {version(), [{pid(), pid()}]} | nil
  defp read_consistent_snapshot(_registry_table, 0), do: nil

  defp read_consistent_snapshot(registry_table, attempts_left) do
    case version(registry_table) do
      nil ->
        nil

      v1 ->
        entries =
          registry_table
          |> :ets.tab2list()
          |> Enum.filter(fn {k, v} -> is_pid(k) and is_pid(v) end)
          |> Enum.sort_by(&elem(&1, 0))

        case version(registry_table) do
          ^v1 -> {v1, entries}
          nil -> nil
          _changed -> read_consistent_snapshot(registry_table, attempts_left - 1)
        end
    end
  end

  @doc """
  Looks up the git buffer pid for a buffer pid.

  Returns the git buffer pid or `nil` if the buffer has no git tracking.
  This is a direct ETS read with `:read_concurrency`, so it's safe to
  call from any process (including the renderer) without blocking.
  """
  @spec lookup(pid()) :: pid() | nil
  @spec lookup(pid(), atom()) :: pid() | nil
  def lookup(buffer_pid, registry_table \\ @registry_table) when is_pid(buffer_pid) do
    case :ets.lookup(registry_table, buffer_pid) do
      [{^buffer_pid, git_pid}] -> git_pid
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc """
  Returns true if the buffer has a git buffer registered.

  Same direct ETS read as `lookup/1`.
  """
  @spec tracked?(pid()) :: boolean()
  @spec tracked?(pid(), atom()) :: boolean()
  def tracked?(buffer_pid, registry_table \\ @registry_table) when is_pid(buffer_pid) do
    :ets.member(registry_table, buffer_pid)
  rescue
    ArgumentError -> false
  end

  @doc "Registers a buffer-to-git-buffer mapping directly in the registry."
  @spec put_mapping(pid(), pid(), atom()) :: true
  def put_mapping(buffer_pid, git_pid, registry_table \\ @registry_table)
      when is_pid(buffer_pid) and is_pid(git_pid) do
    if registry_table == @registry_table and is_pid(Process.whereis(__MODULE__)) do
      GenServer.call(__MODULE__, {:put_mapping, buffer_pid, git_pid})
    else
      if :ets.whereis(registry_table) == :undefined do
        :ets.new(registry_table, [:named_table, :public, :set, read_concurrency: true])
      end

      :ets.insert(registry_table, {buffer_pid, git_pid})
    end
  end

  @doc "Removes a buffer mapping from the registry."
  @spec remove_mapping(pid(), atom()) :: true
  def remove_mapping(buffer_pid, registry_table \\ @registry_table) when is_pid(buffer_pid) do
    if registry_table == @registry_table and is_pid(Process.whereis(__MODULE__)) do
      GenServer.call(__MODULE__, {:remove_mapping, buffer_pid})
    else
      :ets.delete(registry_table, buffer_pid)
    end
  end

  # ── GenServer callbacks ────────────────────────────────────────────────

  @typep binding :: %{
           path: String.t(),
           canonical_target: String.t(),
           git_root: String.t(),
           git_pid: pid(),
           monitor: reference()
         }

  @typep watch_key :: {pid(), Events.HomeGitWatchedEvent.source()}

  @typep home_watch :: %{
           ref: reference() | :file_tree,
           repos: %{String.t() => String.t() | nil}
         }

  @typep tracker_state :: %{
           bindings: %{pid() => binding()},
           repo_buffer_counts: %{String.t() => pos_integer()},
           home_watches: %{watch_key() => home_watch()},
           owner_monitors: %{pid() => reference()},
           events_registry: Events.registry(),
           registry_table: atom(),
           project_server: GenServer.server(),
           epoch: pos_integer(),
           rev: pos_integer()
         }

  @impl true
  @spec init(keyword()) :: {:ok, tracker_state()}
  def init(opts) do
    events_registry = Keyword.get(opts, :events_registry, Events.default_registry())
    registry_table = Keyword.get(opts, :registry_table, @registry_table)
    project_server = Keyword.get(opts, :project_server, Minga.Project)
    epoch = new_epoch()

    :ets.new(registry_table, [
      :named_table,
      :protected,
      :set,
      read_concurrency: true
    ])

    :ets.insert(registry_table, {:version, {epoch, 1}})

    Events.subscribe(:buffer_opened, events_registry)
    Events.subscribe(:buffer_saved, events_registry)
    Events.subscribe(:buffer_path_changed, events_registry)
    Events.subscribe(:buffer_changed, events_registry)
    Events.subscribe(:content_replaced, events_registry)
    Events.subscribe(:git_head_changed, events_registry)
    Events.subscribe(:home_git_watched, events_registry)

    {:ok,
     %{
       bindings: %{},
       repo_buffer_counts: %{},
       home_watches: %{},
       owner_monitors: %{},
       events_registry: events_registry,
       registry_table: registry_table,
       project_server: project_server,
       epoch: epoch,
       rev: 1
     }}
  end

  @impl true
  @spec handle_call(term(), GenServer.from(), tracker_state()) :: {:reply, true, tracker_state()}
  def handle_call({:put_mapping, buffer_pid, git_pid}, _from, state) do
    :ets.insert(state.registry_table, {buffer_pid, git_pid})
    {:reply, true, bump_version(state)}
  end

  def handle_call({:remove_mapping, buffer_pid}, _from, state) do
    existed? = :ets.member(state.registry_table, buffer_pid)
    :ets.delete(state.registry_table, buffer_pid)
    next = if existed?, do: bump_version(state), else: state
    {:reply, true, next}
  end

  @impl true
  @spec handle_info(term(), tracker_state()) :: {:noreply, tracker_state()}
  def handle_info(
        {:minga_event, :buffer_changed, %Events.BufferChangedEvent{buffer: buf}},
        state
      )
      when is_pid(buf) do
    do_notify_change(buf, state.registry_table)
    {:noreply, state}
  end

  # A buffer opened only for Minga's edits has no window to show git signs in (ADR-0012, decision 8).
  def handle_info({:minga_event, :buffer_opened, %Events.BufferEvent{author: author}}, state)
      when author != :you,
      do: {:noreply, state}

  def handle_info({:minga_event, topic, %Events.BufferEvent{buffer: buf}}, state)
      when topic in [:buffer_opened, :buffer_path_changed, :content_replaced] and is_pid(buf) do
    {:noreply, sync_tracking(state, buf, current_path(buf))}
  end

  def handle_info({:minga_event, :buffer_saved, %Events.BufferEvent{buffer: buf}}, state)
      when is_pid(buf) do
    # The saved path may be an alias or a path the buffer just adopted.
    # Only refresh the HEAD cache for the currently bound path.
    with %{^buf => %{path: path, canonical_target: target, git_pid: git_pid}} <- state.bindings,
         ^target <- Metadata.file_target(path),
         {:ok, observation} <- observation_at_path(buf, path) do
      GitBuffer.observe(git_pid, buf, observation, :refresh_head)
    end

    {:noreply, state}
  end

  def handle_info({:minga_event, :git_head_changed, %Events.GitHeadEvent{git_root: root}}, state) do
    for {buffer, %{git_root: ^root, path: path, git_pid: git}} <- state.bindings,
        {:ok, observation} <- [observation_at_path(buffer, path)] do
      GitBuffer.observe(git, buffer, observation, :refresh_head)
    end

    {:noreply, state}
  end

  def handle_info(
        {:minga_event, :home_git_watched, %Events.HomeGitWatchedEvent{} = event},
        state
      ) do
    {:noreply, handle_home_git_watched(state, event)}
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    state =
      case state.bindings do
        %{^pid => %{monitor: ^ref} = binding} ->
          state |> unregister_binding(pid) |> release_binding(binding)

        _ ->
          state
      end

    state =
      case state.owner_monitors do
        %{^pid => ^ref} -> release_owner_watches(state, pid)
        _ -> state
      end

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ── Private ────────────────────────────────────────────────────────────

  @spec do_notify_change(pid(), atom()) :: :ok
  defp do_notify_change(buffer_pid, registry_table) do
    with git_pid when is_pid(git_pid) <- lookup(buffer_pid, registry_table),
         {path, _, _, _} = observation when is_binary(path) <- Buffer.file_observation(buffer_pid) do
      GitBuffer.observe(git_pid, buffer_pid, observation, :cached_head)
    else
      _untracked -> :ok
    end
  catch
    :exit, _ -> :ok
  end

  # Minga's own reload of a buffer it opened announces `:content_replaced`; that buffer still has no window.
  @spec minga_only?(pid()) :: boolean()
  defp minga_only?(buffer_pid) do
    Buffer.minga_only?(buffer_pid)
  catch
    :exit, _ -> true
  end

  @spec current_path(pid()) :: String.t() | nil
  defp current_path(buffer_pid) do
    Buffer.file_path(buffer_pid)
  catch
    :exit, _ -> nil
  end

  @spec observation_at_path(pid(), String.t()) ::
          {:ok, {String.t(), binary(), Buffer.position(), non_neg_integer()}} | :unavailable
  defp observation_at_path(buffer_pid, path) do
    case Buffer.file_observation(buffer_pid) do
      {^path, _content, _cursor, _version} = observation -> {:ok, observation}
      _ -> :unavailable
    end
  catch
    :exit, _ -> :unavailable
  end

  @spec sync_tracking(tracker_state(), pid(), String.t() | nil) :: tracker_state()
  defp sync_tracking(state, _buffer_pid, nil), do: state

  defp sync_tracking(state, buffer_pid, path) do
    target = Metadata.file_target(path)

    case Map.get(state.bindings, buffer_pid) do
      %{path: ^path, canonical_target: ^target, git_pid: git_pid} ->
        with {:ok, observation} <- observation_at_path(buffer_pid, path) do
          GitBuffer.observe(git_pid, buffer_pid, observation, :cached_head)
        end

        state

      nil ->
        if minga_only?(buffer_pid),
          do: state,
          else: maybe_start_git_buffer(state, buffer_pid, path, target)

      previous ->
        state = unregister_binding(state, buffer_pid)
        state = maybe_start_git_buffer(state, buffer_pid, path, target)
        # Count a same-repo replacement before retiring its predecessor.
        release_binding(state, previous)
    end
  end

  @spec maybe_start_git_buffer(tracker_state(), pid(), String.t(), String.t() | nil) ::
          tracker_state()
  defp maybe_start_git_buffer(state, _buffer_pid, _path, nil), do: state

  defp maybe_start_git_buffer(state, buffer_pid, path, target) do
    with {:ok, git_root} <- Git.root_for(target),
         {:ok, {^path, content, _, _} = observation} <- observation_at_path(buffer_pid, path),
         {:ok, git_pid} <-
           DynamicSupervisor.start_child(
             Minga.Buffer.Supervisor,
             {GitBuffer,
              git_root: git_root,
              file_path: path,
              canonical_target: target,
              initial_content: content}
           ) do
      ensure_repo(git_root, target, state.project_server, state.events_registry)
      :ets.insert(state.registry_table, {buffer_pid, git_pid})
      state = bump_version(state)
      GitBuffer.observe(git_pid, buffer_pid, observation, :cached_head)

      Events.broadcast(
        :log_message,
        %Events.LogMessageEvent{
          text: "Git: tracking #{Path.relative_to(target, git_root)}",
          level: :info
        },
        state.events_registry
      )

      binding = %{
        path: path,
        canonical_target: target,
        git_root: git_root,
        git_pid: git_pid,
        monitor: Process.monitor(buffer_pid)
      }

      %{
        state
        | bindings: Map.put(state.bindings, buffer_pid, binding),
          repo_buffer_counts: Map.update(state.repo_buffer_counts, git_root, 1, &(&1 + 1))
      }
    else
      _ -> state
    end
  end

  @spec unregister_binding(tracker_state(), pid()) :: tracker_state()
  defp unregister_binding(state, buffer_pid) do
    existed? = :ets.member(state.registry_table, buffer_pid)
    :ets.delete(state.registry_table, buffer_pid)
    state = %{state | bindings: Map.delete(state.bindings, buffer_pid)}
    if existed?, do: bump_version(state), else: state
  end

  @spec bump_version(tracker_state()) :: tracker_state()
  defp bump_version(state) do
    rev = state.rev + 1
    version = {state.epoch, rev}
    :ets.insert(state.registry_table, {:version, version})

    Events.broadcast(
      :git_tracker_changed,
      %Events.GitTrackerChangedEvent{version: version},
      state.events_registry
    )

    %{state | rev: rev}
  end

  @spec new_epoch() :: pos_integer()
  defp new_epoch do
    case :crypto.strong_rand_bytes(8) do
      <<0::64>> -> new_epoch()
      <<epoch::64>> -> epoch
    end
  end

  @spec release_binding(tracker_state(), binding()) :: tracker_state()
  defp release_binding(state, binding) do
    Process.demonitor(binding.monitor, [:flush])
    DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, binding.git_pid)

    counts = decrement_repo_count(state.repo_buffer_counts, binding.git_root)
    next = %{state | repo_buffer_counts: counts}
    maybe_stop_unused_repo(next, binding.git_root)
    next
  end

  @spec handle_home_git_watched(tracker_state(), Events.HomeGitWatchedEvent.t()) ::
          tracker_state()
  defp handle_home_git_watched(state, %Events.HomeGitWatchedEvent{mode: :replace} = event) do
    key = {event.owner, event.source}
    {old_entry, watches} = Map.pop(state.home_watches, key)
    owner_monitors = ensure_owner_monitor(state.owner_monitors, event.owner)
    new_repos = merge_watch_repos(%{}, event.repos)

    Enum.each(new_repos, fn {git_root, scope_root} ->
      ensure_home_repo(git_root, scope_root, state.events_registry)
    end)

    next = %{
      state
      | home_watches: Map.put(watches, key, %{ref: event.ref, repos: new_repos}),
        owner_monitors: owner_monitors
    }

    release_removed_home_watches(old_entry, new_repos, next)
    next
  end

  defp handle_home_git_watched(state, %Events.HomeGitWatchedEvent{mode: :add} = event) do
    key = {event.owner, event.source}

    case Map.get(state.home_watches, key) do
      %{ref: ref} = entry when ref == event.ref ->
        merged = merge_watch_repos(entry.repos, event.repos)

        Enum.each(event.repos, fn {git_root, _scope} ->
          ensure_home_repo(git_root, Map.fetch!(merged, git_root), state.events_registry)
        end)

        %{state | home_watches: Map.put(state.home_watches, key, %{entry | repos: merged})}

      _stale_or_released ->
        Enum.each(event.repos, fn {git_root, _scope} ->
          maybe_stop_unused_repo(state, git_root)
        end)

        state
    end
  end

  defp handle_home_git_watched(state, %Events.HomeGitWatchedEvent{mode: :release} = event) do
    key = {event.owner, event.source}

    case Map.get(state.home_watches, key) do
      %{ref: ref} when ref == event.ref -> release_watch_key(state, key)
      _stale_or_absent -> state
    end
  end

  @spec ensure_owner_monitor(%{pid() => reference()}, pid()) :: %{pid() => reference()}
  defp ensure_owner_monitor(monitors, owner) do
    if Map.has_key?(monitors, owner),
      do: monitors,
      else: Map.put(monitors, owner, Process.monitor(owner))
  end

  @spec release_watch_key(tracker_state(), watch_key()) :: tracker_state()
  defp release_watch_key(state, {owner, _source} = key) do
    case Map.pop(state.home_watches, key) do
      {nil, _watches} ->
        state

      {entry, watches} ->
        owner_monitors = prune_owner_monitor(state.owner_monitors, watches, owner)
        next = %{state | home_watches: watches, owner_monitors: owner_monitors}
        Enum.each(Map.keys(entry.repos), &maybe_stop_unused_repo(next, &1))
        next
    end
  end

  @spec prune_owner_monitor(
          %{pid() => reference()},
          %{watch_key() => home_watch()},
          pid()
        ) :: %{pid() => reference()}
  defp prune_owner_monitor(monitors, watches, owner) do
    still_watching? = Enum.any?(watches, fn {{entry_owner, _src}, _} -> entry_owner == owner end)

    if still_watching? do
      monitors
    else
      case Map.pop(monitors, owner) do
        {nil, rest} ->
          rest

        {ref, rest} ->
          Process.demonitor(ref, [:flush])
          rest
      end
    end
  end

  @spec release_owner_watches(tracker_state(), pid()) :: tracker_state()
  defp release_owner_watches(state, owner) do
    keys = for {^owner, _source} = key <- Map.keys(state.home_watches), do: key
    Enum.reduce(keys, state, &release_watch_key(&2, &1))
  end

  @spec release_removed_home_watches(
          home_watch() | nil,
          %{String.t() => String.t() | nil},
          tracker_state()
        ) :: :ok
  defp release_removed_home_watches(nil, _new_repos, _state), do: :ok

  defp release_removed_home_watches(%{repos: old_repos}, new_repos, state) do
    Enum.each(Map.keys(old_repos), fn git_root ->
      unless Map.has_key?(new_repos, git_root), do: maybe_stop_unused_repo(state, git_root)
    end)
  end

  @spec merge_watch_repos(
          %{String.t() => String.t() | nil},
          [Events.HomeGitWatchedEvent.watch_repo()]
        ) :: %{String.t() => String.t() | nil}
  defp merge_watch_repos(existing, repos) do
    Enum.reduce(repos, existing, fn {git_root, scope_root}, acc ->
      Map.update(acc, git_root, scope_root, &widen_watch_scope(&1, scope_root))
    end)
  end

  @spec widen_watch_scope(String.t() | nil, String.t() | nil) :: String.t() | nil
  defp widen_watch_scope(scope, scope), do: scope
  defp widen_watch_scope(_prev, _next), do: nil

  @spec ensure_home_repo(String.t(), String.t() | nil, Events.registry()) :: :ok
  defp ensure_home_repo(git_root, scope_root, events_registry) do
    normalized_scope =
      if is_binary(scope_root),
        do: scoped_project_root(scope_root, git_root, scope_root),
        else: nil

    case Git.Repo.ensure_started(git_root, normalized_scope, events_registry) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, _reason} -> :ok
    end
  end

  @spec maybe_stop_unused_repo(tracker_state(), String.t()) :: :ok
  defp maybe_stop_unused_repo(state, git_root) do
    if Map.get(state.repo_buffer_counts, git_root, 0) == 0 and
         not repo_held_by_home?(state.home_watches, git_root) do
      stop_repo(git_root)
    else
      :ok
    end
  end

  @spec repo_held_by_home?(%{pid() => home_watch()}, String.t()) :: boolean()
  defp repo_held_by_home?(home_watches, git_root) do
    Enum.any?(home_watches, fn {_owner, %{repos: repos}} -> Map.has_key?(repos, git_root) end)
  end

  @spec ensure_repo(String.t(), String.t(), GenServer.server(), Events.registry()) :: :ok
  defp ensure_repo(git_root, target, project_server, events_registry) do
    project_root = scoped_project_root(current_project_root(project_server), git_root, target)

    case Git.Repo.ensure_started(git_root, project_root, events_registry) do
      {:ok, _pid} ->
        :ok

      {:error, {:already_started, _pid}} ->
        :ok

      {:error, reason} ->
        Minga.Log.warning(
          :editor,
          "[Git.Tracker] failed to start Git.Repo for #{git_root}: #{inspect(reason)}"
        )

        :ok
    end
  end

  @spec current_project_root(GenServer.server()) :: String.t() | nil
  defp current_project_root(project_server) do
    Minga.Project.root(project_server)
  catch
    :exit, _ -> nil
  end

  @spec scoped_project_root(String.t() | nil, String.t(), String.t()) :: String.t() | nil
  defp scoped_project_root(nil, _git_root, _target), do: nil

  defp scoped_project_root(project_root, git_root, target) do
    expanded_project = Path.expand(project_root)
    expanded_git = Path.expand(git_root)
    expanded_target = Path.expand(target)

    if path_under_root?(expanded_project, expanded_git) and
         path_under_root?(expanded_target, expanded_project) do
      expanded_project
    else
      canonical_project = canonical_path(expanded_project)
      canonical_git = canonical_path(expanded_git)
      canonical_target = canonical_path(expanded_target)

      if path_under_root?(canonical_project, canonical_git) and
           path_under_root?(canonical_target, canonical_project),
         do: canonical_project,
         else: nil
    end
  end

  @spec path_under_root?(String.t(), String.t()) :: boolean()
  defp path_under_root?(path, root) do
    prefix = if root == "/", do: "/", else: root <> "/"
    path == root or String.starts_with?(path, prefix)
  end

  @spec canonical_path(String.t()) :: String.t()
  defp canonical_path(path) do
    case Minga.Project.Root.canonical_path(path) do
      {:ok, canonical} -> canonical
      _error -> path
    end
  end

  @spec decrement_repo_count(%{String.t() => pos_integer()}, String.t()) :: %{
          String.t() => pos_integer()
        }
  defp decrement_repo_count(counts, git_root) do
    case Map.fetch!(counts, git_root) do
      1 -> Map.delete(counts, git_root)
      n -> Map.put(counts, git_root, n - 1)
    end
  end

  @spec stop_repo(String.t()) :: :ok
  defp stop_repo(git_root) do
    case Git.Repo.lookup(git_root) do
      nil ->
        :ok

      pid ->
        DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
        :ok
    end
  catch
    :exit, _ -> :ok
  end
end
