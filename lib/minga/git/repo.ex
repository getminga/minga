defmodule Minga.Git.Repo do
  @moduledoc """
  Per-repository GenServer that owns repo-wide git state.

  One `Git.Repo` exists per git root, registered via `Minga.Git.Repo.Registry`.
  It caches the working tree status (staged, unstaged, untracked, conflict files),
  the current branch name, and ahead/behind counts relative to the upstream.

  ## Refresh strategy

  Event-driven, not polling. Git.Repo watches worktree metadata for index and HEAD changes, and shared metadata for branch refs, packed refs, and stashes. A fallback refresh on `:buffer_saved` catches missed events.

  ## Event publication

  Publishes `:git_status_changed` on the event bus whenever status changes.
  The status panel, modeline, and other consumers subscribe to this event
  for live updates.
  """

  use GenServer

  alias Minga.Events.GitStatusEvent
  alias Minga.Git
  alias Minga.Git.Metadata
  alias Minga.Git.Repo.Profile
  alias Minga.Git.Repo.StatusSnapshot
  alias Minga.Git.StatusEntry

  @registry Minga.Git.Repo.Registry
  @supervisor Minga.Git.Repo.Supervisor

  @debounce_ms 150

  @enforce_keys [:git_root]
  defstruct [
    :git_root,
    project_root: nil,
    entries_base_path: nil,
    last_broadcast_base_path: nil,
    entries: [],
    entries_complete?: false,
    branch: nil,
    ahead: 0,
    behind: 0,
    head_oid: nil,
    last_commit_message: "",
    last_commit_at: nil,
    stash_count: 0,
    watcher_pid: nil,
    debounce_ref: nil,
    refresh_task: nil,
    refresh_pending?: false,
    awaiting_refresh: [],
    profile: nil,
    degraded?: false,
    degraded_reason: nil,
    events_registry: Minga.Events.default_registry()
  ]

  @typedoc "Git.Repo internal state."
  @type t :: %__MODULE__{
          git_root: String.t(),
          project_root: String.t() | nil,
          entries_base_path: String.t() | nil,
          last_broadcast_base_path: String.t() | nil,
          entries: [StatusEntry.t()],
          entries_complete?: boolean(),
          branch: String.t() | nil,
          ahead: non_neg_integer(),
          behind: non_neg_integer(),
          head_oid: String.t() | nil,
          last_commit_message: String.t(),
          last_commit_at: integer() | nil,
          stash_count: non_neg_integer(),
          watcher_pid: pid() | nil,
          debounce_ref: reference() | nil,
          refresh_task: refresh_task() | nil,
          refresh_pending?: boolean(),
          awaiting_refresh: [GenServer.from()],
          profile: Profile.t() | nil,
          degraded?: boolean(),
          degraded_reason: degraded_reason() | nil,
          events_registry: Minga.Events.registry()
        }

  @typedoc """
  Why the cached status is degraded.

  `:status_timeout` means `git status` exceeded the profile's bounded timeout on
  a full checkout, so the entry list may be missing untracked (and other)
  changes. The UI surfaces this so the omission is visible, never silent.
  """
  @type degraded_reason :: :status_timeout

  @typedoc "Options for starting a Git.Repo process."
  @type start_opt ::
          {:git_root, String.t()}
          | {:project_root, String.t() | nil}
          | {:events_registry, Minga.Events.registry()}

  @typedoc "Summary of repo status for display."
  @type summary :: %{
          branch: String.t() | nil,
          ahead: non_neg_integer(),
          behind: non_neg_integer(),
          staged_count: non_neg_integer(),
          unstaged_count: non_neg_integer(),
          untracked_count: non_neg_integer(),
          conflict_count: non_neg_integer(),
          last_commit_message: String.t(),
          stash_count: non_neg_integer(),
          entries_complete?: boolean(),
          degraded?: boolean(),
          degraded_reason: degraded_reason() | nil
        }

  @typedoc "Cached status entries, their path base, and branch metadata."
  @type status_snapshot :: StatusSnapshot.t()

  # ── Client API ─────────────────────────────────────────────────────────

  @doc "Starts a Git.Repo for the given git root."
  @spec start_link([start_opt()]) :: GenServer.on_start()
  def start_link(opts) do
    git_root = Keyword.fetch!(opts, :git_root)
    name = {:via, Registry, {@registry, git_root}}
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "Returns the child spec for supervision."
  @spec child_spec([start_opt()]) :: Supervisor.child_spec()
  def child_spec(opts) do
    git_root = Keyword.fetch!(opts, :git_root)

    %{
      id: {__MODULE__, git_root},
      start: {__MODULE__, :start_link, [opts]},
      restart: :transient
    }
  end

  @doc """
  Looks up the Git.Repo process for a git root.

  Returns the pid or nil if no repo is tracked for that root, including when the git services are not running (minimal mode).
  """
  @spec lookup(String.t()) :: pid() | nil
  def lookup(git_root) when is_binary(git_root) do
    if services_running?(), do: lookup_alive(git_root)
  end

  @spec lookup_alive(String.t()) :: pid() | nil
  defp lookup_alive(git_root) do
    case Registry.lookup(@registry, git_root) do
      [{pid, _}] -> if Process.alive?(pid), do: pid
      [] -> nil
    end
  end

  @doc """
  Ensures a Git.Repo process exists for the given git root.

  Returns `{:ok, pid}` if one already exists or was started successfully,
  or `{:error, reason}` if it couldn't be started. Returns `{:error, :git_services_not_running}` when the git services are not running (minimal mode).
  """
  @spec ensure_started(String.t(), String.t() | nil, Minga.Events.registry()) ::
          {:ok, pid()} | {:error, term()}
  def ensure_started(
        git_root,
        project_root \\ nil,
        events_registry \\ Minga.Events.default_registry()
      )
      when is_binary(git_root) do
    cond do
      pid = lookup(git_root) ->
        ensure_scope_covers(pid, git_root, project_root, events_registry)

      not services_running?() ->
        {:error, :git_services_not_running}

      true ->
        start_repo_child(git_root, project_root, events_registry)
    end
  end

  @spec ensure_scope_covers(
          pid(),
          String.t(),
          String.t() | nil,
          Minga.Events.registry(),
          non_neg_integer()
        ) :: {:ok, pid()} | {:error, term()}
  defp ensure_scope_covers(pid, git_root, project_root, events_registry, retries \\ 1) do
    requested_scope = normalize_project_scope(git_root, project_root)

    if scope_covered_in_registry?(git_root, pid, requested_scope) do
      {:ok, pid}
    else
      widen_existing_repo(pid, git_root, project_root, requested_scope, events_registry, retries)
    end
  end

  @spec widen_existing_repo(
          pid(),
          String.t(),
          String.t() | nil,
          String.t() | nil,
          Minga.Events.registry(),
          non_neg_integer()
        ) :: {:ok, pid()} | {:error, term()}
  defp widen_existing_repo(pid, git_root, project_root, requested_scope, events_registry, retries) do
    case GenServer.call(pid, {:widen_scope, requested_scope}) do
      :ok -> {:ok, pid}
    end
  catch
    :exit, {:timeout, _} ->
      {:error, :timeout}

    :exit, _reason when retries > 0 ->
      start_repo_child(git_root, project_root, events_registry, retries - 1)

    :exit, reason ->
      {:error, reason}
  end

  @spec start_repo_child(
          String.t(),
          String.t() | nil,
          Minga.Events.registry(),
          non_neg_integer()
        ) :: {:ok, pid()} | {:error, term()}
  defp start_repo_child(git_root, project_root, events_registry, retries \\ 1) do
    if services_running?() do
      case DynamicSupervisor.start_child(
             @supervisor,
             {__MODULE__,
              git_root: git_root, project_root: project_root, events_registry: events_registry}
           ) do
        {:error, {:already_started, existing_pid}} ->
          ensure_scope_covers(existing_pid, git_root, project_root, events_registry, retries)

        other ->
          other
      end
    else
      {:error, :git_services_not_running}
    end
  end

  @doc "Returns the cached status entries."
  @spec status(GenServer.server()) :: [StatusEntry.t()]
  def status(server) do
    GenServer.call(server, :status)
  end

  @doc "Returns cached status for the tracked repo containing `path`, without shelling out to git. Answers `:not_tracked` when the git services are not running."
  @spec cached_status_for_path(String.t()) :: {:ok, status_snapshot()} | :not_tracked
  def cached_status_for_path(path) when is_binary(path) do
    case tracked_repo_entry_for_path(path) do
      nil -> :not_tracked
      {_git_root, _pid, %StatusSnapshot{} = snapshot} -> {:ok, snapshot}
      {_git_root, pid, _uninitialized} -> {:ok, status_snapshot(pid)}
    end
  catch
    :exit, _ -> :not_tracked
  end

  @doc """
  Returns the last published status for the tracked repo containing `path` directly from ETS without calling the repo process.

  Returns `{:ok, snapshot}` once the repo has refreshed, `:pending` when a live repo process is registered without a published snapshot yet, or `:not_tracked`.
  """
  @spec resident_status_for_path(String.t()) ::
          {:ok, status_snapshot()} | :pending | :not_tracked
  def resident_status_for_path(path) when is_binary(path) do
    case tracked_repo_entry_for_path(path) do
      {_git_root, _pid, %StatusSnapshot{} = snapshot} -> {:ok, snapshot}
      {_git_root, _pid, _uninitialized} -> :pending
      nil -> :not_tracked
    end
  end

  @doc "Returns the longest tracked git root containing `path` directly from Registry ETS without calling any repo process or copying cached snapshots."
  @spec tracked_git_root_for_path(String.t()) :: String.t() | nil
  def tracked_git_root_for_path(path) when is_binary(path) do
    case tracked_repo_for_path(path) do
      {git_root, _pid} -> git_root
      nil -> nil
    end
  end

  @doc "Returns cached entries, their path base, and branch metadata in one read."
  @spec status_snapshot(GenServer.server()) :: status_snapshot()
  def status_snapshot(server) do
    GenServer.call(server, :status_snapshot)
  end

  @doc "Returns the current branch name."
  @spec branch(GenServer.server()) :: String.t() | nil
  def branch(server) do
    GenServer.call(server, :branch)
  end

  @doc "Returns a summary of the repo status."
  @spec summary(GenServer.server()) :: summary()
  def summary(server) do
    GenServer.call(server, :summary)
  end

  @doc """
  Returns whether the cached status is degraded and why.

  `{true, reason}` means the last `git status` was trimmed (e.g. timed out on a
  full checkout) so untracked or other changes may be missing. `{false, nil}`
  means the cache is complete.
  """
  @spec degraded(GenServer.server()) :: {boolean(), degraded_reason() | nil}
  def degraded(server) do
    GenServer.call(server, :degraded)
  end

  @doc """
  Returns the cached degradation flag and reason for the tracked repo containing `path`.

  Does not fetch the status entries, refresh the cache, or start a repo.
  Returns `:not_tracked` if no live repo matches or the call exits.
  """
  @spec cached_degraded_for_path(String.t()) ::
          {:ok, {boolean(), degraded_reason() | nil}} | :not_tracked
  def cached_degraded_for_path(path) when is_binary(path) do
    case tracked_repo_for_path(path) do
      nil -> :not_tracked
      {_git_root, pid} -> {:ok, degraded(pid)}
    end
  catch
    :exit, _ -> :not_tracked
  end

  @doc "Forces a status refresh. Used after staging/committing operations."
  @spec refresh(GenServer.server()) :: :ok
  def refresh(server) do
    GenServer.cast(server, :refresh)
  end

  @doc "Blocks until the repo has no in-flight or pending refresh work."
  @spec await_refresh(GenServer.server()) :: :ok
  def await_refresh(server) do
    GenServer.call(server, :await_refresh, 5_000)
  end

  # ── GenServer Callbacks ────────────────────────────────────────────────

  @impl true
  @spec init(keyword()) :: {:ok, t()}
  def init(opts) do
    git_root = Keyword.fetch!(opts, :git_root)
    project_root = normalize_project_scope(git_root, Keyword.get(opts, :project_root))
    events_registry = Keyword.get(opts, :events_registry, Minga.Events.default_registry())

    Minga.Events.subscribe(:buffer_saved, events_registry)

    state = %__MODULE__{
      git_root: git_root,
      project_root: project_root,
      entries_base_path: project_root || git_root,
      events_registry: events_registry
    }

    state = start_git_watcher(state)
    send(self(), :initial_refresh)

    Minga.Log.debug(:editor, "[Git.Repo] started for #{git_root}")

    {:ok, state}
  end

  @impl true
  @spec handle_call(term(), GenServer.from(), t()) :: {:reply, term(), t()}
  def handle_call(:status, _from, state) do
    {:reply, state.entries, state}
  end

  def handle_call(:status_snapshot, _from, state) do
    {:reply, StatusSnapshot.new(cached_status_fields(state)), state}
  end

  def handle_call(:branch, _from, state) do
    {:reply, state.branch, state}
  end

  def handle_call(:summary, _from, state) do
    summary = build_summary(state)
    {:reply, summary, state}
  end

  def handle_call(:degraded, _from, state) do
    {:reply, {state.degraded?, state.degraded_reason}, state}
  end

  def handle_call(
        :await_refresh,
        _from,
        %{refresh_task: nil, refresh_pending?: false, debounce_ref: nil} = state
      ) do
    {:reply, :ok, state}
  end

  def handle_call(:await_refresh, from, state) do
    {:noreply, %{state | awaiting_refresh: [from | state.awaiting_refresh]}}
  end

  def handle_call({:widen_scope, requested_scope}, _from, state) do
    widened = widen_project_scope(state.git_root, state.project_root, requested_scope)

    if widened == state.project_root do
      {:reply, :ok, state}
    else
      state =
        %{state | project_root: widened}
        |> cancel_debounce()
        |> request_refresh()

      {:reply, :ok, state}
    end
  end

  @impl true
  @spec handle_cast(term(), t()) :: {:noreply, t()}
  def handle_cast(:refresh, state) do
    {:noreply, request_refresh(state)}
  end

  @impl true
  @spec handle_info(term(), t()) :: {:noreply, t()}
  def handle_info(:initial_refresh, state) do
    {:noreply, request_refresh(state)}
  end

  def handle_info(
        {:refresh_result, pid, result},
        %{refresh_task: %{pid: pid, ref: ref, project_root: task_scope}} = state
      ) do
    Process.demonitor(ref, [:flush])

    state =
      if task_scope == state.project_root do
        state
        |> clear_refresh_task()
        |> apply_refresh_result(result)
      else
        clear_refresh_task(state)
      end
      |> maybe_run_pending_refresh()
      |> reply_refresh_waiters_if_idle()

    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{refresh_task: %{ref: ref}} = state) do
    Minga.Log.warning(
      :editor,
      "[Git.Repo] refresh failed for #{state.git_root}: #{inspect(reason)}"
    )

    state =
      state
      |> clear_refresh_task()
      |> maybe_run_pending_refresh()
      |> reply_refresh_waiters_if_idle()

    {:noreply, state}
  end

  def handle_info({:file_event, _watcher_pid, {path, _events}}, state) do
    path_str = to_string(path)

    if refresh_path?(path_str) do
      {:noreply, schedule_debounce(state)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:file_event, _watcher_pid, :stop}, state) do
    Minga.Log.warning(:editor, "[Git.Repo] file watcher stopped, restarting")
    state = start_git_watcher(state)
    {:noreply, state}
  end

  def handle_info(:debounce_refresh, state) do
    {:noreply, state |> cancel_debounce() |> request_refresh()}
  end

  def handle_info(
        {:minga_event, :buffer_saved, %Minga.Events.BufferEvent{path: path}},
        state
      ) do
    # Fallback refresh: if a saved file is inside our git root, refresh
    if String.starts_with?(Path.expand(path), state.git_root) do
      {:noreply, schedule_debounce(state)}
    else
      {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  @spec terminate(term(), t()) :: :ok
  def terminate(_reason, state) do
    stop_refresh_task(state)
    stop_git_watcher(state)
    :ok
  end

  # ── Private ────────────────────────────────────────────────────────────

  @spec tracked_repo_for_path(String.t()) :: {String.t(), pid()} | nil
  defp tracked_repo_for_path(path) do
    if services_running?() do
      path = Path.expand(path)

      @registry
      |> Registry.select([{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
      |> Stream.filter(fn {git_root, pid} ->
        is_binary(git_root) and path_under_root?(path, git_root) and Process.alive?(pid)
      end)
      |> Enum.max_by(fn {git_root, _pid} -> byte_size(git_root) end, fn -> nil end)
    end
  end

  @spec tracked_repo_entry_for_path(String.t()) :: {String.t(), pid(), term()} | nil
  defp tracked_repo_entry_for_path(path) do
    with {git_root, pid} <- tracked_repo_for_path(path),
         [{^pid, value}] <- Registry.lookup(@registry, git_root) do
      {git_root, pid, value}
    else
      _missing -> nil
    end
  end

  @spec scope_covered_in_registry?(String.t(), pid(), String.t() | nil) :: boolean()
  defp scope_covered_in_registry?(git_root, pid, requested_scope) do
    case Registry.lookup(@registry, git_root) do
      [{^pid, %StatusSnapshot{entry_base_path: current_base}}] ->
        scope_covers?(git_root, current_base, requested_scope)

      _uninitialized ->
        false
    end
  end

  @spec scope_covers?(String.t(), String.t() | nil, String.t() | nil) :: boolean()
  defp scope_covers?(git_root, current_scope, requested_scope) do
    current = normalize_project_scope(git_root, current_scope)
    requested = normalize_project_scope(git_root, requested_scope)

    cond do
      is_nil(current) -> true
      is_nil(requested) -> false
      true -> path_under_scope?(requested, current)
    end
  end

  @spec widen_project_scope(String.t(), String.t() | nil, String.t() | nil) :: String.t() | nil
  defp widen_project_scope(git_root, current_scope, requested_scope) do
    current = normalize_project_scope(git_root, current_scope)
    requested = normalize_project_scope(git_root, requested_scope)

    cond do
      is_nil(current) or is_nil(requested) -> nil
      path_under_scope?(requested, current) -> current
      path_under_scope?(current, requested) -> requested
      true -> nil
    end
  end

  @spec normalize_project_scope(String.t(), String.t() | nil) :: String.t() | nil
  defp normalize_project_scope(_git_root, nil), do: nil

  defp normalize_project_scope(git_root, project_root) do
    expanded_project = Path.expand(project_root)
    expanded_git = Path.expand(git_root)
    canonical_git = canonical_path(expanded_git)

    case Minga.Project.Root.canonical_path(expanded_project) do
      {:ok, ^canonical_git} ->
        nil

      {:ok, canonical_project} ->
        if path_under_root?(canonical_project, canonical_git), do: canonical_project, else: nil

      {:error, _reason} ->
        synthetic_project_scope(expanded_project, expanded_git)
    end
  end

  @spec synthetic_project_scope(String.t(), String.t()) :: String.t() | nil
  defp synthetic_project_scope(expanded_project, expanded_git) do
    if expanded_project != expanded_git and path_under_root?(expanded_project, expanded_git),
      do: expanded_project,
      else: nil
  end

  @spec path_under_scope?(String.t(), String.t()) :: boolean()
  defp path_under_scope?(path, scope) do
    expanded_path = Path.expand(path)
    expanded_scope = Path.expand(scope)

    path_under_root?(expanded_path, expanded_scope) or
      path_under_root?(canonical_path(expanded_path), canonical_path(expanded_scope))
  end

  @spec canonical_path(String.t()) :: String.t()
  defp canonical_path(path) do
    case Minga.Project.Root.canonical_path(path) do
      {:ok, canonical} -> canonical
      _error -> path
    end
  end

  # Minimal mode does not start `Minga.Services.Supervisor`, so the registry may not exist.
  # `Registry` raises ArgumentError for an unknown name, so ask whether it is running first.
  @spec services_running?() :: boolean()
  defp services_running?, do: is_pid(Process.whereis(@registry))

  @spec path_under_root?(String.t(), String.t()) :: boolean()
  defp path_under_root?(path, root) do
    expanded_root = Path.expand(root)
    path == expanded_root or String.starts_with?(path, path_prefix(expanded_root))
  end

  @spec path_prefix(String.t()) :: String.t()
  defp path_prefix("/"), do: "/"
  defp path_prefix(root), do: root <> "/"

  @spec entry_base_path(t()) :: String.t()
  defp entry_base_path(%{entries_base_path: base}) when is_binary(base), do: base
  defp entry_base_path(%{project_root: root}) when is_binary(root), do: root
  defp entry_base_path(%{git_root: root}), do: root

  @spec cached_status_fields(t()) :: map()
  defp cached_status_fields(state) do
    %{
      git_root: state.git_root,
      entry_base_path: entry_base_path(state),
      entries: state.entries,
      branch: state.branch,
      ahead: state.ahead,
      behind: state.behind,
      head_oid: state.head_oid,
      last_commit_message: state.last_commit_message,
      last_commit_at: state.last_commit_at,
      stash_count: state.stash_count,
      entries_complete?: state.entries_complete?,
      degraded?: state.degraded?,
      degraded_reason: state.degraded_reason
    }
  end

  @typep refresh_task :: %{pid: pid(), ref: reference(), project_root: String.t() | nil}
  @typep fetch_result(value) :: {:ok, value} | :error

  @typep status_result :: %{
           entries: fetch_result([StatusEntry.t()]),
           degraded?: boolean(),
           degraded_reason: degraded_reason() | nil
         }

  @typep refresh_result :: %{
           profile: Profile.t(),
           status: status_result(),
           branch: fetch_result(String.t() | nil),
           ahead_behind: fetch_result({non_neg_integer(), non_neg_integer()}),
           head_commit: fetch_result({String.t(), String.t(), integer() | nil}),
           stash_count: fetch_result(non_neg_integer())
         }

  @spec request_refresh(t()) :: t()
  defp request_refresh(%{refresh_task: nil} = state), do: start_refresh_task(state)
  defp request_refresh(state), do: %{state | refresh_pending?: true}

  @spec start_refresh_task(t()) :: t()
  defp start_refresh_task(state) do
    task =
      async_refresh(state.git_root, state.project_root, state.profile)
      |> Map.put(:project_root, state.project_root)

    %{state | refresh_task: task, refresh_pending?: false}
  end

  @spec async_refresh(String.t(), String.t() | nil, Profile.t() | nil) ::
          %{pid: pid(), ref: reference()}
  defp async_refresh(git_root, project_root, profile) do
    fun = fn -> build_refresh_result(git_root, project_root, profile) end

    case Process.whereis(Minga.Eval.TaskSupervisor) do
      nil -> monitored_process(fun)
      _pid -> supervised_monitored_process(Minga.Eval.TaskSupervisor, fun)
    end
  end

  @spec supervised_monitored_process(atom(), (-> term())) :: %{pid: pid(), ref: reference()}
  defp supervised_monitored_process(supervisor, fun) when is_atom(supervisor) do
    owner = self()

    case Task.Supervisor.start_child(supervisor, fn ->
           send(owner, {:refresh_result, self(), fun.()})
         end) do
      {:ok, pid} -> %{pid: pid, ref: Process.monitor(pid)}
      {:error, _reason} -> monitored_process(fun)
    end
  end

  @spec monitored_process((-> term())) :: %{pid: pid(), ref: reference()}
  defp monitored_process(fun) when is_function(fun, 0) do
    owner = self()
    {pid, ref} = spawn_monitor(fn -> send(owner, {:refresh_result, self(), fun.()}) end)
    %{pid: pid, ref: ref}
  end

  @spec build_refresh_result(String.t(), String.t() | nil, Profile.t() | nil) :: refresh_result()
  defp build_refresh_result(git_root, project_root, profile) do
    profile = profile || Profile.detect(git_root)

    %{
      profile: profile,
      status: fetch_status(git_root, project_root, profile),
      branch: fetch_branch(git_root),
      ahead_behind: fetch_ahead_behind(git_root),
      head_commit: Git.head_commit_with_time(git_root),
      stash_count: fetch_stash_count(git_root)
    }
  end

  @spec clear_refresh_task(t()) :: t()
  defp clear_refresh_task(state), do: %{state | refresh_task: nil}

  @spec maybe_run_pending_refresh(t()) :: t()
  defp maybe_run_pending_refresh(%{refresh_pending?: true} = state), do: request_refresh(state)
  defp maybe_run_pending_refresh(state), do: state

  @spec reply_refresh_waiters_if_idle(t()) :: t()
  defp reply_refresh_waiters_if_idle(
         %{refresh_task: nil, refresh_pending?: false, debounce_ref: nil} = state
       ) do
    Enum.each(state.awaiting_refresh, &GenServer.reply(&1, :ok))
    %{state | awaiting_refresh: []}
  end

  defp reply_refresh_waiters_if_idle(state), do: state

  @spec apply_refresh_result(t(), refresh_result()) :: t()
  defp apply_refresh_result(old_state, result) do
    # On a degraded (timed-out) status we keep the previously cached entries
    # rather than dropping them, so the file list stays visible while the
    # degraded flag tells the user it may be incomplete.
    {entries, entries_base_path, entries_complete?} =
      next_entries_and_base(result.status.entries, old_state)

    branch = fetched_or_current(result.branch, old_state.branch)

    {ahead, behind} =
      fetched_or_current(result.ahead_behind, {old_state.ahead, old_state.behind})

    {head_oid, last_commit_message, last_commit_at} =
      fetched_or_current(
        result.head_commit,
        {old_state.head_oid, old_state.last_commit_message, old_state.last_commit_at}
      )

    stash_count = fetched_or_current(result.stash_count, old_state.stash_count)

    state = %{
      old_state
      | entries: entries,
        entries_base_path: entries_base_path,
        entries_complete?: entries_complete?,
        branch: branch,
        ahead: ahead,
        behind: behind,
        head_oid: head_oid,
        last_commit_message: last_commit_message,
        last_commit_at: last_commit_at,
        stash_count: stash_count,
        profile: result.profile,
        degraded?: result.status.degraded?,
        degraded_reason: result.status.degraded_reason
    }

    publish_registry_snapshot(state)
    state = maybe_broadcast_status_changed(old_state, state)
    maybe_broadcast_head_changed(old_state, state)
    state
  end

  @spec maybe_broadcast_status_changed(t(), t()) :: t()
  defp maybe_broadcast_status_changed(old_state, state) do
    if status_snapshot_changed?(old_state, state) do
      Minga.Events.broadcast(
        :git_status_changed,
        struct!(GitStatusEvent, cached_status_fields(state)),
        state.events_registry
      )

      %{state | last_broadcast_base_path: state.entries_base_path}
    else
      state
    end
  end

  @spec status_snapshot_changed?(t(), t()) :: boolean()
  defp status_snapshot_changed?(old_state, state) do
    old_snapshot =
      {old_state.entries, state.last_broadcast_base_path, old_state.entries_complete?,
       old_state.branch, old_state.ahead, old_state.behind, old_state.head_oid,
       old_state.last_commit_message, old_state.last_commit_at, old_state.stash_count,
       old_state.degraded?}

    new_snapshot =
      {state.entries, state.entries_base_path, state.entries_complete?, state.branch, state.ahead,
       state.behind, state.head_oid, state.last_commit_message, state.last_commit_at,
       state.stash_count, state.degraded?}

    old_snapshot != new_snapshot
  end

  @spec maybe_broadcast_head_changed(t(), t()) :: :ok
  defp maybe_broadcast_head_changed(old_state, state) do
    if state.head_oid != old_state.head_oid or state.branch != old_state.branch do
      Minga.Events.broadcast(
        :git_head_changed,
        %Minga.Events.GitHeadEvent{
          git_root: state.git_root,
          head_oid: state.head_oid,
          branch: state.branch
        },
        state.events_registry
      )
    end

    :ok
  end

  @spec publish_registry_snapshot(t()) :: :ok
  defp publish_registry_snapshot(state) do
    if services_running?() do
      snapshot = StatusSnapshot.new(cached_status_fields(state))
      _ = Registry.update_value(@registry, state.git_root, fn _previous -> snapshot end)
    end

    :ok
  end

  @spec refresh_path?(String.t()) :: boolean()
  defp refresh_path?(path_str) do
    basename = Path.basename(path_str)

    git_status_file?(basename) or String.contains?(path_str, "/refs/heads/") or
      String.ends_with?(path_str, "/refs/stash")
  end

  @spec git_status_file?(String.t()) :: boolean()
  defp git_status_file?(basename) do
    basename in ["index", "HEAD", "MERGE_HEAD", "REBASE_HEAD", "packed-refs"]
  end

  @spec next_entries_and_base(fetch_result([StatusEntry.t()]), t()) ::
          {[StatusEntry.t()], String.t() | nil, boolean()}
  defp next_entries_and_base({:ok, entries}, state),
    do: {entries, state.project_root || state.git_root, true}

  defp next_entries_and_base(:error, state),
    do: {state.entries, state.entries_base_path, false}

  @spec fetched_or_current(fetch_result(value), value) :: value when value: term()
  defp fetched_or_current({:ok, value}, _current), do: value
  defp fetched_or_current(:error, current), do: current

  @spec fetch_status(String.t(), String.t() | nil, Profile.t()) :: status_result()
  defp fetch_status(git_root, project_root, %Profile{} = profile) do
    with {:ok, entries} <-
           Git.status(git_root,
             untracked_mode: profile.untracked_mode,
             timeout_ms: profile.timeout_ms
           ),
         {:ok, expanded} <- expand_untracked_dirs(entries, git_root, profile) do
      # A clean run clears any prior degraded flag.
      %{
        entries: {:ok, maybe_relativize_paths(expanded, git_root, project_root)},
        degraded?: false,
        degraded_reason: nil
      }
    else
      {:error, reason} ->
        status_error_result(reason, profile)
    end
  end

  # A status timeout on a full checkout (untracked_mode: :normal) means results
  # were trimmed while untracked files were in scope. We keep the previously
  # cached entries (handled in apply_refresh_result) and flag the cache degraded
  # so the UI shows it, rather than silently dropping untracked visibility.
  @spec expand_untracked_dirs([StatusEntry.t()], String.t(), Profile.t()) ::
          {:ok, [StatusEntry.t()]} | {:error, String.t()}
  defp expand_untracked_dirs(entries, _git_root, %Profile{sparse?: true}), do: {:ok, entries}

  defp expand_untracked_dirs(entries, git_root, %Profile{} = profile) do
    case Enum.split_with(entries, &untracked_dir_entry?/1) do
      {[], _rest} ->
        {:ok, entries}

      {dir_entries, non_dir_entries} ->
        dir_paths = Enum.map(dir_entries, & &1.path)

        case Git.untracked_files(git_root, dir_paths, timeout_ms: profile.timeout_ms) do
          {:ok, files} ->
            {:ok, merge_expanded_untracked_dirs(non_dir_entries, dir_entries, files)}

          :unsupported ->
            {:ok, entries}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @spec untracked_dir_entry?(StatusEntry.t()) :: boolean()
  defp untracked_dir_entry?(%StatusEntry{status: :untracked, path: path}),
    do: String.ends_with?(path, "/")

  defp untracked_dir_entry?(%StatusEntry{}), do: false

  @spec merge_expanded_untracked_dirs([StatusEntry.t()], [StatusEntry.t()], [String.t()]) ::
          [StatusEntry.t()]
  defp merge_expanded_untracked_dirs(non_dir_entries, dir_entries, files) do
    file_entries =
      Enum.map(files, &%StatusEntry{path: &1, status: :untracked, staged: false})

    unexpanded =
      unmatched_dir_entries(dir_entries, files)

    non_dir_entries ++ unexpanded ++ file_entries
  end

  @spec unmatched_dir_entries([StatusEntry.t()], [String.t()]) :: [StatusEntry.t()]
  defp unmatched_dir_entries(dir_entries, files) do
    initial_keys = MapSet.new(dir_entries, &String.trim_trailing(&1.path, "/"))

    remaining =
      Enum.reduce_while(files, initial_keys, fn file, acc ->
        next = drop_matching_ancestors(file, acc)
        if MapSet.size(next) == 0, do: {:halt, next}, else: {:cont, next}
      end)

    if MapSet.size(remaining) == 0 do
      []
    else
      Enum.filter(dir_entries, &MapSet.member?(remaining, String.trim_trailing(&1.path, "/")))
    end
  end

  @spec drop_matching_ancestors(String.t(), MapSet.t(String.t())) :: MapSet.t(String.t())
  defp drop_matching_ancestors(file, remaining) do
    candidate =
      if String.ends_with?(file, "/"),
        do: String.trim_trailing(file, "/"),
        else: Path.dirname(file)

    drop_ancestors_from_set(candidate, remaining)
  end

  @spec drop_ancestors_from_set(String.t(), MapSet.t(String.t())) :: MapSet.t(String.t())
  defp drop_ancestors_from_set(".", remaining), do: remaining
  defp drop_ancestors_from_set("/", remaining), do: remaining

  defp drop_ancestors_from_set(dir, remaining) do
    updated = MapSet.delete(remaining, dir)
    parent = Path.dirname(dir)
    if parent == dir, do: updated, else: drop_ancestors_from_set(parent, updated)
  end

  @spec status_error_result(String.t(), Profile.t()) :: status_result()
  defp status_error_result(reason, profile) do
    if status_timed_out?(reason) and Profile.degrades_visibly?(profile) do
      Minga.Log.warning(:editor, "[Git.Repo] status degraded (timeout): #{reason}")
      %{entries: :error, degraded?: true, degraded_reason: :status_timeout}
    else
      Minga.Log.warning(:editor, "[Git.Repo] status failed: #{reason}")
      %{entries: :error, degraded?: false, degraded_reason: nil}
    end
  end

  @spec status_timed_out?(String.t()) :: boolean()
  defp status_timed_out?(reason), do: String.contains?(reason, "timed out")

  @spec fetch_branch(String.t()) :: fetch_result(String.t() | nil)
  defp fetch_branch(git_root) do
    Git.current_branch(git_root)
  end

  @spec fetch_ahead_behind(String.t()) :: fetch_result({non_neg_integer(), non_neg_integer()})
  defp fetch_ahead_behind(git_root) do
    case Git.ahead_behind(git_root) do
      {:ok, ahead, behind} -> {:ok, {ahead, behind}}
      :error -> :error
    end
  end

  @spec fetch_stash_count(String.t()) :: fetch_result(non_neg_integer())
  defp fetch_stash_count(git_root) do
    case Git.stash_list(git_root) do
      {:ok, entries} -> {:ok, Enum.count(entries)}
      {:error, reason} -> log_stash_count_failure(reason)
    end
  end

  @spec log_stash_count_failure(String.t()) :: :error
  defp log_stash_count_failure(reason) do
    Minga.Log.warning(:editor, "[Git.Repo] stash list failed: #{reason}")
    :error
  end

  @spec maybe_relativize_paths([StatusEntry.t()], String.t(), String.t() | nil) :: [
          StatusEntry.t()
        ]
  defp maybe_relativize_paths(entries, _git_root, nil), do: entries

  defp maybe_relativize_paths(entries, git_root, project_root) when git_root == project_root,
    do: entries

  defp maybe_relativize_paths(entries, git_root, project_root) do
    # In a monorepo, git root might be /repo and project root /repo/apps/my_app.
    # Convert paths from git-relative to project-relative for display.
    prefix = relative_project_prefix(project_root, git_root)

    for entry <- entries,
        String.starts_with?(entry.path, prefix),
        do: %{entry | path: String.replace_prefix(entry.path, prefix, "")}
  end

  @spec relative_project_prefix(String.t(), String.t()) :: String.t()
  defp relative_project_prefix(project_root, git_root) do
    if path_under_root?(project_root, git_root) do
      Path.relative_to(project_root, git_root) <> "/"
    else
      Path.relative_to(canonical_path(project_root), canonical_path(git_root)) <> "/"
    end
  end

  @spec build_summary(t()) :: summary()
  defp build_summary(state) do
    counts =
      Enum.reduce(state.entries, %{staged: 0, unstaged: 0, untracked: 0, conflict: 0}, fn entry,
                                                                                          acc ->
        case {entry.status, entry.staged} do
          {:conflict, _} -> %{acc | conflict: acc.conflict + 1}
          {:untracked, _} -> %{acc | untracked: acc.untracked + 1}
          {_, true} -> %{acc | staged: acc.staged + 1}
          {_, false} -> %{acc | unstaged: acc.unstaged + 1}
        end
      end)

    %{
      branch: state.branch,
      ahead: state.ahead,
      behind: state.behind,
      staged_count: counts.staged,
      unstaged_count: counts.unstaged,
      untracked_count: counts.untracked,
      conflict_count: counts.conflict,
      last_commit_message: state.last_commit_message,
      stash_count: state.stash_count,
      entries_complete?: state.entries_complete?,
      degraded?: state.degraded?,
      degraded_reason: state.degraded_reason
    }
  end

  @spec start_git_watcher(t()) :: t()
  defp start_git_watcher(state) do
    git_dir = Metadata.directory(state.git_root)

    if File.dir?(git_dir) do
      do_start_git_watcher(state, watch_directories(git_dir))
    else
      state
    end
  end

  @spec watch_directories(String.t()) :: [String.t()]
  defp watch_directories(git_dir) do
    with {:ok, pointer} <- File.read(Path.join(git_dir, "commondir")),
         relative when relative != "" <- String.trim(pointer) do
      common_dir = Path.expand(relative, git_dir)

      if common_dir != git_dir and File.dir?(common_dir),
        do: [git_dir, common_dir],
        else: [git_dir]
    else
      _unavailable -> [git_dir]
    end
  end

  @spec do_start_git_watcher(t(), [String.t()]) :: t()
  defp do_start_git_watcher(state, directories) do
    case FileSystem.start_link(dirs: directories) do
      {:ok, pid} ->
        FileSystem.subscribe(pid)
        %{state | watcher_pid: pid}

      {:error, reason} ->
        Minga.Log.warning(:editor, "[Git.Repo] failed to start .git watcher: #{inspect(reason)}")
        state

      :ignore ->
        state
    end
  end

  @spec stop_refresh_task(t()) :: :ok
  defp stop_refresh_task(%{refresh_task: nil}), do: :ok

  defp stop_refresh_task(%{refresh_task: %{pid: pid, ref: ref}}) do
    Process.demonitor(ref, [:flush])
    Process.exit(pid, :kill)
    :ok
  end

  @spec stop_git_watcher(t()) :: :ok
  defp stop_git_watcher(%{watcher_pid: nil}), do: :ok

  defp stop_git_watcher(%{watcher_pid: pid}) do
    GenServer.stop(pid)
  catch
    :exit, _ -> :ok
  end

  @spec cancel_debounce(t()) :: t()
  defp cancel_debounce(%{debounce_ref: nil} = state), do: state

  defp cancel_debounce(%{debounce_ref: ref} = state) do
    Process.cancel_timer(ref)
    %{state | debounce_ref: nil}
  end

  @spec schedule_debounce(t()) :: t()
  defp schedule_debounce(%{debounce_ref: nil} = state) do
    ref = Process.send_after(self(), :debounce_refresh, @debounce_ms)
    %{state | debounce_ref: ref}
  end

  defp schedule_debounce(%{debounce_ref: existing_ref} = state)
       when is_reference(existing_ref) do
    Process.cancel_timer(existing_ref)
    ref = Process.send_after(self(), :debounce_refresh, @debounce_ms)
    %{state | debounce_ref: ref}
  end
end
