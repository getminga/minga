defmodule MingaAgent.SessionManager do
  @moduledoc """
  Owns agent session lifecycle independently of any UI.

  Maps stable session IDs to session PIDs. Local scratch sessions still use
  human-readable generated IDs (e.g., `"session-1"`), while remote attach sessions
  pass a deterministic `:session_id` derived from their server-side working directory.
  Sessions are started via a configurable `DynamicSupervisor`, which defaults
  to `MingaAgent.Supervisor`, and monitored here. When a session dies or
  restarts, the manager broadcasts lifecycle events so the Editor (or any
  subscriber) can react without monitoring PIDs directly.
  """

  use GenServer

  alias MingaAgent.ArtifactStores.Runtime, as: ArtifactRuntime
  alias MingaAgent.Session
  alias MingaAgent.SessionListing
  alias MingaAgent.SessionStore
  alias MingaAgent.Subagent.Handle
  alias MingaAgent.Subagent.Launch
  alias MingaAgent.Subagent.LaunchCustody

  @task_conversation_limit 160

  @doc false
  @spec task_conversation_limit() :: pos_integer()
  def task_conversation_limit, do: @task_conversation_limit

  # ── Types ──────────────────────────────────────────────────────────────────

  @typedoc "Drain lifecycle mode."
  @type drain_mode :: :settle | :now

  @typedoc "Internal drain state when shutting down for an upgrade."
  @type drain_state :: %{
          strategy: drain_mode(),
          pending: MapSet.t(String.t() | LaunchCustody.launch_key()),
          stop_fun: (-> term()),
          stopped?: boolean(),
          writer_failures: MapSet.t(LaunchCustody.launch_key()),
          attempt_failed?: boolean(),
          failure_receipts: MapSet.t({pid(), reference()})
        }

  @typedoc "Internal state of the SessionManager."
  @type state :: %{
          sessions: %{String.t() => session_entry()},
          metadata_listing_timeout: timeout(),
          background_subagents: %{String.t() => Handle.t()},
          background_provider_opts: keyword(),
          identity_reservations: %{String.t() => identity_reservation_entry()},
          identity_reservations_by_owner: %{pid() => String.t()},
          staged_identity_commits: %{reference() => staged_identity_commit_entry()},
          pending_stops: %{pid() => [pending_stop_waiter()]},
          runner_launches: %{reference() => runner_launch()},
          runner_publications: %{reference() => runner_publication()},
          runner_admission: :ets.tid(),
          custody_token: reference(),
          next_id: pos_integer(),
          session_supervisor: GenServer.server(),
          artifact_runtime: ArtifactRuntime.t() | nil,
          startup_task_supervisor: GenServer.server(),
          drain: drain_state() | nil
        }
  @type identity_reservation :: {String.t(), reference()}
  @type staged_identity_commit :: {:staged, reference()}
  @typep identity_reservation_entry :: %{
           owner_pid: pid(),
           source_id: String.t(),
           reference: reference(),
           token: String.t()
         }
  @typep staged_identity_commit_entry :: %{
           owner_pid: pid(),
           source_id: String.t(),
           target_id: String.t(),
           reference: reference()
         }
  @typep pending_stop_waiter :: %{
           from: GenServer.from(),
           caller_pid: pid(),
           caller_ref: reference()
         }

  @typedoc "The exact provisional checkout to discard after its child is quiescent."
  @type runner_worktree_cleanup :: LaunchCustody.checkout()

  @typep runner_launch :: %{
           receipt: Launch.t(),
           from: GenServer.from() | nil,
           task: String.t(),
           call: MingaAgent.Tool.Invocation.key() | nil,
           owner_ref: reference(),
           parent_ref: reference(),
           deadline: integer(),
           timer: reference(),
           timer_token: reference(),
           authority: reference(),
           ready_tag: reference() | nil,
           phase: :preparing | :starting | :prepared | :ready | :active | :retiring,
           startup: {String.t(), String.t(), keyword()} | nil,
           handle: Handle.t() | nil
         }

  @typep runner_publication :: %{
           receipt: Launch.t(),
           authority: reference(),
           tag: reference(),
           monitor: reference() | nil,
           boot: reference() | nil
         }

  @typep startup_delivery_phase ::
           :pending
           | {:in_flight, String.t(), reference(), Task.ref(), pid()}
           | {:retry_wait, reference(), reference(), reference()}
           | {:indeterminate, reference(), term()}
  @typep startup_delivery :: %{
           reference: reference(),
           prompt: String.t(),
           attempt: non_neg_integer(),
           phase: startup_delivery_phase()
         }
  @typedoc "Restart bookkeeping for a managed session that is being recovered."
  @type restart_state :: %{
          attempts: pos_integer(),
          window_started_at_ms: integer(),
          timer_ref: reference() | nil,
          timer_token: reference() | nil,
          old_pid: pid(),
          reason: term()
        }

  @typedoc "An entry in the sessions map."
  @type session_entry :: %{
          pid: pid() | nil,
          monitor_ref: reference() | nil,
          provider_pid: pid() | nil,
          provider_monitor_ref: reference() | nil,
          effect_worker_refs: %{pid() => reference()},
          token: String.t(),
          restart_opts: keyword(),
          restart_state: restart_state() | nil,
          stop_pending?: boolean(),
          startup_delivery: startup_delivery() | nil,
          runner_launch: reference() | nil
        }

  # ── Event payload ──────────────────────────────────────────────────────────

  defmodule SessionStoppedEvent do
    @moduledoc "Payload for `:agent_session_stopped` events."
    @enforce_keys [:session_id, :pid, :reason]
    defstruct [:session_id, :pid, :reason]

    @type t :: %__MODULE__{
            session_id: String.t(),
            pid: pid(),
            reason: term()
          }

    @doc "Announces the exact registered Session that stopped."
    @spec broadcast(String.t(), pid(), term()) :: :ok
    def broadcast(session_id, pid, reason) do
      Minga.Buffer.clear_minga_cursors(session_id)

      Minga.Events.broadcast(:agent_session_stopped, %__MODULE__{
        session_id: session_id,
        pid: pid,
        reason: reason
      })
    end
  end

  defmodule SessionRestartedEvent do
    @moduledoc "Payload for `:agent_session_restarted` events."
    @enforce_keys [:session_id, :old_pid, :new_pid, :reason]
    defstruct [:session_id, :old_pid, :new_pid, :reason]

    @type t :: %__MODULE__{
            session_id: String.t(),
            old_pid: pid(),
            new_pid: pid(),
            reason: term()
          }
  end

  @restart_default_base_delay_ms 10
  @restart_default_max_delay_ms 100
  @restart_default_max_attempts 3
  @restart_default_window_ms 60_000
  @metadata_listing_timeout_ms 4_500
  @runner_prepare_timeout_ms 30_000

  # ── Public API ─────────────────────────────────────────────────────────────

  @doc "Starts the SessionManager."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Starts a new agent session with a generated human-readable ID.

  Returns `{:ok, session_id, pid}` on success.
  """
  @spec start_session(keyword()) :: {:ok, String.t(), pid()} | {:error, term()}
  def start_session(opts \\ []) do
    start_session(__MODULE__, opts)
  end

  @doc "Starts a new agent session through the given manager."
  @spec start_session(GenServer.server(), keyword()) ::
          {:ok, String.t(), pid()} | {:error, term()}
  def start_session(manager, opts) do
    GenServer.call(manager, {:start_session, opts})
  end

  @doc """
  Sends a start request without waiting for the session to initialize.

  The caller owns the returned request: it receives the `{:ok, session_id, pid} | {:error, reason}` reply, or the manager's exit, through `:gen_server.check_response/2`.
  """
  @spec request_start_session(GenServer.server(), keyword()) :: :gen_server.request_id()
  def request_start_session(manager \\ __MODULE__, opts) do
    :gen_server.send_request(manager, {:start_session, opts})
  end

  @doc "Registers the provider and external effect workers owned by a managed Session."
  @spec register_effect_workers(GenServer.server(), pid(), pid(), [pid()]) ::
          :ok | {:error, :session_not_found | :provider_mismatch}
  def register_effect_workers(manager, session_pid, provider_pid, worker_pids) do
    GenServer.call(
      manager,
      {:register_effect_workers, session_pid, provider_pid, worker_pids}
    )
  end

  @doc "Reserves an unused durable ID for the managed Session that calls this API."
  @spec reserve_session_identity(GenServer.server(), String.t()) ::
          {:ok, :unchanged | identity_reservation()}
          | {:error,
             :session_not_managed
             | :session_id_in_use
             | {:remote_token_persistence_failed, term()}}
  def reserve_session_identity(manager, target_id) when is_binary(target_id) do
    GenServer.call(manager, {:reserve_session_identity, target_id}, :infinity)
  end

  @doc "Commits the calling Session's reserved ID and transfers its persisted token."
  @spec commit_session_identity(GenServer.server(), identity_reservation()) ::
          :ok | {:error, :stale_identity_reservation}
  def commit_session_identity(manager, reservation) do
    GenServer.call(manager, {:commit_session_identity, reservation}, :infinity)
  end

  @doc "Stages the calling Session's reserved ID commit so a pre-commit storage refusal can restore its original identity."
  @spec begin_session_identity_commit(GenServer.server(), identity_reservation()) ::
          {:ok, staged_identity_commit()} | {:error, :stale_identity_reservation}
  def begin_session_identity_commit(manager, reservation) do
    GenServer.call(manager, {:begin_session_identity_commit, reservation}, :infinity)
  end

  @doc "Finalizes a staged Session identity commit after replacement storage succeeds."
  @spec finish_session_identity_commit(GenServer.server(), staged_identity_commit()) ::
          :ok | {:error, :stale_identity_reservation}
  def finish_session_identity_commit(manager, staged) do
    GenServer.call(manager, {:finish_session_identity_commit, staged}, :infinity)
  end

  @doc "Restores the calling Session's original identity after a staged reload refuses before replacing disk state."
  @spec rollback_session_identity_commit(GenServer.server(), staged_identity_commit()) :: :ok
  def rollback_session_identity_commit(manager, staged) do
    GenServer.call(manager, {:rollback_session_identity_commit, staged}, :infinity)
  end

  @doc "Releases the calling Session's exact reservation without changing its ID."
  @spec abort_session_identity(GenServer.server(), identity_reservation()) :: :ok
  def abort_session_identity(manager, reservation) do
    GenServer.call(manager, {:abort_session_identity, reservation}, :infinity)
  end

  @doc "Starts or returns the stable session with the given ID."
  @spec start_or_get_session(String.t(), keyword()) :: {:ok, String.t(), pid()} | {:error, term()}
  def start_or_get_session(session_id, opts \\ []) when is_binary(session_id) do
    start_or_get_session(__MODULE__, session_id, opts)
  end

  @doc "Starts or returns the stable session with the given ID through the given manager."
  @spec start_or_get_session(GenServer.server(), String.t(), keyword()) ::
          {:ok, String.t(), pid()} | {:error, term()}
  def start_or_get_session(manager, session_id, opts) when is_binary(session_id) do
    GenServer.call(manager, {:start_or_get_session, session_id, opts})
  end

  @doc "Builds the deterministic session ID used for a server-side working directory."
  @spec stable_session_id_for_workdir(String.t()) :: String.t()
  def stable_session_id_for_workdir(path) when is_binary(path) do
    expanded = Path.expand(path)
    digest = :crypto.hash(:sha256, expanded) |> Base.encode16(case: :lower) |> binary_part(0, 16)
    "workdir-#{digest}"
  end

  @doc "Starts a background sub-agent, sends it the task asynchronously, and returns a stable handle."
  @spec start_background_subagent(pid() | nil, String.t(), keyword()) ::
          {:ok, Handle.t()} | {:error, term()}
  def start_background_subagent(parent_session_pid, task, opts \\ []) when is_binary(task) do
    start_background_subagent(__MODULE__, parent_session_pid, task, opts)
  end

  @doc """
  Starts a background sub-agent through the given manager.

  With `deliver_prompt: false` the caller sends the task itself.
  """
  @spec start_background_subagent(GenServer.server(), pid() | nil, String.t(), keyword()) ::
          {:ok, Handle.t()} | {:error, term()}
  def start_background_subagent(manager, parent_session_pid, task, opts)
      when (is_pid(parent_session_pid) or is_nil(parent_session_pid)) and is_binary(task) do
    GenServer.call(manager, {:start_background_subagent, parent_session_pid, task, opts})
  end

  @doc "Prepares a private child and owns its resources even if the caller loses the result."
  @spec prepare_runner_child(
          GenServer.server(),
          Launch.t(),
          String.t(),
          MingaAgent.Tool.Invocation.key() | nil,
          (-> {:ok, keyword()} | {:error, term()}),
          runner_worktree_cleanup() | nil
        ) :: {:ok, Launch.t(), Handle.t(), String.t()} | {:error, term()}
  def prepare_runner_child(manager, %Launch{} = launch, task, call, prepare, discard \\ nil),
    do:
      GenServer.call(
        manager,
        {:prepare_runner_child, launch, task, call, prepare, discard},
        :infinity
      )

  @doc "Asks the hosting manager to confirm readiness without making the child discoverable."
  @spec ready_runner_child(Launch.t(), Handle.t(), reference()) :: :ok
  def ready_runner_child(
        %Launch{manager: manager, parent: parent} = receipt,
        %Handle{} = handle,
        tag
      )
      when parent == self() do
    send_runner_lifecycle(manager, {:ready_runner_child, receipt, handle, tag})
  end

  @doc "Publishes the exact ready child once its parent has accepted readiness."
  @spec finalize_runner_child(Launch.t(), Handle.t(), reference(), reference()) :: :ok
  def finalize_runner_child(
        %Launch{manager: manager, parent: parent} = receipt,
        handle,
        authority,
        tag
      )
      when parent == self() do
    send_runner_lifecycle(manager, {:finalize_runner_child, receipt, handle, authority, tag})
  end

  @doc "Reconciles a possibly delivered finalization with its exact hosting manager."
  @spec reconcile_runner_child(Launch.t(), reference(), reference()) :: :ok
  def reconcile_runner_child(%Launch{manager: manager, parent: parent} = receipt, authority, tag)
      when parent == self() do
    send_runner_lifecycle(manager, {:reconcile_runner_child, receipt, authority, tag})
  end

  @doc "Releases the hosting manager's exact publication acknowledgment."
  @spec acknowledge_runner_child(Launch.t(), reference(), reference()) :: :ok
  def acknowledge_runner_child(
        %Launch{manager: manager, parent: parent} = receipt,
        authority,
        tag
      )
      when parent == self() do
    send_runner_lifecycle(manager, {:acknowledge_runner_child, receipt, authority, tag})
  end

  @doc "Requests caller-independent retirement using the hosting manager's private authority."
  @spec retire_runner_child(Launch.t(), reference()) :: :ok
  def retire_runner_child(%Launch{manager: manager, parent: parent} = receipt, authority)
      when parent == self() do
    send_runner_lifecycle(manager, {:retire_runner_child, receipt, authority})
  end

  # Remote delivery must not stall a Session or its hosting manager. Outstanding grants
  # reconcile with the same host; unpublished receipts are reaped by their monitor/deadline.
  @spec send_runner_lifecycle(pid(), term()) :: :ok
  defp send_runner_lifecycle(target, message) do
    _ = :erlang.send(target, message, [:noconnect, :nosuspend])
    :ok
  end

  @doc "Lists background sub-agents for a parent session pid, or all background sub-agents when parent is nil."
  @spec list_background_subagents(pid() | nil) :: [Handle.t()]
  def list_background_subagents(parent_session_pid \\ nil) do
    list_background_subagents(__MODULE__, parent_session_pid)
  end

  @doc "Lists background sub-agents through the given manager."
  @spec list_background_subagents(GenServer.server(), pid() | nil) :: [Handle.t()]
  def list_background_subagents(manager, parent_session_pid) do
    GenServer.call(manager, {:list_background_subagents, parent_session_pid})
  end

  @doc "Stops a session by its human-readable ID."
  @spec stop_session(String.t()) :: :ok | {:error, :not_found}
  def stop_session(session_id) when is_binary(session_id) do
    stop_session(__MODULE__, session_id)
  end

  @doc "Stops a session by its human-readable ID through the given manager."
  @spec stop_session(GenServer.server(), String.t()) :: :ok | {:error, :not_found}
  def stop_session(manager, session_id) when is_binary(session_id) do
    case GenServer.call(manager, {:stop_session, session_id}) do
      {:stop_session, session_supervisor, pid} ->
        MingaAgent.Supervisor.stop_session(session_supervisor, pid)

      result ->
        result
    end
  end

  @doc "Sends a user prompt to a session by ID."
  @spec send_prompt(String.t(), String.t()) :: :ok | {:error, term()}
  def send_prompt(session_id, prompt) when is_binary(session_id) and is_binary(prompt) do
    send_prompt(__MODULE__, session_id, prompt)
  end

  @doc "Sends a user prompt to a session by ID through the given manager."
  @spec send_prompt(GenServer.server(), String.t(), String.t()) ::
          :ok | {:queued, :steering} | {:error, term()}
  def send_prompt(manager, session_id, prompt) when is_binary(session_id) and is_binary(prompt) do
    with {:ok, pid} <- get_session(manager, session_id) do
      Session.send_prompt_for_id(pid, session_id, prompt)
    end
  end

  @doc "Aborts the current operation on a session by ID."
  @spec abort(String.t()) :: :ok | {:error, :not_found}
  def abort(session_id) when is_binary(session_id) do
    abort(__MODULE__, session_id)
  end

  @doc "Aborts the current operation on a session by ID through the given manager."
  @spec abort(GenServer.server(), String.t()) :: :ok | {:error, :not_found | :session_id_changed}
  def abort(manager, session_id) when is_binary(session_id), do: abort(manager, session_id, nil)

  @doc """
  Aborts a session's turn through the given manager.

  With a request id, only the turn running that request stops; a late abort returns `{:error, :stale_turn}` and leaves a later turn running. With `nil`, whatever is running stops.
  """
  @spec abort(GenServer.server(), String.t(), String.t() | nil) ::
          :ok | {:error, :not_found | :session_id_changed | :stale_turn}
  def abort(manager, session_id, request_id)
      when is_binary(session_id) and (is_binary(request_id) or is_nil(request_id)) do
    with {:ok, pid} <- get_session(manager, session_id) do
      case request_id do
        nil -> Session.abort_for_id(pid, session_id)
        request_id -> Session.abort_for_id(pid, session_id, request_id)
      end
    end
  end

  @doc "Lists every active registration with available metadata or a safe unavailable reason."
  @spec list_sessions() :: [SessionListing.t()]
  def list_sessions do
    list_sessions(__MODULE__)
  end

  @doc "Lists every active registration through the given manager without treating metadata failure as session death."
  @spec list_sessions(GenServer.server()) :: [SessionListing.t()]
  def list_sessions(manager) do
    {registrations, metadata_timeout} = GenServer.call(manager, :list_session_registrations)
    read_session_listings(registrations, metadata_timeout)
  end

  @doc "Looks up the PID for a session ID."
  @spec get_session(String.t()) :: {:ok, pid()} | {:error, :not_found}
  def get_session(session_id) when is_binary(session_id) do
    get_session(__MODULE__, session_id)
  end

  @doc "Looks up the PID for a session ID through the given manager."
  @spec get_session(GenServer.server(), String.t()) :: {:ok, pid()} | {:error, :not_found}
  def get_session(manager, session_id) when is_binary(session_id) do
    GenServer.call(manager, {:get_session, session_id})
  end

  @doc "Returns the broker token for a live session. Used by the remote API bootstrap path."
  @spec session_token(String.t()) :: {:ok, String.t()} | {:error, :not_found}
  def session_token(session_id) when is_binary(session_id) do
    session_token(__MODULE__, session_id)
  end

  @doc "Returns the broker token for a live session through the given manager."
  @spec session_token(GenServer.server(), String.t()) :: {:ok, String.t()} | {:error, :not_found}
  def session_token(manager, session_id) when is_binary(session_id) do
    GenServer.call(manager, {:session_token, session_id})
  end

  @doc "Looks up the session ID for a PID."
  @spec session_id_for_pid(pid()) :: {:ok, String.t()} | {:error, :not_found}
  def session_id_for_pid(pid) when is_pid(pid) do
    session_id_for_pid(__MODULE__, pid)
  end

  @doc "Looks up the session ID for a PID through the given manager."
  @spec session_id_for_pid(GenServer.server(), pid()) :: {:ok, String.t()} | {:error, :not_found}
  def session_id_for_pid(manager, pid) when is_pid(pid) do
    GenServer.call(manager, {:session_id_for_pid, pid})
  end

  @doc "Stops a session by its PID (looks up the ID internally)."
  @spec stop_session_by_pid(pid()) :: :ok | {:error, :not_found}
  def stop_session_by_pid(pid) when is_pid(pid) do
    stop_session_by_pid(__MODULE__, pid)
  end

  @doc "Stops a session by its PID through the given manager."
  @spec stop_session_by_pid(GenServer.server(), pid()) :: :ok | {:error, :not_found}
  def stop_session_by_pid(manager, pid) when is_pid(pid) do
    case GenServer.call(manager, {:stop_session_by_pid, pid}) do
      {:stop_session, session_supervisor, session_pid} ->
        MingaAgent.Supervisor.stop_session(session_supervisor, session_pid)

      result ->
        result
    end
  end

  @doc "Returns true when the manager is draining for an upgrade or shutdown."
  @spec draining?(GenServer.server()) :: boolean()
  def draining?(manager \\ __MODULE__) do
    GenServer.call(manager, :draining?)
  end

  @doc "Returns active task count, total session count, and drain status."
  @spec status(GenServer.server()) :: %{
          active_tasks: non_neg_integer(),
          session_count: non_neg_integer(),
          draining?: boolean()
        }
  def status(manager \\ __MODULE__) do
    {registrations, timeout, draining?} = GenServer.call(manager, :drain_status)

    %{
      active_tasks: count_active_tasks(registrations, timeout),
      session_count: length(registrations),
      draining?: draining?
    }
  end

  @doc """
  Enters drain mode so new sessions and turns are refused while active work settles, then stops the VM.

  Pass `now?: true` to pause active multi-round turns at the next tool boundary.
  """
  @spec drain(keyword()) :: {:ok, %{draining?: boolean(), mode: drain_mode()}} | {:error, term()}
  def drain(opts \\ []) when is_list(opts), do: drain(__MODULE__, opts)

  @doc "Enters drain mode on the given manager."
  @spec drain(GenServer.server(), keyword()) ::
          {:ok, %{draining?: boolean(), mode: drain_mode()}} | {:error, term()}
  def drain(manager, opts) when is_list(opts) do
    GenServer.call(manager, {:drain, opts})
  end

  # ── GenServer callbacks ────────────────────────────────────────────────────

  @impl GenServer
  @spec init(keyword()) :: {:ok, state()}
  def init(opts) do
    :ok = :net_kernel.monitor_nodes(true)
    session_supervisor = Keyword.get(opts, :session_supervisor, MingaAgent.Supervisor)
    hosted = Keyword.get(opts, :hosted_session_supervisor, MingaAgent.Subagent.SessionSupervisor)
    {:ok, runner_admission, custody_token} = LaunchCustody.bind(session_supervisor, hosted)

    {:ok,
     %{
       sessions: %{},
       metadata_listing_timeout: @metadata_listing_timeout_ms,
       background_subagents: %{},
       background_provider_opts: Keyword.get(opts, :background_provider_opts, []),
       identity_reservations: %{},
       identity_reservations_by_owner: %{},
       staged_identity_commits: %{},
       pending_stops: %{},
       runner_launches: %{},
       runner_publications: %{},
       runner_admission: runner_admission,
       custody_token: custody_token,
       next_id: 1,
       session_supervisor: session_supervisor,
       artifact_runtime: Keyword.get(opts, :artifact_runtime),
       startup_task_supervisor:
         Keyword.get(opts, :startup_task_supervisor, Minga.Eval.TaskSupervisor),
       drain: nil
     }}
  end

  @impl GenServer
  def handle_call({:start_session, opts}, _from, state) do
    result =
      Minga.Telemetry.span([:minga, :agent, :session_manager_start], %{}, fn ->
        start_managed_session(state, opts)
      end)

    case result do
      {:existing, session_id, pid, state} ->
        {:reply, {:ok, session_id, pid}, state}

      {:ok, session_id, pid, new_state} ->
        {:reply, {:ok, session_id, pid}, new_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:start_or_get_session, session_id, opts}, _from, state) do
    opts = Keyword.put(opts, :session_id, session_id)

    case start_managed_session(state, opts) do
      {:existing, session_id, pid, state} ->
        {:reply, {:ok, session_id, pid}, state}

      {:ok, session_id, pid, new_state} ->
        {:reply, {:ok, session_id, pid}, new_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(
        {:register_effect_workers, session_pid, provider_pid, worker_pids},
        _from,
        state
      )
      when is_list(worker_pids) do
    case find_session_by_owner_pid(state.sessions, session_pid) do
      {_session_id, %{runner_launch: ref}} when is_reference(ref) ->
        {:reply, {:error, :provider_mismatch}, state}

      {session_id, entry} ->
        case register_effect_workers(entry, provider_pid, worker_pids) do
          {:ok, entry} ->
            {:reply, :ok, put_session_entry(state, session_id, entry)}

          :provider_mismatch ->
            {:reply, {:error, :provider_mismatch}, state}
        end

      nil ->
        {:reply, {:error, :session_not_found}, state}
    end
  end

  def handle_call({:reserve_session_identity, target_id}, {owner_pid, _tag}, state) do
    case reserve_managed_identity(state, owner_pid, target_id) do
      {:ok, :unchanged, state} ->
        {:reply, {:ok, :unchanged}, state}

      {:ok, reservation, state} ->
        {:reply, {:ok, reservation}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:commit_session_identity, reservation}, {owner_pid, _tag}, state) do
    case commit_managed_identity(state, owner_pid, reservation) do
      {:ok, new_state} -> {:reply, :ok, new_state}
      :stale -> {:reply, {:error, :stale_identity_reservation}, state}
    end
  end

  def handle_call({:begin_session_identity_commit, reservation}, {owner_pid, _tag}, state) do
    case begin_managed_identity_commit(state, owner_pid, reservation) do
      {:ok, staged, new_state} -> {:reply, {:ok, staged}, new_state}
      :stale -> {:reply, {:error, :stale_identity_reservation}, state}
    end
  end

  def handle_call({:finish_session_identity_commit, staged}, {owner_pid, _tag}, state) do
    case finish_managed_identity_commit(state, owner_pid, staged) do
      {:ok, new_state} -> {:reply, :ok, new_state}
      {:error, new_state} -> {:reply, {:error, :stale_identity_reservation}, new_state}
    end
  end

  def handle_call({:rollback_session_identity_commit, staged}, {owner_pid, _tag}, state) do
    {:reply, :ok, rollback_managed_identity_commit(state, owner_pid, staged)}
  end

  def handle_call({:abort_session_identity, reservation}, {owner_pid, _tag}, state) do
    {:reply, :ok, abort_managed_identity(state, owner_pid, reservation)}
  end

  def handle_call({:start_background_subagent, parent_session_pid, task, opts}, _from, state) do
    case Keyword.fetch(opts, :session_opts) do
      {:ok, session_opts} ->
        start_background_subagent_session(state, parent_session_pid, task, opts, session_opts)

      :error ->
        {:reply, {:error, :missing_session_opts}, state}
    end
  end

  def handle_call(
        {:prepare_runner_child, %Launch{} = launch, task, call, prepare, discard},
        from,
        state
      ) do
    begin_runner_prepare(state, launch, task, call, prepare, discard, from)
  end

  def handle_call({:list_background_subagents, parent_session_pid}, _from, state) do
    handles =
      state.background_subagents
      |> Map.values()
      |> filter_background_subagents(parent_session_pid)
      |> Enum.filter(&discoverable_background_subagent?(state, &1))
      |> Enum.sort_by(& &1.started_at, {:asc, DateTime})

    {:reply, handles, state}
  end

  def handle_call({:stop_session, session_id}, {caller_pid, _tag} = from, state) do
    case Map.fetch(state.sessions, session_id) do
      {:ok, entry} ->
        request_public_stop(state, session_id, entry, from, caller_pid)

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call(:list_session_registrations, _from, state) do
    registrations =
      for {id, entry} <- state.sessions, discoverable_session?(state, entry), do: {id, entry.pid}

    {:reply, {registrations, state.metadata_listing_timeout}, state}
  end

  def handle_call({:get_session, session_id}, _from, state) do
    {:reply, discoverable_session_value(state, session_id, :pid), state}
  end

  def handle_call({:session_token, session_id}, _from, state) do
    {:reply, discoverable_session_value(state, session_id, :token), state}
  end

  def handle_call({:stop_session_by_pid, pid}, {caller_pid, _tag} = from, state) do
    case find_session_by_pid(state.sessions, pid) do
      {session_id, entry} ->
        request_public_stop(state, session_id, entry, from, caller_pid)

      nil ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:session_id_for_pid, pid}, _from, state) do
    result =
      case find_session_by_pid(state.sessions, pid) do
        {id, entry} ->
          if discoverable_session?(state, entry), do: {:ok, id}, else: {:error, :not_found}

        nil ->
          {:error, :not_found}
      end

    {:reply, result, state}
  end

  def handle_call(:draining?, _from, state) do
    {:reply, not is_nil(state.drain), state}
  end

  def handle_call(:drain_status, _from, state) do
    registrations =
      state.sessions
      |> Enum.filter(fn {_session_id, entry} -> active_session_entry?(entry) end)
      |> Enum.map(fn {session_id, %{pid: pid}} -> {session_id, pid} end)

    {:reply, {registrations, state.metadata_listing_timeout, not is_nil(state.drain)}, state}
  end

  def handle_call({:drain, opts}, _from, state) do
    {reply, new_state} = begin_drain(state, opts)
    {:reply, reply, new_state}
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    handle_process_down(state, ref, pid, reason)
  end

  def handle_info({:ready_runner_child, %Launch{} = receipt, %Handle{} = handle, tag}, state) do
    {:noreply, ready_runner_launch(state, receipt, handle, tag)}
  end

  def handle_info(
        {:finalize_runner_child, %Launch{} = receipt, %Handle{} = handle, authority, tag},
        state
      ) do
    {:noreply, finalize_runner_launch(state, receipt, handle, authority, tag)}
  end

  def handle_info({:reconcile_runner_child, %Launch{} = receipt, authority, tag}, state),
    do: {:noreply, reconcile_runner_publication(state, receipt, authority, tag)}

  def handle_info({:acknowledge_runner_child, %Launch{ref: ref} = receipt, authority, tag}, state) do
    case Map.get(state.runner_publications, ref) do
      %{receipt: ^receipt, authority: ^authority, tag: ^tag, boot: nil} = publication ->
        if publication.monitor, do: Process.demonitor(publication.monitor, [:flush])
        {:noreply, %{state | runner_publications: Map.delete(state.runner_publications, ref)}}

      _stale ->
        {:noreply, state}
    end
  end

  def handle_info({:nodeup, node}, state) do
    publications =
      Map.new(state.runner_publications, fn
        {ref, %{monitor: nil, receipt: %{parent: parent}} = publication}
        when node(parent) == node ->
          {ref, %{publication | monitor: Process.monitor(parent)}}

        current ->
          current
      end)

    {:noreply, %{state | runner_publications: publications}}
  end

  def handle_info({:runner_child_booted, ref, boot}, state) do
    case Map.get(state.runner_publications, ref) do
      %{boot: ^boot} when is_reference(boot) -> {:noreply, finish_runner_publication(state, ref)}
      _stale -> {:noreply, state}
    end
  end

  def handle_info({:retire_runner_child, %Launch{ref: ref} = receipt, authority}, state) do
    case Map.get(state.runner_launches, ref) do
      %{receipt: ^receipt, authority: ^authority} -> {:noreply, retire_runner_launch(state, ref)}
      _stale -> {:noreply, state}
    end
  end

  def handle_info({:runner_prepare_expired, ref, token}, state) do
    case Map.get(state.runner_launches, ref) do
      %{phase: phase, timer_token: ^token, deadline: deadline}
      when phase in [:preparing, :starting, :prepared, :ready] ->
        if System.monotonic_time(:millisecond) >= deadline,
          do: {:noreply, retire_runner_launch(state, ref)},
          else: {:noreply, state}

      _finished ->
        {:noreply, state}
    end
  end

  def handle_info(
        {:launch_custody, token, {:prepared, {broker, ref}, result}},
        %{custody_token: token} = state
      )
      when broker == self(),
      do: {:noreply, runner_prepare_result(state, ref, result)}

  def handle_info(
        {:launch_custody, token, {:started, {broker, ref}, result}},
        %{custody_token: token} = state
      )
      when broker == self(),
      do: {:noreply, runner_start_result(state, ref, result)}

  def handle_info(
        {:launch_custody, token, {:writer_exit_unconfirmed, key}},
        %{custody_token: token, drain: %{pending: pending, writer_failures: failures} = drain} =
          state
      ) do
    if MapSet.member?(pending, key) and not MapSet.member?(failures, key) do
      Minga.Log.error(
        :agent,
        "[SessionManager] Drain failed: writer exit unconfirmed; preserving checkout"
      )

      Enum.each(drain.failure_receipts, fn {pid, receipt} ->
        :erlang.send(pid, {:minga_drain_failed, receipt, :writer_exit_unconfirmed}, [
          :noconnect,
          :nosuspend
        ])
      end)

      drain = %{
        drain
        | writer_failures: MapSet.put(failures, key),
          attempt_failed?: true,
          failure_receipts: MapSet.new()
      }

      {:noreply, %{state | drain: drain}}
    else
      {:noreply, state}
    end
  end

  def handle_info(
        {:launch_custody, token, {:closed, {broker, ref} = key}},
        %{custody_token: token} = state
      ) do
    state = if broker == self(), do: forget_runner_launch(state, ref), else: state
    {:noreply, drop_drain_pending(state, key)}
  end

  def handle_info({:session_provider_attached, _session_id, session_pid, provider_pid}, state) do
    case find_session_by_owner_pid(state.sessions, session_pid) do
      {session_id, %{runner_launch: nil} = entry} ->
        if is_reference(entry.provider_monitor_ref) do
          Process.demonitor(entry.provider_monitor_ref, [:flush])
        end

        provider_monitor_ref = Process.monitor(provider_pid)
        entry = %{entry | provider_pid: provider_pid, provider_monitor_ref: provider_monitor_ref}
        {:noreply, put_session_entry(state, session_id, entry)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:restart_session, session_id, timer_token}, state) do
    case Map.fetch(state.sessions, session_id) do
      {:ok, %{restart_state: %{timer_token: ^timer_token}} = entry} ->
        handle_session_restart_timeout(state, session_id, entry)

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:deliver_background_prompt, session_id, delivery_ref}, state) do
    {:noreply, deliver_startup_prompt(state, session_id, delivery_ref)}
  end

  def handle_info(
        {task_ref, {:startup_prompt_result, delivery_ref, expected_id, session_ref, outcome}},
        state
      )
      when is_reference(task_ref) do
    Process.demonitor(task_ref, [:flush])

    {:noreply,
     handle_startup_prompt_result(
       state,
       task_ref,
       delivery_ref,
       expected_id,
       session_ref,
       outcome
     )}
  end

  def handle_info(
        {:retry_background_prompt, session_id, delivery_ref, session_ref, timer_token},
        state
      ) do
    case Map.fetch(state.sessions, session_id) do
      {:ok, %{pid: pid, monitor_ref: ^session_ref, startup_delivery: delivery} = entry}
      when is_pid(pid) ->
        case delivery do
          %{
            reference: ^delivery_ref,
            phase: {:retry_wait, ^session_ref, _timer_ref, ^timer_token}
          } ->
            delivery = %{delivery | phase: :pending}
            state = put_session_entry(state, session_id, %{entry | startup_delivery: delivery})
            send(self(), {:deliver_background_prompt, session_id, delivery_ref})
            {:noreply, state}

          _ ->
            {:noreply, state}
        end

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:session_drain_state, session_id, false}, %{drain: %{} = drain} = state) do
    drain = %{drain | pending: MapSet.delete(drain.pending, session_id)}
    {:noreply, maybe_complete_drain(%{state | drain: drain})}
  end

  def handle_info(:check_drain_complete, state) do
    {:noreply, maybe_complete_drain(state)}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @spec handle_process_down(state(), reference(), pid(), term()) :: {:noreply, state()}
  defp handle_process_down(state, ref, pid, reason) do
    state = runner_publication_parent_down(state, ref, pid, reason)

    case runner_launch_down(state, ref, pid) do
      {:ok, state} -> {:noreply, state}
      :unrelated -> handle_regular_process_down(state, ref, pid, reason)
    end
  end

  @spec handle_regular_process_down(state(), reference(), pid(), term()) :: {:noreply, state()}
  defp handle_regular_process_down(state, ref, pid, reason) do
    case startup_delivery_for_task_ref(state.sessions, ref) do
      nil ->
        handle_managed_process_down(state, ref, pid, reason)

      {session_id, entry, delivery, expected_id, session_ref, task_pid} ->
        handle_startup_prompt_task_down(
          state,
          session_id,
          entry,
          delivery,
          expected_id,
          session_ref,
          task_pid,
          reason
        )
    end
  end

  @spec handle_startup_prompt_task_down(
          state(),
          String.t(),
          session_entry(),
          startup_delivery(),
          String.t(),
          reference(),
          pid(),
          term()
        ) :: {:noreply, state()}
  defp handle_startup_prompt_task_down(
         state,
         session_id,
         entry,
         delivery,
         expected_id,
         session_ref,
         task_pid,
         reason
       ) do
    delivery = %{
      delivery
      | phase: {:indeterminate, session_ref, {:task_down, reason}}
    }

    Minga.Log.error(
      :agent,
      "[SessionManager] Background sub-agent startup prompt for session #{expected_id} (currently registered as #{session_id}) has unknown outcome after task #{inspect(task_pid)} exited: #{inspect(reason)}"
    )

    state = put_session_entry(state, session_id, %{entry | startup_delivery: delivery})
    {:noreply, state}
  end

  @spec handle_managed_process_down(state(), reference(), pid(), term()) :: {:noreply, state()}
  defp handle_managed_process_down(state, ref, pid, reason) do
    state = drop_pending_stop_caller_ref(state, ref)

    state =
      state
      |> abort_owner_identity_reservation(pid)
      |> drop_owner_staged_identity_commits(pid)

    case find_session_by_ref(state.sessions, ref) do
      {session_id, entry} ->
        {waiters, state} = pop_pending_stops(state, pid)
        reply_stopped_to_waiters(waiters)

        if entry.stop_pending? or waiters != [] do
          complete_requested_session_stop(state, session_id, entry, ref, pid, reason)
        else
          handle_session_process_down(state, session_id, entry, ref, pid, reason)
        end

      nil ->
        handle_provider_or_effect_worker_down(state, ref, pid)
    end
  end

  @spec complete_requested_session_stop(
          state(),
          String.t(),
          session_entry(),
          reference(),
          pid(),
          term()
        ) ::
          {:noreply, state()}
  defp complete_requested_session_stop(state, id, entry, ref, pid, reason) do
    if is_nil(entry.runner_launch), do: broadcast_session_stopped(id, pid, reason)
    entry = reset_startup_delivery_after_down(entry, ref)
    entry = %{entry | pid: nil, monitor_ref: nil, restart_state: nil, stop_pending?: true}
    {:noreply, finish_pending_stop(state, id, entry)}
  end

  @spec handle_session_process_down(
          state(),
          String.t(),
          session_entry(),
          reference(),
          pid(),
          term()
        ) :: {:noreply, state()}
  defp handle_session_process_down(
         state,
         session_id,
         %{runner_launch: launch} = entry,
         _ref,
         _pid,
         _reason
       )
       when is_reference(launch) do
    entry = %{entry | pid: nil, monitor_ref: nil, stop_pending?: true}
    state = put_session_entry(state, session_id, entry)
    state = retire_runner_launch(state, launch)
    {:noreply, finish_pending_stop(state, session_id, entry)}
  end

  defp handle_session_process_down(state, session_id, entry, ref, pid, reason) do
    entry = reset_startup_delivery_after_down(entry, ref)

    if is_nil(state.drain) and should_restart_session?(reason) do
      handle_session_restart_down(state, session_id, entry, pid, reason)
    else
      Minga.Log.info(
        :agent,
        "[SessionManager] Session #{session_id} (#{inspect(pid)}) stopped: #{inspect(reason)}"
      )

      broadcast_session_stopped(session_id, pid, reason)

      entry = %{
        entry
        | pid: nil,
          monitor_ref: nil,
          restart_state: nil,
          stop_pending?: true
      }

      {:noreply, finish_pending_stop(state, session_id, entry)}
    end
  end

  @spec published_session?(state(), session_entry()) :: boolean()
  defp published_session?(_state, %{runner_launch: nil}), do: true

  defp published_session?(state, %{runner_launch: ref, pid: child}),
    do: LaunchCustody.active?({state.runner_admission, self(), ref}, child)

  @spec handle_provider_or_effect_worker_down(state(), reference(), pid()) :: {:noreply, state()}
  defp handle_provider_or_effect_worker_down(state, ref, pid) do
    case find_session_by_provider_ref(state.sessions, ref) do
      nil -> handle_effect_worker_down(state, ref, pid)
      _session -> handle_provider_down(state, ref, pid)
    end
  end

  @spec deliver_startup_prompt(state(), String.t(), reference()) :: state()
  defp deliver_startup_prompt(state, session_id, delivery_ref) do
    case Map.fetch(state.sessions, session_id) do
      {:ok,
       %{
         pid: pid,
         monitor_ref: session_ref,
         stop_pending?: false,
         startup_delivery: %{reference: ^delivery_ref, phase: :pending} = delivery
       } = entry}
      when is_reference(session_ref) and is_pid(pid) ->
        launch_startup_prompt_task(state, pid, session_id, session_ref, entry, delivery)

      _ ->
        state
    end
  end

  @spec launch_startup_prompt_task(
          state(),
          pid(),
          String.t(),
          reference(),
          session_entry(),
          startup_delivery()
        ) :: state()
  defp launch_startup_prompt_task(state, pid, session_id, session_ref, entry, delivery) do
    case start_startup_prompt_task(state, pid, session_id, session_ref, delivery) do
      {:ok, task} ->
        delivery = %{
          delivery
          | phase: {:in_flight, session_id, session_ref, task.ref, task.pid}
        }

        put_session_entry(state, session_id, %{entry | startup_delivery: delivery})

      {:error, reason} ->
        log_startup_prompt_task_failure(session_id, reason)
        retry_startup_delivery(state, session_id, entry, delivery)
    end
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  @spec deliver_background_task(state(), String.t(), String.t()) :: state()
  defp deliver_background_task(state, session_id, task) do
    delivery = %{reference: make_ref(), prompt: task, attempt: 0, phase: :pending}
    entry = Map.fetch!(state.sessions, session_id)
    send(self(), {:deliver_background_prompt, session_id, delivery.reference})
    put_session_entry(state, session_id, %{entry | startup_delivery: delivery})
  end

  @spec start_background_subagent_session(state(), pid() | nil, String.t(), keyword(), keyword()) ::
          {:reply, {:ok, Handle.t()} | {:error, term()}, state()}
  defp start_background_subagent_session(
         %{drain: %{}} = state,
         _parent_session_pid,
         _task,
         _opts,
         _session_opts
       ) do
    {:reply, {:error, :draining}, state}
  end

  defp start_background_subagent_session(state, parent_session_pid, task, opts, session_opts) do
    case start_managed_session(
           state,
           background_session_opts(session_opts, state.background_provider_opts)
         ) do
      {:existing, _session_id, _pid, _state} ->
        {:reply, {:error, :session_already_exists}, state}

      {:ok, session_id, pid, new_state} ->
        handle =
          Handle.new(
            session_id: session_id,
            pid: pid,
            parent_session_id: parent_session_id(new_state, parent_session_pid),
            parent_pid: parent_session_pid,
            task: task,
            model: Keyword.get(opts, :model),
            call: Keyword.get(opts, :call),
            child_id: Keyword.get(opts, :child_id),
            started_at: DateTime.utc_now()
          )

        {:reply, {:ok, handle}, publish_background_launch(new_state, handle, opts)}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @spec background_session_opts(keyword(), keyword()) :: keyword()
  defp background_session_opts(opts, provider_opts) do
    opts
    |> Keyword.put(:background_subagent, true)
    |> Keyword.update(:provider_opts, provider_opts, &Keyword.merge(&1, provider_opts))
  end

  @spec begin_runner_prepare(
          state(),
          Launch.t(),
          String.t(),
          MingaAgent.Tool.Invocation.key() | nil,
          (-> term()),
          runner_worktree_cleanup() | nil,
          GenServer.from()
        ) :: {:noreply, state()} | {:reply, {:error, term()}, state()}
  defp begin_runner_prepare(
         %{drain: %{}} = state,
         _receipt,
         _task,
         _call,
         _prepare,
         _discard,
         _from
       ),
       do: {:reply, {:error, :draining}, state}

  defp begin_runner_prepare(
         state,
         %Launch{ref: ref, runner: runner} = receipt,
         task,
         call,
         prepare,
         discard,
         from
       ) do
    if Map.has_key?(state.runner_launches, ref) do
      {:reply, {:error, :duplicate_launch}, state}
    else
      timer_token = make_ref()

      launch = %{
        receipt: receipt,
        from: from,
        task: task,
        call: call,
        owner_ref: Process.monitor(runner),
        parent_ref: Process.monitor(receipt.parent),
        deadline: System.monotonic_time(:millisecond) + @runner_prepare_timeout_ms,
        timer:
          Process.send_after(
            self(),
            {:runner_prepare_expired, ref, timer_token},
            @runner_prepare_timeout_ms
          ),
        timer_token: timer_token,
        authority: make_ref(),
        ready_tag: nil,
        phase: :preparing,
        startup: nil,
        handle: nil
      }

      case LaunchCustody.prepare(
             state.custody_token,
             ref,
             launch.deadline,
             state.startup_task_supervisor,
             prepare,
             discard
           ) do
        :ok ->
          {:noreply, put_runner_launch(state, ref, launch)}

        {:error, _reason} = error ->
          Process.cancel_timer(launch.timer)
          Process.demonitor(launch.owner_ref, [:flush])
          Process.demonitor(launch.parent_ref, [:flush])
          {:reply, error, state}
      end
    end
  end

  @spec put_runner_launch(state(), reference(), runner_launch()) :: state()
  defp put_runner_launch(state, ref, launch),
    do: %{state | runner_launches: Map.put(state.runner_launches, ref, launch)}

  @spec forget_runner_launch(state(), reference()) :: state()
  defp forget_runner_launch(state, ref) do
    case Map.pop(state.runner_launches, ref) do
      {nil, _launches} ->
        state

      {launch, launches} ->
        Process.cancel_timer(launch.timer)
        Process.demonitor(launch.owner_ref, [:flush])
        Process.demonitor(launch.parent_ref, [:flush])
        %{state | runner_launches: launches}
    end
  end

  @spec runner_launch_down(state(), reference(), pid()) :: {:ok, state()} | :unrelated
  defp runner_launch_down(state, monitor, pid) do
    case Enum.find(state.runner_launches, fn {_ref, launch} ->
           (launch.owner_ref == monitor and launch.receipt.runner == pid) or
             (launch.parent_ref == monitor and launch.receipt.parent == pid)
         end) do
      {ref, _launch} -> {:ok, retire_runner_launch(state, ref)}
      nil -> :unrelated
    end
  end

  @spec runner_prepare_result(state(), reference(), term()) :: state()
  defp runner_prepare_result(state, ref, result) do
    case Map.get(state.runner_launches, ref) do
      %{phase: :preparing} = launch -> finish_runner_prepare(state, ref, launch, result)
      _closed -> state
    end
  end

  @spec finish_runner_prepare(state(), reference(), runner_launch(), term()) :: state()
  defp finish_runner_prepare(state, ref, launch, {:ok, opts}) do
    if runner_prepare_live?(state, launch),
      do: start_runner_session(state, ref, launch, opts),
      else: retire_runner_launch(state, ref)
  end

  defp finish_runner_prepare(state, ref, launch, {:error, reason}) do
    if launch.from, do: GenServer.reply(launch.from, {:error, reason})
    state |> put_runner_launch(ref, %{launch | from: nil}) |> retire_runner_launch(ref)
  end

  @spec runner_prepare_live?(state(), runner_launch()) :: boolean()
  defp runner_prepare_live?(state, launch),
    do: is_nil(state.drain) and System.monotonic_time(:millisecond) < launch.deadline

  @spec start_runner_session(state(), reference(), runner_launch(), keyword()) :: state()
  defp start_runner_session(state, ref, launch, opts) do
    {id, opts} = session_id_for_start(state, opts)

    opts =
      opts
      |> Keyword.put(:session_id, id)
      |> Keyword.put(:runner_child_admission, {state.runner_admission, self(), ref})
      |> background_session_opts(state.background_provider_opts)

    with false <- occupied_session_id?(state, id) or Map.has_key?(state.identity_reservations, id),
         {:ok, token, opts} <- managed_start_options(state, id, opts),
         :ok <- LaunchCustody.start_session(state.custody_token, ref, opts) do
      put_runner_launch(state, ref, %{launch | phase: :starting, startup: {id, token, opts}})
    else
      true -> finish_runner_prepare(state, ref, launch, {:error, :session_already_exists})
      {:error, reason} -> finish_runner_prepare(state, ref, launch, {:error, reason})
    end
  end

  @spec runner_start_result(state(), reference(), {:ok, pid()} | {:error, term()}) :: state()
  defp runner_start_result(state, ref, result) do
    case Map.get(state.runner_launches, ref) do
      %{phase: :starting} = launch ->
        finish_runner_start(state, ref, launch, result)

      _closed ->
        state
    end
  end

  @spec finish_runner_start(
          state(),
          reference(),
          runner_launch(),
          {:ok, pid()} | {:error, term()}
        ) ::
          state()
  defp finish_runner_start(state, ref, %{startup: {id, token, opts}} = launch, {:ok, child}) do
    if runner_prepare_live?(state, launch) do
      state = install_managed_session(state, id, child, token, opts)
      receipt = Launch.prepared(launch.receipt, self(), child)

      handle =
        Handle.new(
          session_id: id,
          pid: child,
          parent_pid: receipt.parent,
          task: launch.task,
          call: launch.call,
          child_id: receipt.child_id,
          model: Keyword.get(opts, :model_name)
        )

      GenServer.reply(launch.from, {:ok, receipt, handle, token})

      put_runner_launch(state, ref, %{
        launch
        | phase: :prepared,
          receipt: receipt,
          handle: handle,
          startup: nil,
          from: nil
      })
    else
      retire_runner_launch(state, ref)
    end
  end

  defp finish_runner_start(state, ref, launch, {:error, _reason} = error),
    do: finish_runner_prepare(state, ref, launch, error)

  @spec ready_runner_launch(state(), Launch.t(), Handle.t(), reference()) :: state()
  defp ready_runner_launch(state, %Launch{ref: ref, parent: parent} = receipt, handle, tag) do
    case exact_prepared_launch(state, receipt, handle) do
      %{phase: phase} = launch when phase in [:prepared, :ready] ->
        if runner_prepare_live?(state, launch) do
          # Never return the authority to the runner or to an address provided by the request.
          send_runner_lifecycle(
            parent,
            {:runner_child_ready, receipt, tag, {:ok, launch.authority}}
          )

          put_runner_launch(state, ref, %{launch | phase: :ready, ready_tag: tag})
        else
          send_runner_lifecycle(
            parent,
            {:runner_child_ready, receipt, tag, {:error, :retired_child}}
          )

          retire_runner_launch(state, ref)
        end

      _stale ->
        send_runner_lifecycle(
          parent,
          {:runner_child_ready, receipt, tag, {:error, :retired_child}}
        )

        state
    end
  end

  @spec finalize_runner_launch(state(), Launch.t(), Handle.t(), reference(), reference()) ::
          state()
  defp finalize_runner_launch(
         state,
         %Launch{ref: ref, child: child, parent: parent} = receipt,
         handle,
         authority,
         tag
       ) do
    case exact_prepared_launch(state, receipt, handle) do
      %{phase: :ready, authority: ^authority, ready_tag: ^tag} = launch ->
        if runner_prepare_live?(state, launch) and
             LaunchCustody.publish(state.custody_token, ref, child) == :ok do
          Process.cancel_timer(launch.timer)
          boot = make_ref()
          send(child, {:runner_child_published, ref, self(), boot})

          publication = %{
            receipt: receipt,
            authority: authority,
            tag: tag,
            monitor: Process.monitor(parent),
            boot: boot
          }

          state
          |> put_runner_launch(ref, %{launch | phase: :active})
          |> put_runner_publication(ref, publication)
          |> register_background_subagent(handle)
        else
          reply_runner_finalization(receipt, authority, tag, {:error, :retired_child})
          retire_runner_launch(state, ref)
        end

      _stale_or_unauthorized ->
        reconcile_runner_publication(state, receipt, authority, tag)
    end
  end

  @spec reply_runner_finalization(
          Launch.t(),
          reference(),
          reference(),
          :ok | {:error, :retired_child}
        ) :: :ok
  defp reply_runner_finalization(receipt, authority, tag, result) do
    send_runner_lifecycle(
      receipt.parent,
      {:runner_child_finalized, receipt, authority, tag, result}
    )
  end

  @spec put_runner_publication(state(), reference(), runner_publication()) :: state()
  defp put_runner_publication(state, ref, publication),
    do: %{state | runner_publications: Map.put(state.runner_publications, ref, publication)}

  @spec finish_runner_publication(state(), reference()) :: state()
  defp finish_runner_publication(state, ref) do
    case Map.get(state.runner_publications, ref) do
      %{boot: boot} = publication when is_reference(boot) ->
        reply_runner_finalization(
          publication.receipt,
          publication.authority,
          publication.tag,
          :ok
        )

        put_runner_publication(state, ref, %{publication | boot: nil})

      _complete ->
        state
    end
  end

  @spec reconcile_runner_publication(state(), Launch.t(), reference(), reference()) :: state()
  defp reconcile_runner_publication(state, %Launch{ref: ref} = receipt, authority, tag) do
    case Map.get(state.runner_publications, ref) do
      %{receipt: ^receipt, authority: ^authority, tag: ^tag} = publication ->
        if is_nil(publication.boot), do: reply_runner_finalization(receipt, authority, tag, :ok)
        monitor = publication.monitor || Process.monitor(receipt.parent)
        put_runner_publication(state, ref, %{publication | monitor: monitor})

      _not_published ->
        refuse_uncommitted_runner_publication(state, receipt, authority, tag)
    end
  end

  @spec refuse_uncommitted_runner_publication(state(), Launch.t(), reference(), reference()) ::
          state()
  defp refuse_uncommitted_runner_publication(state, %Launch{ref: ref} = receipt, authority, tag) do
    case Map.get(state.runner_launches, ref) do
      %{receipt: ^receipt, authority: ^authority, ready_tag: ^tag, phase: phase}
      when phase in [:ready, :retiring] ->
        reply_runner_finalization(receipt, authority, tag, {:error, :retired_child})
        retire_runner_launch(state, ref)

      nil ->
        reply_runner_finalization(receipt, authority, tag, {:error, :retired_child})
        state

      _different_publication ->
        state
    end
  end

  @spec runner_publication_parent_down(state(), reference(), pid(), term()) :: state()
  defp runner_publication_parent_down(state, monitor, pid, reason) do
    case Enum.find(state.runner_publications, fn {_ref, publication} ->
           publication.monitor == monitor and publication.receipt.parent == pid
         end) do
      {ref, publication} when reason == :noconnection ->
        put_runner_publication(state, ref, %{publication | monitor: nil})

      {ref, _publication} ->
        %{state | runner_publications: Map.delete(state.runner_publications, ref)}

      nil ->
        state
    end
  end

  @spec exact_prepared_launch(state(), Launch.t(), Handle.t()) :: runner_launch() | nil
  defp exact_prepared_launch(
         state,
         %Launch{ref: ref, child: child, parent: parent, child_id: child_id} = receipt,
         handle
       ) do
    case Map.get(state.runner_launches, ref) do
      %{receipt: ^receipt, handle: %{session_id: id}} = launch
      when handle.session_id == id and handle.pid == child and handle.parent_pid == parent and
             handle.child_id == child_id ->
        launch

      _stale ->
        nil
    end
  end

  @spec retire_runner_launch(state(), reference()) :: state()
  defp retire_runner_launch(state, ref) do
    case Map.fetch(state.runner_launches, ref) do
      {:ok, %{phase: :retiring}} ->
        state

      {:ok, launch} ->
        Process.cancel_timer(launch.timer)
        :ok = LaunchCustody.revoke(state.custody_token, ref)
        if launch.from, do: GenServer.reply(launch.from, {:error, :retired_child})

        state = finish_runner_publication(state, ref)

        if launch.phase == :ready do
          reply_runner_finalization(
            launch.receipt,
            launch.authority,
            launch.ready_tag,
            {:error, :retired_child}
          )
        end

        background_subagents =
          Map.reject(state.background_subagents, fn {_id, handle} ->
            handle.pid == launch.receipt.child
          end)

        %{state | background_subagents: background_subagents}
        |> put_runner_launch(ref, %{launch | phase: :retiring, from: nil})
        |> settle_runner_retirement(ref)

      :error ->
        state
    end
  end

  @spec settle_runner_retirement(state(), reference()) :: state()
  defp settle_runner_retirement(state, ref) do
    case Map.get(state.runner_launches, ref) do
      %{phase: :retiring, receipt: %{child: child}} ->
        if is_pid(child) and owner_has_staged_identity_commit?(state, child),
          do: state,
          else: request_custody_retirement(state, ref, child)

      _closed ->
        state
    end
  end

  @spec request_custody_retirement(state(), reference(), pid() | nil) :: state()
  defp request_custody_retirement(state, ref, child) do
    :ok = LaunchCustody.retire(state.custody_token, ref)

    case find_session_by_pid(state.sessions, child) do
      {id, %{runner_launch: ^ref} = entry} ->
        put_session_entry(state, id, %{entry | stop_pending?: true})

      _gone ->
        state
    end
  end

  @spec resume_runner_retirement(state(), pid()) :: state()
  defp resume_runner_retirement(state, child) do
    case find_session_by_pid(state.sessions, child) do
      {_id, %{runner_launch: ref}} when is_reference(ref) -> settle_runner_retirement(state, ref)
      _unowned -> state
    end
  end

  @spec runner_launch_ref(keyword()) :: reference() | nil
  defp runner_launch_ref(opts) do
    case Keyword.get(opts, :runner_child_admission) do
      {_table, _broker, ref} -> ref
      nil -> nil
    end
  end

  @spec discoverable_session?(state(), session_entry()) :: boolean()
  defp discoverable_session?(state, %{runner_launch: ref, pid: pid} = entry)
       when is_reference(ref),
       do:
         active_session_entry?(entry) and
           LaunchCustody.active?({state.runner_admission, self(), ref}, pid)

  defp discoverable_session?(_state, entry), do: active_session_entry?(entry)

  @spec discoverable_background_subagent?(state(), Handle.t()) :: boolean()
  defp discoverable_background_subagent?(state, %Handle{session_id: id, pid: pid}) do
    case Map.get(state.sessions, id) do
      %{pid: ^pid} = entry -> discoverable_session?(state, entry)
      _gone -> false
    end
  end

  @spec discoverable_session_value(state(), String.t(), :pid | :token) ::
          {:ok, pid() | String.t()} | {:error, :not_found}
  defp discoverable_session_value(state, id, key) do
    case Map.get(state.sessions, id) do
      %{stop_pending?: false} = entry ->
        if discoverable_session?(state, entry),
          do: {:ok, Map.fetch!(entry, key)},
          else: {:error, :not_found}

      _hidden_or_gone ->
        {:error, :not_found}
    end
  end

  @spec publish_background_launch(state(), Handle.t(), keyword()) :: state()
  defp publish_background_launch(state, %Handle{} = handle, opts) do
    state = register_background_subagent(state, handle)

    state =
      if Keyword.get(opts, :deliver_prompt, true),
        do: deliver_background_task(state, handle.session_id, handle.task),
        else: state

    broadcast_background_subagent_started(handle)
    state
  end

  @spec register_background_subagent(state(), Handle.t()) :: state()
  defp register_background_subagent(state, %Handle{session_id: id} = handle),
    do: %{state | background_subagents: Map.put(state.background_subagents, id, handle)}

  @spec start_managed_session(state(), keyword()) ::
          {:ok, String.t(), pid(), state()}
          | {:existing, String.t(), pid(), state()}
          | {:error, term()}
  defp start_managed_session(state, opts) do
    {session_id, opts} = session_id_for_start(state, opts)

    if Map.has_key?(state.identity_reservations, session_id) or
         runner_start_pending?(state, session_id),
       do: {:error, :session_id_in_use},
       else: start_or_get_unreserved_session(state, opts, session_id)
  end

  @spec start_or_get_unreserved_session(state(), keyword(), String.t()) ::
          {:ok, String.t(), pid(), state()}
          | {:existing, String.t(), pid(), state()}
          | {:error, term()}
  defp start_or_get_unreserved_session(state, opts, session_id) do
    case Map.fetch(state.sessions, session_id) do
      {:ok, %{monitor_ref: ref, pid: pid, stop_pending?: false} = entry} when is_reference(ref) ->
        if discoverable_session?(state, entry),
          do: {:existing, session_id, pid, state},
          else: {:error, :session_id_in_use}

      {:ok, %{monitor_ref: nil}} ->
        {:error, :restart_pending}

      {:ok, %{stop_pending?: true}} ->
        {:error, :restart_pending}

      :error when is_map(state.drain) ->
        {:error, :draining}

      :error ->
        do_start_managed_session(state, Keyword.put(opts, :session_id, session_id), session_id)
    end
  end

  @spec do_start_managed_session(state(), keyword(), String.t()) ::
          {:ok, String.t(), pid(), state()} | {:error, term()}
  defp do_start_managed_session(state, opts, session_id) do
    with {:ok, token, session_opts} <- managed_start_options(state, session_id, opts),
         {:ok, pid} <- MingaAgent.Supervisor.start_session(state.session_supervisor, session_opts) do
      {:ok, session_id, pid, install_managed_session(state, session_id, pid, token, session_opts)}
    end
  end

  @spec managed_start_options(state(), String.t(), keyword()) ::
          {:ok, String.t(), keyword()} | {:error, term()}
  defp managed_start_options(state, session_id, opts) do
    {supplied_token, session_opts} = Keyword.pop(opts, :remote_token)

    session_opts =
      session_opts
      |> Keyword.put(:session_manager, self())
      |> Keyword.put_new(:artifact_runtime, state.artifact_runtime)

    with :ok <- check_task_conversation_capacity(state, session_opts),
         {:ok, token} <- session_token_for_start(session_id, supplied_token, session_opts) do
      {:ok, token, session_opts}
    end
  end

  @spec install_managed_session(state(), String.t(), pid(), String.t(), keyword()) :: state()
  defp install_managed_session(state, session_id, pid, token, session_opts) do
    entry = %{
      pid: pid,
      monitor_ref: Process.monitor(pid),
      provider_pid: nil,
      provider_monitor_ref: nil,
      effect_worker_refs: %{},
      token: token,
      # The owner resubscribes after restart; the initial subscribers belong to this start only.
      restart_opts: Keyword.drop(session_opts, [:subscribers, :start_token]),
      restart_state: nil,
      startup_delivery: nil,
      stop_pending?: false,
      runner_launch: runner_launch_ref(session_opts)
    }

    if is_nil(entry.runner_launch) do
      Minga.Log.info(:agent, "[SessionManager] Started session #{session_id} (#{inspect(pid)})")
    end

    %{
      state
      | sessions: Map.put(state.sessions, session_id, entry),
        next_id: next_id_after_start(state, session_id)
    }
  end

  @spec runner_start_pending?(state(), String.t()) :: boolean()
  defp runner_start_pending?(state, id),
    do:
      Enum.any?(state.runner_launches, fn {_ref, launch} ->
        match?(%{startup: {^id, _, _}}, launch)
      end)

  @spec occupied_session_id?(state(), String.t()) :: boolean()
  defp occupied_session_id?(state, id),
    do: Map.has_key?(state.sessions, id) or runner_start_pending?(state, id)

  @spec check_task_conversation_capacity(state(), keyword()) :: :ok | {:error, :live_capacity}
  defp check_task_conversation_capacity(state, opts) do
    if Keyword.has_key?(opts, :managed_task_conversation) and
         Enum.count(state.sessions, fn {_id, entry} ->
           Keyword.has_key?(entry.restart_opts, :managed_task_conversation)
         end) >= @task_conversation_limit do
      {:error, :live_capacity}
    else
      :ok
    end
  end

  @spec session_id_for_start(state(), keyword()) :: {String.t(), keyword()}
  defp session_id_for_start(state, opts) do
    case Keyword.fetch(opts, :session_id) do
      {:ok, session_id} when is_binary(session_id) ->
        {session_id, opts}

      :error ->
        session_id = generated_session_id(state.next_id)

        {session_id,
         opts
         |> Keyword.put(:session_id, session_id)
         |> Keyword.put_new(:recover_interrupted_work?, false)}
    end
  end

  @spec generated_session_id(pos_integer()) :: String.t()
  defp generated_session_id(index) do
    suffix = :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
    "session-#{index}-#{suffix}"
  end

  @spec next_id_after_start(state(), String.t()) :: pos_integer()
  defp next_id_after_start(state, "session-" <> _suffix), do: state.next_id + 1
  defp next_id_after_start(state, _session_id), do: state.next_id

  @spec session_token_for_start(String.t(), term(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  defp session_token_for_start(session_id, supplied_token, opts) do
    candidate =
      case supplied_token do
        token when is_binary(token) -> token
        _ -> generate_token()
      end

    if Keyword.get(opts, :persist?, true) do
      establish_persisted_token(session_id, candidate, opts)
    else
      {:ok, candidate}
    end
  end

  @spec establish_persisted_token(String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  defp establish_persisted_token(session_id, candidate, opts) do
    session_store_dir = Keyword.get(opts, :session_store_dir)

    case SessionStore.establish_remote_token(session_id, candidate, session_store_dir) do
      {:ok, token} -> {:ok, token}
      {:error, reason} -> {:error, {:remote_token_persistence_failed, reason}}
    end
  end

  @spec generate_token() :: String.t()
  defp generate_token do
    32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
  end

  @spec reserve_managed_identity(state(), pid(), String.t()) ::
          {:ok, :unchanged | identity_reservation(), state()} | {:error, term()}
  defp reserve_managed_identity(state, owner_pid, target_id) do
    case find_session_by_owner_pid(state.sessions, owner_pid) do
      {^target_id, _entry} ->
        {:ok, :unchanged, state}

      {source_id, %{monitor_ref: ref, stop_pending?: false} = entry}
      when is_reference(ref) ->
        if stop_queued_for_owner?(state, owner_pid) do
          {:error, :session_not_managed}
        else
          reserve_target_identity(state, owner_pid, source_id, target_id, entry)
        end

      _ ->
        {:error, :session_not_managed}
    end
  end

  @spec reserve_target_identity(state(), pid(), String.t(), String.t(), session_entry()) ::
          {:ok, identity_reservation(), state()} | {:error, term()}
  defp reserve_target_identity(state, owner_pid, source_id, target_id, entry) do
    available? =
      not occupied_session_id?(state, target_id) and
        not Map.has_key?(state.identity_reservations, target_id) and
        not Map.has_key?(state.identity_reservations_by_owner, owner_pid)

    if available? do
      case session_token_for_start(target_id, nil, entry.restart_opts) do
        {:ok, token} ->
          reservation_ref = make_ref()

          reservation = %{
            owner_pid: owner_pid,
            source_id: source_id,
            reference: reservation_ref,
            token: token
          }

          reservations = Map.put(state.identity_reservations, target_id, reservation)
          owners = Map.put(state.identity_reservations_by_owner, owner_pid, target_id)

          state = %{
            state
            | identity_reservations: reservations,
              identity_reservations_by_owner: owners
          }

          {:ok, {target_id, reservation_ref}, state}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, :session_id_in_use}
    end
  end

  @spec commit_managed_identity(state(), pid(), identity_reservation()) ::
          {:ok, state()} | :stale
  defp commit_managed_identity(state, owner_pid, reservation) do
    with {:ok, target_id, new_state} <- rekey_managed_identity(state, owner_pid, reservation) do
      {:ok, schedule_pending_startup_prompt(new_state, target_id)}
    end
  end

  # Validates the reservation while keeping source_id registered and target_id
  # reserved in `identity_reservations` until disk writes commit or roll back.
  @spec begin_managed_identity_commit(state(), pid(), identity_reservation()) ::
          {:ok, staged_identity_commit(), state()} | :stale
  defp begin_managed_identity_commit(state, owner_pid, {target_id, reservation_ref}) do
    with false <- stop_queued_for_owner?(state, owner_pid),
         {:ok, %{owner_pid: ^owner_pid, source_id: source_id, reference: ^reservation_ref}} <-
           Map.fetch(state.identity_reservations, target_id),
         {:ok, %{pid: ^owner_pid, stop_pending?: false}} <- Map.fetch(state.sessions, source_id),
         false <- occupied_session_id?(state, target_id),
         false <- owner_has_staged_identity_commit?(state, owner_pid) do
      ref = make_ref()

      staged_entry = %{
        owner_pid: owner_pid,
        source_id: source_id,
        target_id: target_id,
        reference: reservation_ref
      }

      staged = Map.put(state.staged_identity_commits, ref, staged_entry)
      {:ok, {:staged, ref}, %{state | staged_identity_commits: staged}}
    else
      _stale -> :stale
    end
  end

  @spec finish_managed_identity_commit(state(), pid(), staged_identity_commit()) ::
          {:ok, state()} | {:error, state()}
  defp finish_managed_identity_commit(state, owner_pid, {:staged, ref}) do
    case Map.pop(state.staged_identity_commits, ref) do
      {%{owner_pid: ^owner_pid, target_id: target_id, reference: reservation_ref}, remaining} ->
        complete_managed_identity_rekey(
          %{state | staged_identity_commits: remaining},
          owner_pid,
          target_id,
          reservation_ref
        )

      {nil, _remaining} ->
        {:error, flush_pending_stops_if_unstaged(state, owner_pid)}

      {entry, remaining} ->
        {:error, %{state | staged_identity_commits: Map.put(remaining, ref, entry)}}
    end
  end

  @spec complete_managed_identity_rekey(state(), pid(), String.t(), reference()) ::
          {:ok, state()} | {:error, state()}
  defp complete_managed_identity_rekey(state, owner_pid, target_id, reservation_ref) do
    case rekey_managed_identity(state, owner_pid, {target_id, reservation_ref}) do
      {:ok, ^target_id, committed_state} ->
        {:ok, finalize_rekeyed_session(committed_state, owner_pid, target_id)}

      :stale ->
        cleaned = release_identity_reservation(state, target_id, reservation_ref)
        {:error, flush_pending_stops_if_unstaged(cleaned, owner_pid)}
    end
  end

  @spec finalize_rekeyed_session(state(), pid(), String.t()) :: state()
  defp finalize_rekeyed_session(committed_state, owner_pid, target_id) do
    committed_state = resume_runner_retirement(committed_state, owner_pid)

    if stop_queued_for_owner?(committed_state, owner_pid) do
      flush_pending_stops(committed_state, owner_pid)
    else
      schedule_pending_startup_prompt(committed_state, target_id)
    end
  end

  @spec rollback_managed_identity_commit(state(), pid(), staged_identity_commit()) :: state()
  defp rollback_managed_identity_commit(state, owner_pid, {:staged, ref}) do
    case Map.pop(state.staged_identity_commits, ref) do
      {%{owner_pid: ^owner_pid, target_id: target_id, reference: reservation_ref}, remaining} ->
        next_state =
          release_identity_reservation(
            %{state | staged_identity_commits: remaining},
            target_id,
            reservation_ref
          )

        flush_pending_stops_if_unstaged(next_state, owner_pid)

      {nil, _remaining} ->
        state

      {entry, remaining} ->
        %{state | staged_identity_commits: Map.put(remaining, ref, entry)}
    end
  end

  @spec drop_owner_staged_identity_commits(state(), pid()) :: state()
  defp drop_owner_staged_identity_commits(state, owner_pid) do
    staged =
      Map.reject(state.staged_identity_commits, fn {_ref, entry} ->
        entry.owner_pid == owner_pid
      end)

    %{state | staged_identity_commits: staged}
  end

  @spec rekey_managed_identity(state(), pid(), identity_reservation()) ::
          {:ok, String.t(), state()} | :stale
  defp rekey_managed_identity(state, owner_pid, {target_id, reservation_ref}) do
    case Map.fetch(state.identity_reservations, target_id) do
      {:ok,
       %{
         owner_pid: ^owner_pid,
         source_id: source_id,
         reference: ^reservation_ref,
         token: token
       } = reservation} ->
        case Map.fetch(state.sessions, source_id) do
          {:ok, %{pid: ^owner_pid, stop_pending?: false} = entry} ->
            commit_identity_rekey(state, target_id, reservation, entry, token)

          _ ->
            :stale
        end

      _ ->
        :stale
    end
  end

  @spec commit_identity_rekey(
          state(),
          String.t(),
          identity_reservation_entry(),
          session_entry(),
          String.t()
        ) :: {:ok, String.t(), state()} | :stale
  defp commit_identity_rekey(state, target_id, reservation, entry, token) do
    source_id = reservation.source_id

    if occupied_session_id?(state, target_id) do
      :stale
    else
      entry = reset_startup_delivery_after_rekey(entry)

      rekeyed_entry = %{
        entry
        | token: token,
          restart_opts: Keyword.put(entry.restart_opts, :session_id, target_id)
      }

      sessions = state.sessions |> Map.delete(source_id) |> Map.put(target_id, rekeyed_entry)

      if entry.runner_launch,
        do: LaunchCustody.rekey(state.custody_token, entry.runner_launch, target_id)

      new_state = %{
        state
        | sessions: sessions,
          next_id: next_id_after_start(state, target_id),
          drain: rekey_drain_pending(state.drain, source_id, target_id),
          background_subagents:
            rekey_background_subagents(state.background_subagents, source_id, target_id)
      }

      {:ok, target_id, release_identity_reservation(new_state, target_id, reservation.reference)}
    end
  end

  @spec reset_startup_delivery_after_rekey(session_entry()) :: session_entry()
  defp reset_startup_delivery_after_rekey(
         %{startup_delivery: %{phase: {:retry_wait, _session_ref, timer_ref, _token}} = delivery} =
           entry
       ) do
    Process.cancel_timer(timer_ref)
    %{entry | startup_delivery: %{delivery | phase: :pending}}
  end

  defp reset_startup_delivery_after_rekey(entry), do: entry

  @spec abort_managed_identity(state(), pid(), identity_reservation()) :: state()
  defp abort_managed_identity(state, owner_pid, {target_id, reservation_ref}) do
    staged =
      Map.reject(state.staged_identity_commits, fn {_ref, entry} ->
        entry.owner_pid == owner_pid and entry.target_id == target_id and
          entry.reference == reservation_ref
      end)

    state = %{state | staged_identity_commits: staged}

    next_state =
      case Map.fetch(state.identity_reservations, target_id) do
        {:ok, %{owner_pid: ^owner_pid, reference: ^reservation_ref}} ->
          release_identity_reservation(state, target_id, reservation_ref)

        _ ->
          state
      end

    flush_pending_stops_if_unstaged(next_state, owner_pid)
  end

  @spec request_public_stop(state(), String.t(), session_entry(), GenServer.from(), pid()) ::
          {:noreply, state()}
          | {:reply, :ok | {:error, :not_found} | {:stop_session, GenServer.server(), pid()},
             state()}
  defp request_public_stop(state, id, entry, from, caller) do
    if published_session?(state, entry) do
      case entry do
        %{monitor_ref: ref, stop_pending?: false} when is_reference(ref) ->
          maybe_defer_stop(state, id, entry, from, caller)

        %{monitor_ref: nil} ->
          entry = cancel_restart_timer(entry)
          entry = %{entry | pid: nil, restart_state: nil, stop_pending?: true}
          {:reply, :ok, finish_pending_stop(state, id, entry)}

        %{stop_pending?: true} ->
          {:reply, :ok, state}
      end
    else
      {:reply, {:error, :not_found}, state}
    end
  end

  @spec maybe_defer_stop(state(), String.t(), session_entry(), GenServer.from(), pid()) ::
          {:noreply, state()}
          | {:reply, :ok | {:stop_session, GenServer.server(), pid()}, state()}
  defp maybe_defer_stop(state, _id, %{runner_launch: ref}, _from, _caller)
       when is_reference(ref),
       do: {:reply, :ok, retire_runner_launch(state, ref)}

  defp maybe_defer_stop(state, session_id, %{pid: pid} = entry, from, caller_pid) do
    if owner_has_staged_identity_commit?(state, pid) do
      {:noreply, enqueue_pending_stop(state, pid, from, caller_pid)}
    else
      entry = %{entry | restart_state: nil, stop_pending?: true}

      {:reply, {:stop_session, state.session_supervisor, pid},
       finish_pending_stop(state, session_id, entry)}
    end
  end

  @spec owner_has_staged_identity_commit?(state(), pid()) :: boolean()
  defp owner_has_staged_identity_commit?(state, owner_pid) do
    Enum.any?(state.staged_identity_commits, fn {_ref, entry} ->
      entry.owner_pid == owner_pid
    end)
  end

  @spec stop_queued_for_owner?(state(), pid()) :: boolean()
  defp stop_queued_for_owner?(state, owner_pid) do
    Map.has_key?(state.pending_stops, owner_pid)
  end

  @spec enqueue_pending_stop(state(), pid(), GenServer.from(), pid()) :: state()
  defp enqueue_pending_stop(state, owner_pid, from, caller_pid) do
    waiter = %{from: from, caller_pid: caller_pid, caller_ref: Process.monitor(caller_pid)}

    pending_stops =
      Map.update(state.pending_stops, owner_pid, [waiter], fn existing ->
        [waiter | existing]
      end)

    %{state | pending_stops: pending_stops}
  end

  @spec flush_pending_stops_if_unstaged(state(), pid()) :: state()
  defp flush_pending_stops_if_unstaged(state, owner_pid) do
    if owner_has_staged_identity_commit?(state, owner_pid) do
      state
    else
      state |> resume_runner_retirement(owner_pid) |> flush_pending_stops(owner_pid)
    end
  end

  @spec flush_pending_stops(state(), pid()) :: state()
  defp flush_pending_stops(state, owner_pid) do
    {waiters, next_state} = pop_pending_stops(state, owner_pid)

    case waiters |> Enum.reverse() |> demonitor_and_filter_live_waiters() do
      [] ->
        next_state

      [first_waiter | rest_waiters] = live_waiters ->
        case find_session_by_pid(next_state.sessions, owner_pid) do
          {session_id, %{monitor_ref: ref, pid: ^owner_pid, stop_pending?: false} = entry}
          when is_reference(ref) ->
            entry = %{entry | restart_state: nil, stop_pending?: true}
            updated = finish_pending_stop(next_state, session_id, entry)

            GenServer.reply(
              first_waiter.from,
              {:stop_session, updated.session_supervisor, owner_pid}
            )

            Enum.each(rest_waiters, &GenServer.reply(&1.from, :ok))
            updated

          _ ->
            Enum.each(live_waiters, &GenServer.reply(&1.from, :ok))
            next_state
        end
    end
  end

  @spec pop_pending_stops(state(), pid()) :: {[pending_stop_waiter()], state()}
  defp pop_pending_stops(state, owner_pid) do
    case Map.pop(state.pending_stops, owner_pid) do
      {nil, pending_stops} -> {[], %{state | pending_stops: pending_stops}}
      {waiters, pending_stops} -> {waiters, %{state | pending_stops: pending_stops}}
    end
  end

  @spec drop_pending_stop_caller_ref(state(), reference()) :: state()
  defp drop_pending_stop_caller_ref(state, _ref) when map_size(state.pending_stops) == 0,
    do: state

  defp drop_pending_stop_caller_ref(state, ref) do
    pending_stops =
      Enum.reduce(state.pending_stops, %{}, fn {owner_pid, waiters}, acc ->
        case Enum.reject(waiters, &(&1.caller_ref == ref)) do
          [] -> acc
          remaining -> Map.put(acc, owner_pid, remaining)
        end
      end)

    %{state | pending_stops: pending_stops}
  end

  @spec demonitor_and_filter_live_waiters([pending_stop_waiter()]) :: [pending_stop_waiter()]
  defp demonitor_and_filter_live_waiters(waiters) do
    Enum.filter(waiters, fn %{caller_ref: caller_ref, caller_pid: caller_pid} ->
      Process.demonitor(caller_ref, [:flush])
      Process.alive?(caller_pid)
    end)
  end

  @spec reply_stopped_to_waiters([pending_stop_waiter()]) :: :ok
  defp reply_stopped_to_waiters(waiters) do
    waiters
    |> demonitor_and_filter_live_waiters()
    |> Enum.each(&GenServer.reply(&1.from, :ok))
  end

  @spec rekey_drain_pending(drain_state() | nil, String.t(), String.t()) :: drain_state() | nil
  defp rekey_drain_pending(nil, _source_id, _target_id), do: nil

  defp rekey_drain_pending(%{pending: pending} = drain, source_id, target_id) do
    if MapSet.member?(pending, source_id) do
      %{drain | pending: pending |> MapSet.delete(source_id) |> MapSet.put(target_id)}
    else
      drain
    end
  end

  @spec abort_owner_identity_reservation(state(), pid()) :: state()
  defp abort_owner_identity_reservation(state, owner_pid) do
    case Map.fetch(state.identity_reservations_by_owner, owner_pid) do
      {:ok, target_id} ->
        case Map.fetch(state.identity_reservations, target_id) do
          {:ok, %{owner_pid: ^owner_pid, reference: reservation_ref}} ->
            release_identity_reservation(state, target_id, reservation_ref)

          _ ->
            %{
              state
              | identity_reservations_by_owner:
                  Map.delete(state.identity_reservations_by_owner, owner_pid)
            }
        end

      :error ->
        state
    end
  end

  @spec release_identity_reservation(state(), String.t(), reference()) :: state()
  defp release_identity_reservation(state, target_id, reservation_ref) do
    case Map.fetch(state.identity_reservations, target_id) do
      {:ok, %{reference: ^reservation_ref, owner_pid: owner_pid}} ->
        %{
          state
          | identity_reservations: Map.delete(state.identity_reservations, target_id),
            identity_reservations_by_owner:
              Map.delete(state.identity_reservations_by_owner, owner_pid)
        }

      _ ->
        state
    end
  end

  @spec rekey_background_subagents(%{String.t() => Handle.t()}, String.t(), String.t()) ::
          %{String.t() => Handle.t()}
  defp rekey_background_subagents(background_subagents, source_id, target_id) do
    background_subagents =
      case Map.pop(background_subagents, source_id) do
        {nil, remaining} ->
          remaining

        {handle, remaining} ->
          Map.put(remaining, target_id, Handle.with_session_id(handle, target_id))
      end

    Map.new(background_subagents, fn {session_id, handle} ->
      parent_session_id =
        if handle.parent_session_id == source_id, do: target_id, else: handle.parent_session_id

      {session_id, Handle.with_parent_session_id(handle, parent_session_id)}
    end)
  end

  @spec active_session_entry?(session_entry()) :: boolean()
  defp active_session_entry?(%{monitor_ref: ref}) when is_reference(ref), do: true
  defp active_session_entry?(_entry), do: false

  @spec handle_session_restart_down(state(), String.t(), session_entry(), pid(), term()) ::
          {:noreply, state()}
  defp handle_session_restart_down(state, session_id, entry, old_pid, reason) do
    Minga.Buffer.clear_minga_cursors(session_id)

    case next_restart_attempt(entry, old_pid, reason) do
      {:ok, entry, delay_ms} ->
        entry = %{entry | monitor_ref: nil}

        if (is_pid(entry.provider_pid) and Process.alive?(entry.provider_pid)) or
             map_size(entry.effect_worker_refs) > 0 do
          {:noreply, put_session_entry(state, session_id, entry)}
        else
          schedule_session_restart(state, session_id, entry, delay_ms)
        end

      :exhausted ->
        Minga.Log.error(
          :agent,
          "[SessionManager] Exhausted restart attempts for session #{session_id} after #{inspect(reason)}"
        )

        broadcast_session_stopped(session_id, old_pid, {:restart_exhausted, reason})
        entry = %{entry | pid: nil, monitor_ref: nil, restart_state: nil, stop_pending?: true}
        {:noreply, finish_pending_stop(state, session_id, entry)}
    end
  end

  @spec schedule_session_restart(state(), String.t(), session_entry(), non_neg_integer()) ::
          {:noreply, state()}
  defp schedule_session_restart(state, session_id, entry, delay_ms) do
    timer_token = make_ref()

    timer_ref =
      Process.send_after(
        self(),
        {:restart_session, session_id, timer_token},
        delay_ms
      )

    entry = put_restart_timer(entry, timer_ref, timer_token)
    {:noreply, put_session_entry(state, session_id, entry)}
  end

  @spec handle_provider_down(state(), reference(), pid()) :: {:noreply, state()}
  defp handle_provider_down(state, ref, _pid) do
    case find_session_by_provider_ref(state.sessions, ref) do
      {session_id, %{stop_pending?: true} = entry} ->
        entry = %{entry | provider_pid: nil, provider_monitor_ref: nil}
        {:noreply, finish_pending_stop(state, session_id, entry)}

      {session_id, %{monitor_ref: nil, restart_state: %{attempts: _attempts}} = entry} ->
        entry = %{entry | provider_pid: nil, provider_monitor_ref: nil}

        if map_size(entry.effect_worker_refs) == 0 do
          schedule_session_restart(state, session_id, entry, restart_delay_for_entry(entry))
        else
          {:noreply, put_session_entry(state, session_id, entry)}
        end

      {session_id, entry} ->
        entry = %{entry | provider_pid: nil, provider_monitor_ref: nil}
        {:noreply, put_session_entry(state, session_id, entry)}

      nil ->
        {:noreply, state}
    end
  end

  @spec handle_effect_worker_down(state(), reference(), pid()) :: {:noreply, state()}
  defp handle_effect_worker_down(state, ref, _pid) do
    case find_session_by_effect_worker_ref(state.sessions, ref) do
      {session_id, entry} ->
        effect_worker_refs =
          Enum.reject(entry.effect_worker_refs, fn {_worker_pid, worker_ref} ->
            worker_ref == ref
          end)
          |> Map.new()

        entry = %{entry | effect_worker_refs: effect_worker_refs}
        maybe_schedule_after_worker_down(state, session_id, entry)

      nil ->
        {:noreply, state}
    end
  end

  @spec maybe_schedule_after_worker_down(state(), String.t(), session_entry()) ::
          {:noreply, state()}
  defp maybe_schedule_after_worker_down(
         state,
         session_id,
         %{stop_pending?: true} = entry
       ) do
    {:noreply, finish_pending_stop(state, session_id, entry)}
  end

  defp maybe_schedule_after_worker_down(state, session_id, entry) do
    case {entry.monitor_ref, entry.restart_state, map_size(entry.effect_worker_refs)} do
      {nil, %{attempts: _attempts}, 0} ->
        if is_pid(entry.provider_pid) and Process.alive?(entry.provider_pid) do
          {:noreply, put_session_entry(state, session_id, entry)}
        else
          if is_reference(entry.provider_monitor_ref) do
            Process.demonitor(entry.provider_monitor_ref, [:flush])
          end

          entry = %{entry | provider_pid: nil, provider_monitor_ref: nil}
          schedule_session_restart(state, session_id, entry, restart_delay_for_entry(entry))
        end

      _ ->
        {:noreply, put_session_entry(state, session_id, entry)}
    end
  end

  @spec finish_pending_stop(state(), String.t(), session_entry()) :: state()
  defp finish_pending_stop(state, session_id, entry) do
    case {entry.pid, entry.provider_pid, map_size(entry.effect_worker_refs)} do
      {nil, nil, 0} ->
        remove_session(state, session_id)

      _generation_still_running ->
        put_session_entry(state, session_id, entry)
    end
  end

  @spec cancel_restart_timer(session_entry()) :: session_entry()
  defp cancel_restart_timer(%{restart_state: %{timer_ref: timer_ref} = restart_state} = entry) do
    if is_reference(timer_ref), do: Process.cancel_timer(timer_ref)
    %{entry | restart_state: %{restart_state | timer_ref: nil, timer_token: nil}}
  end

  defp cancel_restart_timer(entry), do: entry

  @spec register_effect_workers(session_entry(), pid(), [pid()]) ::
          {:ok, session_entry()} | :provider_mismatch
  defp register_effect_workers(%{provider_pid: nil} = entry, provider_pid, worker_pids) do
    entry = %{
      entry
      | provider_pid: provider_pid,
        provider_monitor_ref: Process.monitor(provider_pid)
    }

    register_effect_workers(entry, provider_pid, worker_pids)
  end

  defp register_effect_workers(%{provider_pid: provider_pid} = entry, provider_pid, worker_pids) do
    entry = cancel_restart_timer(entry)

    {:ok, Enum.reduce(worker_pids, entry, &monitor_effect_worker(&2, &1))}
  end

  defp register_effect_workers(_entry, _provider_pid, _worker_pids), do: :provider_mismatch

  @spec monitor_effect_worker(session_entry(), pid()) :: session_entry()
  defp monitor_effect_worker(%{effect_worker_refs: refs} = entry, pid) do
    if Map.has_key?(refs, pid) do
      entry
    else
      %{entry | effect_worker_refs: Map.put(refs, pid, Process.monitor(pid))}
    end
  end

  @spec restart_delay_for_entry(session_entry()) :: non_neg_integer()
  defp restart_delay_for_entry(%{restart_opts: opts, restart_state: %{attempts: attempts}}) do
    restart_delay_ms(restart_policy(opts), attempts)
  end

  @spec handle_session_restart_timeout(state(), String.t(), session_entry()) ::
          {:noreply, state()}
  defp handle_session_restart_timeout(state, session_id, entry) do
    entry = cancel_restart_timer(entry)

    if previous_generation_active?(entry) do
      {:noreply, put_session_entry(state, session_id, entry)}
    else
      do_handle_session_restart_timeout(state, session_id, entry)
    end
  end

  @spec previous_generation_active?(session_entry()) :: boolean()
  defp previous_generation_active?(%{provider_pid: provider_pid, effect_worker_refs: workers}) do
    map_size(workers) > 0 or (is_pid(provider_pid) and Process.alive?(provider_pid))
  end

  @spec do_handle_session_restart_timeout(state(), String.t(), session_entry()) ::
          {:noreply, state()}
  defp do_handle_session_restart_timeout(state, session_id, entry) do
    restart_state = entry.restart_state

    case restart_managed_session(state, session_id, entry) do
      {:ok, new_state, new_pid} ->
        new_state = restore_restarted_session_state(new_state, session_id, new_pid, entry)
        new_state = schedule_pending_startup_prompt(new_state, session_id)

        broadcast_session_restarted(
          session_id,
          restart_state.old_pid,
          new_pid,
          restart_state.reason
        )

        {:noreply, new_state}

      {:error, restart_reason, new_state} ->
        Minga.Log.error(
          :agent,
          "[SessionManager] Failed to restart session #{session_id} after #{inspect(restart_state.reason)}: #{inspect(restart_reason)}"
        )

        case next_restart_attempt(
               %{entry | restart_state: %{restart_state | timer_ref: nil, timer_token: nil}},
               restart_state.old_pid,
               {:restart_failed, restart_reason}
             ) do
          {:ok, retry_entry, delay_ms} ->
            timer_token = make_ref()

            timer_ref =
              Process.send_after(
                self(),
                {:restart_session, session_id, timer_token},
                delay_ms
              )

            retry_entry = put_restart_timer(retry_entry, timer_ref, timer_token)

            {:noreply, put_session_entry(new_state, session_id, retry_entry)}

          :exhausted ->
            Minga.Log.error(
              :agent,
              "[SessionManager] Exhausted restart attempts for session #{session_id} while recovering: #{inspect(restart_reason)}"
            )

            broadcast_session_stopped(
              session_id,
              restart_state.old_pid,
              {:restart_exhausted, restart_reason}
            )

            terminal_entry = %{
              entry
              | pid: nil,
                monitor_ref: nil,
                restart_state: nil,
                stop_pending?: true
            }

            {:noreply, finish_pending_stop(new_state, session_id, terminal_entry)}
        end
    end
  end

  @spec remove_session(state(), String.t()) :: state()
  defp remove_session(state, session_id) do
    case Map.fetch(state.sessions, session_id) do
      {:ok, entry} ->
        case entry.restart_state do
          %{timer_ref: timer_ref} when is_reference(timer_ref) -> Process.cancel_timer(timer_ref)
          _restart_state -> :ok
        end

        if is_reference(entry.provider_monitor_ref) do
          Process.demonitor(entry.provider_monitor_ref, [:flush])
        end

        Enum.each(entry.effect_worker_refs, fn {_pid, ref} ->
          Process.demonitor(ref, [:flush])
        end)

        release_task_conversation(entry.restart_opts)

      :error ->
        :ok
    end

    sessions = Map.delete(state.sessions, session_id)
    background_subagents = Map.delete(state.background_subagents, session_id)
    state = %{state | sessions: sessions, background_subagents: background_subagents}
    drop_drain_pending(state, session_id)
  end

  @spec release_task_conversation(keyword()) :: :ok
  defp release_task_conversation(opts) do
    case Keyword.get(opts, :managed_task_conversation) do
      {owner, id, token} ->
        send(owner, {:task_conversation_released, id, token})

      nil ->
        :ok
    end

    :ok
  end

  @spec next_restart_attempt(session_entry(), pid(), term()) ::
          {:ok, session_entry(), non_neg_integer()} | :exhausted
  defp next_restart_attempt(%{restart_opts: opts} = entry, old_pid, reason) do
    # `:restart_clock` replaces the monotonic clock the restart window is measured on, so a test can move time.
    now_ms = Keyword.get(opts, :restart_clock, &default_restart_clock/0).()
    policy = restart_policy(opts)
    current = entry.restart_state

    {attempts, window_started_at_ms} =
      case current do
        %{window_started_at_ms: window_started_at_ms, attempts: attempts}
        when now_ms - window_started_at_ms <= policy.window_ms ->
          {attempts + 1, window_started_at_ms}

        _ ->
          {1, now_ms}
      end

    if attempts > policy.max_attempts do
      :exhausted
    else
      restart_state = %{
        attempts: attempts,
        window_started_at_ms: window_started_at_ms,
        timer_ref: nil,
        timer_token: nil,
        old_pid: old_pid,
        reason: reason
      }

      {:ok, %{entry | restart_state: restart_state}, restart_delay_ms(policy, attempts)}
    end
  end

  @spec default_restart_clock() :: integer()
  defp default_restart_clock, do: System.monotonic_time(:millisecond)

  @spec put_restart_timer(session_entry(), reference(), reference()) :: session_entry()
  defp put_restart_timer(entry, timer_ref, timer_token) do
    %{
      entry
      | restart_state: %{entry.restart_state | timer_ref: timer_ref, timer_token: timer_token}
    }
  end

  @spec put_session_entry(state(), String.t(), session_entry()) :: state()
  defp put_session_entry(state, session_id, entry) do
    %{state | sessions: Map.put(state.sessions, session_id, entry)}
  end

  @spec restart_policy(keyword()) :: %{
          base_delay_ms: pos_integer(),
          max_attempts: pos_integer(),
          max_delay_ms: pos_integer(),
          window_ms: non_neg_integer()
        }
  defp restart_policy(opts) do
    %{
      base_delay_ms: Keyword.get(opts, :restart_backoff_base_ms, @restart_default_base_delay_ms),
      max_attempts: Keyword.get(opts, :restart_max_attempts, @restart_default_max_attempts),
      max_delay_ms: Keyword.get(opts, :restart_backoff_max_ms, @restart_default_max_delay_ms),
      window_ms: Keyword.get(opts, :restart_window_ms, @restart_default_window_ms)
    }
  end

  @spec restart_delay_ms(
          %{
            base_delay_ms: pos_integer(),
            max_attempts: pos_integer(),
            max_delay_ms: pos_integer(),
            window_ms: non_neg_integer()
          },
          pos_integer()
        ) :: pos_integer()
  defp restart_delay_ms(%{base_delay_ms: base_delay_ms, max_delay_ms: max_delay_ms}, attempts) do
    exponential = base_delay_ms * round(:math.pow(2, attempts - 1))
    min(exponential, max_delay_ms)
  end

  @spec restore_restarted_session_state(state(), String.t(), pid(), session_entry()) :: state()
  defp restore_restarted_session_state(state, session_id, new_pid, entry) do
    restart_state = %{entry.restart_state | timer_ref: nil, timer_token: nil}

    entry = %{
      entry
      | pid: new_pid,
        monitor_ref: Process.monitor(new_pid),
        restart_state: restart_state
    }

    state = put_session_entry(state, session_id, entry)

    background_subagents =
      state.background_subagents
      |> update_background_subagent_pid(session_id, new_pid)
      |> update_background_subagent_parent_pid(restart_state.old_pid, new_pid)

    state = %{state | background_subagents: background_subagents}

    case maybe_restore_persisted_restart(new_pid, session_id, entry.restart_opts) do
      :restored ->
        Minga.Log.info(
          :agent,
          "[SessionManager] Restored persisted state for restarted session #{session_id}"
        )

        state

      :skipped ->
        state

      {:uncertain, reason} ->
        log_restart_restore_uncertain(session_id, entry.restart_opts, reason)
        Session.add_system_message(new_pid, restart_restore_uncertain_message(reason), :error)
        state

      {:degraded, reason} ->
        log_restart_restore_failure(session_id, entry.restart_opts, reason)
        Session.add_system_message(new_pid, restart_restore_warning_message(reason), :error)
        state
    end
  end

  @spec maybe_restore_persisted_restart(pid(), String.t(), keyword()) ::
          :restored | :skipped | {:uncertain, term()} | {:degraded, term()}
  defp maybe_restore_persisted_restart(pid, session_id, opts) do
    if Keyword.get(opts, :persist?, true) do
      case Session.load_session(pid, session_id) do
        :ok ->
          :restored

        {:error, {:checkpoint_reconciliation_uncertain, reason}} ->
          {:uncertain, reason}

        {:error, reason} ->
          {:degraded, reason}
      end
    else
      Minga.Log.debug(
        :agent,
        "[SessionManager] Restarted session #{session_id} without persisted state (persist?: false)"
      )

      :skipped
    end
  end

  @spec log_restart_restore_uncertain(String.t(), keyword(), term()) :: :ok
  defp log_restart_restore_uncertain(session_id, opts, reason) do
    session_store_dir = resolved_session_store_dir(opts)

    Minga.Log.warning(
      :agent,
      "[SessionManager] Restarted session #{session_id} from #{inspect(session_store_dir)} restored prior context, but disk durability after checkpoint reconciliation is uncertain: #{inspect(reason)}"
    )

    :ok
  end

  @spec restart_restore_uncertain_message(term()) :: String.t()
  defp restart_restore_uncertain_message(reason) do
    "Session restarted and restored prior context, but disk durability after checkpoint reconciliation could not be confirmed: #{inspect(reason)}"
  end

  @spec log_restart_restore_failure(String.t(), keyword(), term()) :: :ok
  defp log_restart_restore_failure(session_id, opts, reason) do
    session_store_dir = resolved_session_store_dir(opts)

    message =
      "[SessionManager] Restarted session #{session_id} from #{inspect(session_store_dir)} could not restore prior context: #{inspect(reason)}"

    case reason do
      :enoent -> Minga.Log.warning(:agent, message)
      _ -> Minga.Log.error(:agent, message)
    end

    :ok
  end

  @spec restart_restore_warning_message(term()) :: String.t()
  defp restart_restore_warning_message(reason) do
    "Session restarted after crash, but prior context could not be restored: #{inspect(reason)}"
  end

  @spec resolved_session_store_dir(keyword()) :: String.t()
  defp resolved_session_store_dir(opts) do
    SessionStore.sessions_dir(Keyword.get(opts, :session_store_dir))
  end

  @startup_prompt_retry_base_ms 10
  @startup_prompt_retry_max_ms 1_000
  @background_prompt_call_timeout_ms 30_000

  @spec startup_delivery_for_task_ref(%{String.t() => session_entry()}, term()) ::
          {String.t(), session_entry(), startup_delivery(), String.t(), reference(), pid()}
          | nil
  defp startup_delivery_for_task_ref(sessions, task_ref) do
    Enum.find_value(sessions, fn {session_id, entry} ->
      case entry.startup_delivery do
        %{
          phase: {:in_flight, expected_session_id, session_ref, ^task_ref, task_pid}
        } = delivery ->
          {session_id, entry, delivery, expected_session_id, session_ref, task_pid}

        _ ->
          nil
      end
    end)
  end

  @spec handle_startup_prompt_result(
          state(),
          term(),
          reference(),
          String.t(),
          reference(),
          term()
        ) :: state()
  defp handle_startup_prompt_result(
         state,
         task_ref,
         delivery_ref,
         expected_session_id,
         session_ref,
         outcome
       ) do
    case startup_delivery_for_task_ref(state.sessions, task_ref) do
      {session_id, entry,
       %{
         reference: ^delivery_ref,
         phase: {:in_flight, ^expected_session_id, ^session_ref, _, _}
       } = delivery, _, _, _} ->
        handle_startup_prompt_outcome(
          state,
          session_id,
          expected_session_id,
          entry,
          delivery,
          session_ref,
          outcome
        )

      _ ->
        state
    end
  end

  @spec handle_startup_prompt_outcome(
          state(),
          String.t(),
          String.t(),
          session_entry(),
          startup_delivery(),
          reference(),
          term()
        ) :: state()
  defp handle_startup_prompt_outcome(
         state,
         session_id,
         _expected_session_id,
         %{stop_pending?: true} = entry,
         delivery,
         _session_ref,
         _outcome
       ) do
    clear_startup_delivery(state, session_id, entry, delivery)
  end

  defp handle_startup_prompt_outcome(
         state,
         session_id,
         _expected_session_id,
         entry,
         delivery,
         _session_ref,
         outcome
       )
       when outcome in [:ok, {:queued, :steering}] do
    clear_startup_delivery(state, session_id, entry, delivery)
  end

  defp handle_startup_prompt_outcome(
         state,
         session_id,
         _expected_session_id,
         entry,
         delivery,
         _session_ref,
         {:error, reason}
       )
       when reason in [:provider_not_ready, :credentials_pending, :session_id_changed] do
    retry_startup_delivery(state, session_id, entry, delivery)
  end

  defp handle_startup_prompt_outcome(
         state,
         session_id,
         expected_session_id,
         entry,
         delivery,
         session_ref,
         {:exit, reason}
       ) do
    mark_startup_delivery_indeterminate(
      state,
      session_id,
      expected_session_id,
      entry,
      delivery,
      session_ref,
      {:session_call_exit, reason}
    )
  end

  defp handle_startup_prompt_outcome(
         state,
         session_id,
         expected_session_id,
         entry,
         delivery,
         _session_ref,
         {:error, reason}
       ) do
    state = clear_startup_delivery(state, session_id, entry, delivery)

    Minga.Log.warning(
      :agent,
      "[SessionManager] Background sub-agent startup prompt for session #{expected_session_id} (currently registered as #{session_id}) failed: #{inspect(reason)}"
    )

    case Map.fetch(state.sessions, session_id) do
      {:ok, %{pid: pid, stop_pending?: false}} when is_pid(pid) ->
        Session.add_system_message_for_id(
          pid,
          expected_session_id,
          "Background sub-agent failed to start: #{inspect(reason)}",
          :error
        )

      _ ->
        :ok
    end

    state
  end

  defp handle_startup_prompt_outcome(
         state,
         session_id,
         expected_session_id,
         entry,
         delivery,
         session_ref,
         outcome
       ) do
    mark_startup_delivery_indeterminate(
      state,
      session_id,
      expected_session_id,
      entry,
      delivery,
      session_ref,
      {:unexpected_outcome, outcome}
    )
  end

  @spec clear_startup_delivery(state(), String.t(), session_entry(), startup_delivery()) ::
          state()
  defp clear_startup_delivery(state, session_id, entry, _delivery) do
    put_session_entry(state, session_id, %{entry | startup_delivery: nil})
  end

  @spec retry_startup_delivery(state(), String.t(), session_entry(), startup_delivery()) ::
          state()
  defp retry_startup_delivery(state, session_id, entry, delivery) do
    delivery = %{delivery | attempt: delivery.attempt + 1}

    case {entry.monitor_ref, entry.pid, entry.stop_pending?} do
      {session_ref, pid, false} when is_reference(session_ref) and is_pid(pid) ->
        timer_token = make_ref()

        timer_ref =
          Process.send_after(
            self(),
            {:retry_background_prompt, session_id, delivery.reference, session_ref, timer_token},
            startup_prompt_retry_delay(delivery.attempt)
          )

        delivery = %{
          delivery
          | phase: {:retry_wait, session_ref, timer_ref, timer_token}
        }

        put_session_entry(state, session_id, %{entry | startup_delivery: delivery})

      _ ->
        put_session_entry(state, session_id, %{
          entry
          | startup_delivery: %{delivery | phase: :pending}
        })
    end
  end

  @spec startup_prompt_retry_delay(non_neg_integer()) :: pos_integer()
  defp startup_prompt_retry_delay(attempt) do
    shift = min(attempt, 7)
    min(@startup_prompt_retry_base_ms * 2 ** shift, @startup_prompt_retry_max_ms)
  end

  @spec mark_startup_delivery_indeterminate(
          state(),
          String.t(),
          String.t(),
          session_entry(),
          startup_delivery(),
          reference(),
          term()
        ) :: state()
  defp mark_startup_delivery_indeterminate(
         state,
         session_id,
         expected_session_id,
         entry,
         delivery,
         session_ref,
         reason
       ) do
    delivery = %{delivery | phase: {:indeterminate, session_ref, reason}}

    Minga.Log.error(
      :agent,
      "[SessionManager] Background sub-agent startup prompt for session #{expected_session_id} (currently registered as #{session_id}) has unknown outcome and will not be retried: #{inspect(reason)}"
    )

    put_session_entry(state, session_id, %{entry | startup_delivery: delivery})
  end

  @spec reset_startup_delivery_after_down(session_entry(), reference()) :: session_entry()
  defp reset_startup_delivery_after_down(
         %{startup_delivery: %{phase: {:retry_wait, session_ref, timer_ref, _token}} = delivery} =
           entry,
         session_ref
       ) do
    Process.cancel_timer(timer_ref)
    %{entry | startup_delivery: %{delivery | phase: :pending}}
  end

  defp reset_startup_delivery_after_down(entry, _session_ref), do: entry

  @spec schedule_pending_startup_prompt(state(), String.t()) :: state()
  defp schedule_pending_startup_prompt(state, session_id) do
    case Map.fetch(state.sessions, session_id) do
      {:ok, %{startup_delivery: %{reference: delivery_ref, phase: :pending}}} ->
        send(self(), {:deliver_background_prompt, session_id, delivery_ref})
        state

      _ ->
        state
    end
  end

  @spec start_startup_prompt_task(
          state(),
          pid(),
          String.t(),
          reference(),
          startup_delivery()
        ) :: {:ok, Task.t()} | {:error, term()}
  defp start_startup_prompt_task(state, pid, session_id, session_ref, delivery) do
    {:ok,
     Task.Supervisor.async_nolink(state.startup_task_supervisor, fn ->
       outcome = send_startup_prompt(pid, session_id, delivery)
       {:startup_prompt_result, delivery.reference, session_id, session_ref, outcome}
     end)}
  catch
    :exit, reason -> {:error, reason}
  end

  @spec send_startup_prompt(pid(), String.t(), startup_delivery()) ::
          :ok | {:queued, :steering} | {:error, term()} | {:exit, term()}
  defp send_startup_prompt(pid, id, delivery) do
    Session.send_prompt_for_id(pid, id, delivery.prompt, @background_prompt_call_timeout_ms)
  catch
    :exit, reason -> {:exit, reason}
  end

  @spec log_startup_prompt_task_failure(String.t(), term()) :: :ok
  defp log_startup_prompt_task_failure(session_id, reason) do
    Minga.Log.error(
      :agent,
      "[SessionManager] Could not start background sub-agent #{session_id} startup prompt task: #{inspect(reason)}"
    )

    :ok
  end

  @spec parent_session_id(state(), pid() | nil) :: String.t() | nil
  defp parent_session_id(_state, nil), do: nil

  defp parent_session_id(state, parent_pid) when is_pid(parent_pid) do
    case find_session_by_pid(state.sessions, parent_pid) do
      {session_id, _entry} -> session_id
      nil -> safe_session_id(parent_pid)
    end
  end

  @spec safe_session_id(pid()) :: String.t() | nil
  defp safe_session_id(pid) do
    Session.session_id(pid)
  catch
    :exit, _ -> nil
  end

  @spec filter_background_subagents([Handle.t()], pid() | nil) :: [Handle.t()]
  defp filter_background_subagents(handles, nil), do: handles

  defp filter_background_subagents(handles, parent_pid) when is_pid(parent_pid) do
    Enum.filter(handles, &(&1.parent_pid == parent_pid))
  end

  @spec restart_managed_session(state(), String.t(), session_entry()) ::
          {:ok, state(), pid()} | {:error, term(), state()}
  defp restart_managed_session(state, _session_id, %{restart_opts: restart_opts}) do
    case MingaAgent.Supervisor.start_session(state.session_supervisor, restart_opts) do
      {:ok, pid} ->
        {:ok, state, pid}

      {:error, restart_reason} ->
        {:error, restart_reason, state}
    end
  end

  @spec update_background_subagent_pid(%{String.t() => Handle.t()}, String.t(), pid()) ::
          %{String.t() => Handle.t()}
  defp update_background_subagent_pid(background_subagents, session_id, pid) do
    case Map.fetch(background_subagents, session_id) do
      {:ok, handle} -> Map.put(background_subagents, session_id, Handle.with_pid(handle, pid))
      :error -> background_subagents
    end
  end

  @spec update_background_subagent_parent_pid(%{String.t() => Handle.t()}, pid(), pid()) ::
          %{String.t() => Handle.t()}
  defp update_background_subagent_parent_pid(background_subagents, old_parent_pid, new_parent_pid) do
    Enum.reduce(background_subagents, background_subagents, fn
      {session_id, %Handle{parent_pid: ^old_parent_pid} = handle}, acc ->
        Map.put(acc, session_id, Handle.with_parent_pid(handle, new_parent_pid))

      _entry, acc ->
        acc
    end)
  end

  @spec broadcast_background_subagent_started(Handle.t()) :: :ok
  defp broadcast_background_subagent_started(%Handle{} = handle) do
    Minga.Events.broadcast(:background_subagent_started, handle)
  end

  @spec find_session_by_ref(%{String.t() => session_entry()}, reference()) ::
          {String.t(), session_entry()} | nil
  defp find_session_by_ref(sessions, ref) do
    Enum.find(sessions, fn {_id, entry} -> entry.monitor_ref == ref end)
  end

  @spec find_session_by_provider_ref(%{String.t() => session_entry()}, reference()) ::
          {String.t(), session_entry()} | nil
  defp find_session_by_provider_ref(sessions, ref) do
    Enum.find(sessions, fn {_id, entry} -> entry.provider_monitor_ref == ref end)
  end

  @spec find_session_by_effect_worker_ref(%{String.t() => session_entry()}, reference()) ::
          {String.t(), session_entry()} | nil
  defp find_session_by_effect_worker_ref(sessions, ref) do
    Enum.find(sessions, fn {_id, entry} ->
      Enum.any?(entry.effect_worker_refs, fn {_pid, worker_ref} -> worker_ref == ref end)
    end)
  end

  @spec find_session_by_owner_pid(%{String.t() => session_entry()}, pid()) ::
          {String.t(), session_entry()} | nil
  defp find_session_by_owner_pid(sessions, pid) do
    Enum.find(sessions, fn {_id, entry} -> entry.pid == pid end)
  end

  @spec find_session_by_pid(%{String.t() => session_entry()}, pid()) ::
          {String.t(), session_entry()} | nil
  defp find_session_by_pid(sessions, pid) do
    Enum.find(sessions, fn {_id, entry} ->
      entry.pid == pid and is_reference(entry.monitor_ref)
    end)
  end

  @spec should_restart_session?(term()) :: boolean()
  defp should_restart_session?(:normal), do: false
  defp should_restart_session?(:shutdown), do: false
  defp should_restart_session?({:shutdown, _}), do: false
  defp should_restart_session?(_reason), do: true

  @spec broadcast_session_stopped(String.t(), pid(), term()) :: :ok
  defp broadcast_session_stopped(session_id, pid, reason) do
    SessionStoppedEvent.broadcast(session_id, pid, reason)
  end

  @spec broadcast_session_restarted(String.t(), pid(), pid(), term()) :: :ok
  defp broadcast_session_restarted(session_id, old_pid, new_pid, reason) do
    Minga.Events.broadcast(
      :agent_session_restarted,
      %SessionRestartedEvent{
        session_id: session_id,
        old_pid: old_pid,
        new_pid: new_pid,
        reason: reason
      }
    )
  end

  @spec read_session_listings([{String.t(), pid()}], timeout()) :: [SessionListing.t()]
  defp read_session_listings([], _timeout), do: []

  defp read_session_listings(registrations, timeout) do
    registrations
    |> Task.async_stream(
      fn {session_id, pid} -> SessionListing.read(session_id, pid) end,
      ordered: true,
      timeout: timeout,
      max_concurrency: length(registrations),
      on_timeout: :kill_task
    )
    |> Enum.zip(registrations)
    |> Enum.map(&listing_result/1)
  end

  @spec listing_result({{:ok, SessionListing.t()} | {:exit, term()}, {String.t(), pid()}}) ::
          SessionListing.t()
  defp listing_result({{:ok, listing}, _registration}), do: listing

  defp listing_result({{:exit, :timeout}, {session_id, pid}}),
    do: SessionListing.unavailable(session_id, pid, :timeout)

  defp listing_result({{:exit, _reason}, {session_id, pid}}),
    do: SessionListing.unavailable(session_id, pid, :unreachable)

  @spec count_active_tasks([{String.t(), pid()}], timeout()) :: non_neg_integer()
  defp count_active_tasks([], _timeout), do: 0

  defp count_active_tasks(registrations, timeout) do
    registrations
    |> Task.async_stream(
      fn {_session_id, pid} -> Session.active?(pid) end,
      ordered: false,
      timeout: timeout,
      max_concurrency: length(registrations),
      on_timeout: :kill_task
    )
    |> Enum.count(fn
      {:ok, true} -> true
      _other -> false
    end)
  end

  @spec begin_drain(state(), keyword()) ::
          {{:ok, %{draining?: boolean(), mode: drain_mode()}}
           | {:error, :writer_exit_unconfirmed}, state()}
  defp begin_drain(%{drain: %{writer_failures: failures} = existing} = state, opts) do
    if MapSet.size(failures) == 0,
      do: continue_drain(state, existing, opts),
      else: {{:error, :writer_exit_unconfirmed}, state}
  end

  defp begin_drain(state, opts) do
    start_drain(state, opts)
  end

  @spec continue_drain(state(), drain_state(), keyword()) ::
          {{:ok, %{draining?: boolean(), mode: drain_mode()}}, state()}
  defp continue_drain(state, existing, opts) do
    requested_mode = if Keyword.get(opts, :now?, false), do: :now, else: :settle
    strategy = if existing.strategy == :now or requested_mode == :now, do: :now, else: :settle
    drain = add_drain_receipt(%{existing | strategy: strategy, attempt_failed?: false}, opts)
    notify_sessions_drain(state.sessions, strategy)
    send(self(), :check_drain_complete)
    {{:ok, %{draining?: true, mode: strategy}}, %{state | drain: drain}}
  end

  @spec start_drain(state(), keyword()) ::
          {{:ok, %{draining?: boolean(), mode: drain_mode()}}, state()}
  defp start_drain(state, opts) do
    strategy = if Keyword.get(opts, :now?, false), do: :now, else: :settle
    stop_fun = Keyword.get(opts, :stop_fun, fn -> System.stop(0) end)

    live_sessions =
      state.sessions
      |> Enum.filter(fn {_id, entry} ->
        discoverable_session?(state, entry) and is_pid(entry.pid) and not entry.stop_pending?
      end)

    provisional =
      for {ref, launch} <- state.runner_launches, launch.phase != :active, do: ref

    pending = MapSet.new(LaunchCustody.drain(state.custody_token))
    pending = Enum.reduce(live_sessions, pending, fn {id, _entry}, acc -> MapSet.put(acc, id) end)

    drain = %{
      strategy: strategy,
      pending: pending,
      stop_fun: stop_fun,
      stopped?: false,
      writer_failures: MapSet.new(),
      attempt_failed?: false,
      failure_receipts: MapSet.new()
    }

    state =
      Enum.reduce(
        provisional,
        %{state | drain: add_drain_receipt(drain, opts)},
        &retire_runner_launch(&2, &1)
      )

    notify_sessions_drain(Map.new(live_sessions), strategy)
    send(self(), :check_drain_complete)
    {{:ok, %{draining?: true, mode: strategy}}, state}
  end

  @spec add_drain_receipt(drain_state(), keyword()) :: drain_state()
  defp add_drain_receipt(drain, opts) do
    case Keyword.get(opts, :failure_receipt) do
      {pid, ref} = receipt when is_pid(pid) and is_reference(ref) ->
        %{drain | failure_receipts: MapSet.put(drain.failure_receipts, receipt)}

      _none ->
        drain
    end
  end

  @spec notify_sessions_drain(%{String.t() => session_entry()}, drain_mode()) :: :ok
  defp notify_sessions_drain(sessions, mode) do
    manager = self()

    Enum.each(sessions, fn {_id, %{pid: pid}} ->
      if is_pid(pid), do: send(pid, {:session_drain, mode, manager})
    end)
  end

  @spec drop_drain_pending(state(), String.t() | LaunchCustody.launch_key()) :: state()
  defp drop_drain_pending(%{drain: nil} = state, _session_id), do: state

  defp drop_drain_pending(%{drain: %{} = drain} = state, key) do
    drain = %{
      drain
      | pending: MapSet.delete(drain.pending, key),
        writer_failures: MapSet.delete(drain.writer_failures, key)
    }

    maybe_complete_drain(%{state | drain: drain})
  end

  @spec maybe_complete_drain(state()) :: state()
  defp maybe_complete_drain(
         %{drain: %{stopped?: false, attempt_failed?: false, pending: pending} = drain} = state
       ) do
    if MapSet.size(pending) == 0 do
      Minga.Log.info(:agent, "[SessionManager] Drain settled; stopping daemon")
      stop_fun = drain.stop_fun
      Task.start(fn -> finish_drain_stop(stop_fun) end)
      %{state | drain: %{drain | stopped?: true}}
    else
      state
    end
  end

  defp maybe_complete_drain(state), do: state

  @spec finish_drain_stop((-> term())) :: term()
  defp finish_drain_stop(stop_fun) do
    if Process.whereis(MingaAgent.EventLog) do
      _ = MingaAgent.EventLog.await_idle(MingaAgent.EventLog, 2_000)
    end

    stop_fun.()
  end
end
