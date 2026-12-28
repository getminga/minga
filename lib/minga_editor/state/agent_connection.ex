defmodule MingaEditor.State.AgentConnection do
  @moduledoc """
  Agent provider configuration and live editor ingest connection.

  Provider configuration, the local arrival budget and the session manager that starts local sessions are immutable after startup; the ingest process may be replaced as the editor's supervised agent integration restarts. `route_usage` holds the plan usage contributed model routes last reported.

  `tasks` is every task the editor follows (`MingaEditor.Agent.Tasks`): each session's latest state and open approval, whichever tab shows it.

  `transcript_sync` is the one transcript read the Editor has out to its active local Session (`MingaEditor.Agent.TranscriptSync`).

  `turn_requests` holds each composer send and stop the Editor has out to a Session (`MingaEditor.Agent.TurnRequest`).

  `arrival_budget_ms` is the time a local Agent tab arrival waits for its Session before it shows the tab as unavailable (`MingaEditor.Agent.Arrival`).
  """

  alias Minga.Project.Root
  alias MingaAgent.InferenceRoute.StatusChangedEvent
  alias MingaAgent.ToolApproval.MoveBinding
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.Arrival
  alias MingaEditor.Agent.MCPSessions
  alias MingaEditor.Agent.SessionFollowUp
  alias MingaEditor.Agent.SessionStart
  alias MingaEditor.Agent.TaskReceipts
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.TranscriptSync
  alias MingaEditor.Agent.TurnRequest
  alias MingaEditor.State.RouteUsage

  @default_arrival_budget_ms 250

  @typedoc "Editor-local wall time sampled with either the observed session event or `:current`."
  @type task_clock :: (term() -> integer())

  @typedoc "Monotonic millisecond clock used by editor-local guards such as the question card arrival window."
  @type monotonic_clock :: (-> integer())

  @typedoc "Queued or preparing tool move target: either a canonical path or a pinned MoveBinding."
  @type pending_move_input :: String.t() | MoveBinding.t()

  @type project_move_io :: [
          {:git_backend, module()}
          | {:preserve_darwin_metadata?, boolean()}
          | {:move_coordinator, GenServer.server()}
          | {:live_buffer_registry, atom()}
          | {:sync_dir_fn, (Path.t() -> :ok | {:error, term()})}
        ]

  @type t :: %__MODULE__{
          agent_ingest: pid() | nil,
          agent_provider_module: module() | nil,
          agent_provider_opts: keyword(),
          arrival_budget_ms: non_neg_integer(),
          arrival: Arrival.t() | nil,
          transcript_sync: TranscriptSync.t() | nil,
          peek_session: MingaEditor.Agent.SubagentPeekSession.t() | nil,
          peek_composer: MingaEditor.Agent.SubagentPeekComposer.t(),
          session_manager: GenServer.server(),
          session_starts: %{reference() => SessionStart.t()},
          session_follow_ups: %{reference() => SessionFollowUp.t()},
          turn_requests: %{reference() => TurnRequest.t()},
          route_usage: RouteUsage.t(),
          task_clock: task_clock() | nil,
          monotonic_clock: monotonic_clock() | nil,
          task_receipts: TaskReceipts.t(),
          mcp_sessions: MCPSessions.t(),
          tasks: Tasks.t(),
          project_move_io: project_move_io(),
          pending_project_moves: %{optional(String.t()) => pending_move_input()},
          pending_project_move_confirms: %{optional(String.t()) => map()},
          project_move_requests: %{optional(String.t()) => {reference(), non_neg_integer()}},
          in_flight_project_moves: %{
            optional(String.t()) =>
              {reference(), pid(), reference(), WorkingFolder.t(), String.t(), boolean(),
               :executing | {:crash_reconciling, term()}}
          },
          preparing_project_moves: %{
            optional(String.t()) => {reference(), pid(), pending_move_input(), :prompt | :tool}
          },
          concurrent_tool_prepare_refs: %{optional(String.t()) => reference()},
          restart_pending_project_moves: %{
            optional(String.t()) =>
              {:retired_executing, reference(), WorkingFolder.t(), String.t(), boolean()}
              | {:interrupted_prepare, reference(), pending_move_input()}
          },
          scratch_transfer_watches: %{
            optional(reference()) =>
              {String.t(), reference() | nil, WorkingFolder.t() | nil, String.t(),
               :pending | {:resolved, term(), boolean()}}
          },
          project_move_attempt_seqs: %{optional(reference()) => pos_integer()},
          next_project_move_seq: pos_integer(),
          confirmed_folder_seqs: %{optional(String.t()) => pos_integer()},
          restart_reconcile_seqs: %{optional(String.t()) => pos_integer()},
          conversation_event_generations: %{
            optional(String.t()) => {non_neg_integer(), non_neg_integer()}
          },
          unattached_restart_pids: %{optional(String.t()) => [pid()]},
          restart_reconcile_retries: %{optional(String.t()) => non_neg_integer()},
          restart_reconcile_tokens: %{optional(String.t()) => reference()},
          pending_folder_resyncs: %{
            optional(String.t()) =>
              {:retired_executing, reference(), String.t(), boolean()}
              | {:awaiting_folder, reference(), String.t(),
                 {:ok, boolean(), boolean()} | {:committed_with_error, term()}}
              | {:timeout_pending, reference(), String.t(), boolean()}
              | :folder_only
          },
          early_exit_scratch_checks: %{
            optional(String.t()) => {reference(), String.t(), :unmoved | :unconfirmed}
          },
          retained_early_exit_scratch_checks: %{
            optional(String.t()) => [{reference(), String.t(), :unmoved | :unconfirmed}]
          },
          retained_timeout_resyncs: %{
            optional(String.t()) => [{reference(), String.t(), boolean()}]
          },
          unconfirmed_folder_sessions: MapSet.t(String.t()),
          scratch_transferred_sessions: %{optional(String.t()) => :active | :cleanup_pending}
        }

  defstruct agent_ingest: nil,
            agent_provider_module: nil,
            agent_provider_opts: [],
            arrival_budget_ms: @default_arrival_budget_ms,
            arrival: nil,
            transcript_sync: nil,
            peek_session: nil,
            peek_composer: %MingaEditor.Agent.SubagentPeekComposer{},
            session_manager: MingaAgent.SessionManager,
            session_starts: %{},
            session_follow_ups: %{},
            turn_requests: %{},
            route_usage: %RouteUsage{},
            task_clock: nil,
            monotonic_clock: nil,
            task_receipts: %TaskReceipts{},
            mcp_sessions: %MCPSessions{},
            tasks: %Tasks{},
            project_move_io: [],
            pending_project_moves: %{},
            pending_project_move_confirms: %{},
            project_move_requests: %{},
            in_flight_project_moves: %{},
            preparing_project_moves: %{},
            concurrent_tool_prepare_refs: %{},
            restart_pending_project_moves: %{},
            scratch_transfer_watches: %{},
            project_move_attempt_seqs: %{},
            next_project_move_seq: 1,
            confirmed_folder_seqs: %{},
            restart_reconcile_seqs: %{},
            conversation_event_generations: %{},
            unattached_restart_pids: %{},
            restart_reconcile_retries: %{},
            restart_reconcile_tokens: %{},
            pending_folder_resyncs: %{},
            early_exit_scratch_checks: %{},
            retained_early_exit_scratch_checks: %{},
            retained_timeout_resyncs: %{},
            unconfirmed_folder_sessions: MapSet.new(),
            scratch_transferred_sessions: %{}

  @spec put_task_receipts(t(), TaskReceipts.t()) :: t()
  def put_task_receipts(%__MODULE__{} = connection, %TaskReceipts{} = receipts),
    do: %{connection | task_receipts: receipts}

  @doc "Installs updated MCP session registry and receipt state."
  @spec put_mcp_sessions(t(), MCPSessions.t()) :: t()
  def put_mcp_sessions(%__MODULE__{} = connection, %MCPSessions{} = mcp_sessions),
    do: %{connection | mcp_sessions: mcp_sessions}

  @doc "The production local arrival budget in milliseconds."
  @spec default_arrival_budget_ms() :: non_neg_integer()
  def default_arrival_budget_ms, do: @default_arrival_budget_ms

  @doc "Creates agent connection state from startup provider, arrival, and timing configuration."
  @spec new(
          module() | nil,
          keyword(),
          non_neg_integer(),
          GenServer.server(),
          task_clock() | nil,
          monotonic_clock() | nil
        ) ::
          t()
  def new(
        provider_module \\ nil,
        provider_opts \\ [],
        arrival_budget_ms \\ @default_arrival_budget_ms,
        session_manager \\ MingaAgent.SessionManager,
        task_clock \\ nil,
        monotonic_clock \\ nil
      )
      when is_list(provider_opts) and is_integer(arrival_budget_ms) and arrival_budget_ms >= 0 and
             (is_nil(task_clock) or is_function(task_clock, 1)) and
             (is_nil(monotonic_clock) or is_function(monotonic_clock, 0)) do
    %__MODULE__{
      agent_provider_module: provider_module,
      agent_provider_opts: provider_opts,
      arrival_budget_ms: arrival_budget_ms,
      session_manager: session_manager,
      task_clock: task_clock,
      monotonic_clock: monotonic_clock
    }
  end

  @doc "Selects the repository, metadata, and claim owners for this editor's project moves."
  @spec with_project_move_io(t(), project_move_io()) :: t()
  def with_project_move_io(%__MODULE__{} = connection, opts) when is_list(opts),
    do: %{connection | project_move_io: opts}

  @doc "Records the supervised stream-ingest process serving this editor."
  @spec connect_ingest(t(), pid() | nil) :: t()
  def connect_ingest(%__MODULE__{} = connection, ingest)
      when is_pid(ingest) or is_nil(ingest),
      do: %{connection | agent_ingest: ingest}

  @doc "Keeps the active tab's outstanding local Session request in the owning Editor."
  @spec install_arrival(t(), Arrival.t() | nil) :: t()
  def install_arrival(%__MODULE__{} = connection, arrival), do: %{connection | arrival: arrival}

  @doc "Keeps the Editor's one outstanding transcript read, or clears it."
  @spec install_transcript_sync(t(), TranscriptSync.t() | nil) :: t()
  def install_transcript_sync(%__MODULE__{} = connection, sync),
    do: %{connection | transcript_sync: sync}

  @doc "Installs the reader for the separate child Session."
  @spec install_peek_session(t(), MingaEditor.Agent.SubagentPeekSession.t() | nil) :: t()
  def install_peek_session(%__MODULE__{} = connection, peek),
    do: %{connection | peek_session: peek}

  @doc "Installs child drafts separately from the parent Agent UI."
  @spec install_peek_composer(t(), MingaEditor.Agent.SubagentPeekComposer.t()) :: t()
  def install_peek_composer(%__MODULE__{} = connection, composer),
    do: %{connection | peek_composer: composer}

  @doc "Keeps a local Session start request the Editor sent and has not finished."
  @spec track_session_start(t(), SessionStart.t()) :: t()
  def track_session_start(%__MODULE__{} = connection, %SessionStart{token: token} = start),
    do: %{connection | session_starts: Map.put(connection.session_starts, token, start)}

  @doc "Forgets a finished local Session start request."
  @spec finish_session_start(t(), reference()) :: t()
  def finish_session_start(%__MODULE__{} = connection, token) when is_reference(token),
    do: %{connection | session_starts: Map.delete(connection.session_starts, token)}

  @doc "Keeps a follow-up request the Editor sent to a newly started Session and has not settled."
  @spec track_session_follow_up(t(), SessionFollowUp.t()) :: t()
  def track_session_follow_up(
        %__MODULE__{} = connection,
        %SessionFollowUp{token: token} = follow_up
      ),
      do: %{
        connection
        | session_follow_ups: Map.put(connection.session_follow_ups, token, follow_up)
      }

  @doc "Forgets a settled follow-up request."
  @spec finish_session_follow_up(t(), reference()) :: t()
  def finish_session_follow_up(%__MODULE__{} = connection, token) when is_reference(token),
    do: %{connection | session_follow_ups: Map.delete(connection.session_follow_ups, token)}

  @doc "Keeps a composer send or a stop the Editor sent to a Session and has not seen answered."
  @spec track_turn_request(t(), TurnRequest.t()) :: t()
  def track_turn_request(%__MODULE__{} = connection, %TurnRequest{token: token} = request),
    do: %{connection | turn_requests: Map.put(connection.turn_requests, token, request)}

  @doc "Forgets an answered send or stop."
  @spec finish_turn_request(t(), reference()) :: t()
  def finish_turn_request(%__MODULE__{} = connection, token) when is_reference(token),
    do: %{connection | turn_requests: Map.delete(connection.turn_requests, token)}

  @doc "Records a contributed route's reported status for the modeline."
  @spec record_route_status(t(), StatusChangedEvent.t()) :: t()
  def record_route_status(%__MODULE__{} = connection, %StatusChangedEvent{} = event),
    do: %{connection | route_usage: RouteUsage.record(connection.route_usage, event)}

  @doc "Applies one session event to the task it belongs to, at wall-clock time `now`."
  @spec observe_task_event(t(), pid(), term(), integer()) :: t()
  def observe_task_event(%__MODULE__{} = connection, session, event, now) when is_pid(session),
    do: %{connection | tasks: Tasks.observe(connection.tasks, session, event, now)}

  @doc "Stores pre-validated `file:line` output references on a task still bound to `session` and `task_id`."
  @spec put_task_output_refs(t(), pid(), String.t() | nil, Tasks.Entry.output_refs()) :: t()
  def put_task_output_refs(%__MODULE__{} = connection, session, task_id, refs)
      when is_pid(session),
      do: %{connection | tasks: Tasks.put_output_refs(connection.tasks, session, task_id, refs)}

  @doc "Starts following a session as a task. Options as `MingaEditor.Agent.Tasks.follow/4`."
  @spec follow_task(t(), pid(), integer(), keyword()) :: t()
  def follow_task(%__MODULE__{} = connection, session, now, opts \\ []) when is_pid(session),
    do: %{connection | tasks: Tasks.follow(connection.tasks, session, now, opts)}

  @doc "Shows a task the drawer started before its session binds; returns the row's sequence number too."
  @spec start_task(t(), reference(), String.t(), integer()) :: {t(), non_neg_integer()}
  def start_task(%__MODULE__{} = connection, id, title, now) do
    {tasks, seq} = Tasks.start(connection.tasks, id, title, now)
    {%{connection | tasks: tasks}, seq}
  end

  @doc "Turns a starting task into the task of the session that bound for it."
  @spec bind_task(t(), reference(), pid(), integer()) :: t()
  def bind_task(%__MODULE__{} = connection, id, session, now),
    do: %{connection | tasks: Tasks.bind(connection.tasks, id, session, now)}

  @doc "Shows that a starting task's session could not start."
  @spec fail_task_start(t(), reference(), String.t()) :: t()
  def fail_task_start(%__MODULE__{} = connection, id, message),
    do: %{connection | tasks: Tasks.start_failed(connection.tasks, id, message)}

  @doc "Carries a task over to the session that replaced its crashed one."
  @spec replace_task_session(t(), pid(), pid(), integer()) :: t()
  def replace_task_session(%__MODULE__{} = connection, old, new, now),
    do: %{connection | tasks: Tasks.replace(connection.tasks, old, new, now)}

  @doc "Stops following every task on a node that disconnected."
  @spec forget_node_tasks(t(), node()) :: t()
  def forget_node_tasks(%__MODULE__{} = connection, node),
    do: %{connection | tasks: Tasks.forget_node(connection.tasks, node)}

  @doc "Stops following a session that ended."
  @spec forget_task(t(), pid()) :: t()
  def forget_task(%__MODULE__{} = connection, session),
    do: %{connection | tasks: Tasks.forget(connection.tasks, session)}

  @doc "Clears a task's approval once its session accepted an answer or said none is pending."
  @spec resolve_task_approval(t(), pid(), MingaAgent.ToolApproval.Target.t()) :: t()
  def resolve_task_approval(%__MODULE__{} = connection, session, target),
    do: %{connection | tasks: Tasks.resolve_approval(connection.tasks, session, target)}

  @doc "Records the \"needs you\" alert just posted for a task."
  @spec post_task_alert(t(), pid(), <<_::128>>) :: t()
  def post_task_alert(%__MODULE__{} = connection, session, id),
    do: %{connection | tasks: Tasks.post_alert(connection.tasks, session, id)}

  @doc "Records that a task's posted alert was withdrawn."
  @spec withdraw_task_alert(t(), pid()) :: t()
  def withdraw_task_alert(%__MODULE__{} = connection, session),
    do: %{connection | tasks: Tasks.withdraw_alert(connection.tasks, session)}

  @doc "Queues a tool-requested project move for `session_id`."
  @spec put_pending_project_move(t(), String.t(), pending_move_input()) :: t()
  def put_pending_project_move(%__MODULE__{} = connection, session_id, target)
      when is_binary(session_id) and (is_binary(target) or is_struct(target, MoveBinding)) do
    %{
      connection
      | pending_project_moves: Map.put(connection.pending_project_moves, session_id, target)
    }
  end

  @doc "Starts a new move request identity for `session_id`, clearing any superseded pending move, preparation, restart recovery, or confirmation."
  @spec begin_project_move(t(), String.t(), reference()) :: t()
  def begin_project_move(%__MODULE__{} = connection, session_id, ref)
      when is_binary(session_id) and is_reference(ref) do
    prev_ref = active_request_ref(connection.project_move_requests, session_id)
    {seq, connection} = take_attempt_seq(connection)

    %{
      connection
      | project_move_requests: Map.put(connection.project_move_requests, session_id, {ref, 0}),
        project_move_attempt_seqs: Map.put(connection.project_move_attempt_seqs, ref, seq),
        pending_project_moves: Map.delete(connection.pending_project_moves, session_id),
        pending_project_move_confirms:
          Map.delete(connection.pending_project_move_confirms, session_id),
        preparing_project_moves: Map.delete(connection.preparing_project_moves, session_id),
        concurrent_tool_prepare_refs:
          Map.delete(connection.concurrent_tool_prepare_refs, session_id),
        restart_pending_project_moves:
          Map.delete(connection.restart_pending_project_moves, session_id),
        scratch_transferred_sessions:
          Map.replace(connection.scratch_transferred_sessions, session_id, :active)
    }
    |> prune_attempt_seq_if_unused(prev_ref)
  end

  @doc "Returns true when `ref` is still the current move request identity for `session_id`."
  @spec current_project_move?(t(), String.t(), reference()) :: boolean()
  def current_project_move?(%__MODULE__{project_move_requests: requests}, session_id, ref)
      when is_binary(session_id) and is_reference(ref) do
    match?({^ref, _retries}, Map.get(requests, session_id))
  end

  @doc "Returns `{ref, settle_epoch, connection}` for the active move request of `session_id`, allocating one if missing."
  @spec ensure_project_move_attempt(t(), String.t()) :: {reference(), non_neg_integer(), t()}
  def ensure_project_move_attempt(
        %__MODULE__{project_move_requests: requests} = connection,
        session_id
      )
      when is_binary(session_id) do
    case Map.get(requests, session_id) do
      {ref, epoch} when is_reference(ref) ->
        {ref, epoch, connection}

      nil ->
        ref = make_ref()
        {seq, connection} = take_attempt_seq(connection)

        {ref, 0,
         %{
           connection
           | project_move_requests: Map.put(requests, session_id, {ref, 0}),
             project_move_attempt_seqs: Map.put(connection.project_move_attempt_seqs, ref, seq)
         }}
    end
  end

  @doc "Advances the settle epoch on an active move request when `session_id` settles."
  @spec note_project_move_settled(t(), String.t()) :: t()
  def note_project_move_settled(
        %__MODULE__{project_move_requests: requests} = connection,
        session_id
      )
      when is_binary(session_id) do
    case Map.get(requests, session_id) do
      {ref, epoch} when is_reference(ref) ->
        %{connection | project_move_requests: Map.put(requests, session_id, {ref, epoch + 1})}

      nil ->
        connection
    end
  end

  @doc "Returns `{true, current_epoch}` if a settle event occurred after `attempt_epoch` for the active `ref`."
  @spec project_move_settled_since?(t(), String.t(), reference() | nil, non_neg_integer()) ::
          {true, non_neg_integer()} | false
  def project_move_settled_since?(
        %__MODULE__{project_move_requests: requests},
        session_id,
        ref,
        attempt_epoch
      )
      when is_binary(session_id) and is_reference(ref) and is_integer(attempt_epoch) do
    case Map.get(requests, session_id) do
      {^ref, current_epoch} when current_epoch > attempt_epoch -> {true, current_epoch}
      _other -> false
    end
  end

  def project_move_settled_since?(%__MODULE__{}, _session_id, _ref, _attempt_epoch), do: false

  @doc "Records an active move-preparation task for `session_id`."
  @spec start_preparing_project_move(
          t(),
          String.t(),
          reference(),
          pid(),
          pending_move_input(),
          :prompt | :tool
        ) :: t()
  def start_preparing_project_move(
        %__MODULE__{} = connection,
        session_id,
        ref,
        session_pid,
        input,
        origin
      )
      when is_binary(session_id) and is_reference(ref) and is_pid(session_pid) and
             (is_binary(input) or is_struct(input, MoveBinding)) and origin in [:prompt, :tool] do
    %{
      connection
      | preparing_project_moves:
          Map.put(
            connection.preparing_project_moves,
            session_id,
            {ref, session_pid, input, origin}
          )
    }
  end

  @doc "Clears the active preparation entry for `session_id` if `{ref, session_pid}` matches."
  @spec clear_preparing_project_move(t(), String.t(), reference() | nil, pid() | nil) :: t()
  def clear_preparing_project_move(%__MODULE__{} = connection, session_id, ref, session_pid)
      when is_binary(session_id) and is_reference(ref) and is_pid(session_pid) do
    case Map.get(connection.preparing_project_moves, session_id) do
      {^ref, ^session_pid, _input, _origin} ->
        %{
          connection
          | preparing_project_moves: Map.delete(connection.preparing_project_moves, session_id)
        }

      _other ->
        connection
    end
  end

  def clear_preparing_project_move(%__MODULE__{} = connection, _session_id, _ref, _session_pid),
    do: connection

  @doc "Records the latest concurrent tool-prepare request ref for `session_id` without replacing the in-flight request identity, clearing any superseded queued move or confirmation."
  @spec start_concurrent_tool_prepare(t(), String.t(), reference()) :: t()
  def start_concurrent_tool_prepare(%__MODULE__{} = connection, session_id, ref)
      when is_binary(session_id) and is_reference(ref) do
    %{
      connection
      | concurrent_tool_prepare_refs:
          Map.put(connection.concurrent_tool_prepare_refs, session_id, ref),
        pending_project_moves: Map.delete(connection.pending_project_moves, session_id),
        pending_project_move_confirms:
          Map.delete(connection.pending_project_move_confirms, session_id)
    }
  end

  @doc "Returns true when `ref` is still the latest concurrent tool-prepare request for `session_id`."
  @spec current_concurrent_tool_prepare?(t(), String.t(), reference() | nil) :: boolean()
  def current_concurrent_tool_prepare?(
        %__MODULE__{concurrent_tool_prepare_refs: refs},
        session_id,
        ref
      )
      when is_binary(session_id) and is_reference(ref) do
    Map.get(refs, session_id) == ref
  end

  def current_concurrent_tool_prepare?(_connection, _session_id, _ref), do: false

  @doc "Clears the latest concurrent tool-prepare request ref for `session_id` when it matches `ref`."
  @spec clear_concurrent_tool_prepare(t(), String.t(), reference() | nil) :: t()
  def clear_concurrent_tool_prepare(%__MODULE__{} = connection, session_id, ref)
      when is_binary(session_id) and is_reference(ref) do
    case Map.get(connection.concurrent_tool_prepare_refs, session_id) do
      ^ref ->
        %{
          connection
          | concurrent_tool_prepare_refs:
              Map.delete(connection.concurrent_tool_prepare_refs, session_id)
        }

      _other ->
        connection
    end
  end

  def clear_concurrent_tool_prepare(%__MODULE__{} = connection, _session_id, _ref), do: connection

  @doc "Records the single in-flight move execution and worker monitor for `session_id`."
  @spec start_in_flight_project_move(
          t(),
          String.t(),
          {reference(), pid(), reference()},
          {WorkingFolder.t(), String.t(), boolean()},
          :executing | {:crash_reconciling, term()}
        ) :: t()
  def start_in_flight_project_move(
        %__MODULE__{} = connection,
        session_id,
        {ref, session_pid, monitor_ref},
        {source, target_path, move_files?},
        phase \\ :executing
      )
      when is_binary(session_id) and is_reference(ref) and is_pid(session_pid) and
             is_reference(monitor_ref) and is_binary(target_path) and is_boolean(move_files?) do
    {connection, attempt_seqs} = assign_in_flight_seq(connection, ref, phase)

    %{
      connection
      | in_flight_project_moves:
          Map.put(
            connection.in_flight_project_moves,
            session_id,
            {ref, session_pid, monitor_ref, source, target_path, move_files?, phase}
          ),
        project_move_attempt_seqs: attempt_seqs
    }
  end

  @spec assign_in_flight_seq(t(), reference(), term()) :: {t(), map()}
  defp assign_in_flight_seq(connection, ref, :executing) do
    {seq, next_conn} = take_attempt_seq(connection)
    {next_conn, Map.put(next_conn.project_move_attempt_seqs, ref, seq)}
  end

  defp assign_in_flight_seq(connection, ref, _phase) do
    ensure_ref_attempt_seq(connection, ref)
  end

  @doc "Returns true when `session_id` has a move execution worker currently running."
  @spec in_flight_project_move?(t(), String.t()) :: boolean()
  def in_flight_project_move?(%__MODULE__{in_flight_project_moves: in_flight}, session_id)
      when is_binary(session_id),
      do: Map.has_key?(in_flight, session_id)

  @doc "Returns the active worker monitor ref for `session_id`, if any."
  @spec in_flight_project_move_monitor(t(), String.t()) :: reference() | nil
  def in_flight_project_move_monitor(
        %__MODULE__{in_flight_project_moves: in_flight},
        session_id
      )
      when is_binary(session_id) do
    case Map.get(in_flight, session_id) do
      {_ref, _session_pid, monitor_ref, _source, _target_path, _move_files?, _phase} ->
        monitor_ref

      nil ->
        nil
    end
  end

  @doc "Returns true when `{ref, session_pid}` matches the active in-flight execution for `session_id`."
  @spec in_flight_project_move_matches?(t(), String.t(), reference() | nil, pid() | nil) ::
          boolean()
  def in_flight_project_move_matches?(
        %__MODULE__{in_flight_project_moves: in_flight},
        session_id,
        ref,
        session_pid
      )
      when is_binary(session_id) and is_reference(ref) and is_pid(session_pid) do
    match?(
      {^ref, ^session_pid, _mon, _src, _target, _move_files?, _phase},
      Map.get(in_flight, session_id)
    )
  end

  def in_flight_project_move_matches?(_connection, _session_id, _ref, _session_pid), do: false

  @doc "Clears the in-flight execution entry when `{ref, session_pid}` finishes, returning its monitor ref."
  @spec clear_in_flight_project_move(t(), String.t(), reference() | nil, pid() | nil) ::
          {reference() | nil, t()}
  def clear_in_flight_project_move(%__MODULE__{} = connection, session_id, ref, session_pid)
      when is_binary(session_id) and is_reference(ref) and is_pid(session_pid) do
    case Map.get(connection.in_flight_project_moves, session_id) do
      {^ref, ^session_pid, monitor_ref, _source, _target_path, _move_files?, _phase} ->
        {monitor_ref,
         %{
           connection
           | in_flight_project_moves: Map.delete(connection.in_flight_project_moves, session_id)
         }}

      _other ->
        {nil, connection}
    end
  end

  def clear_in_flight_project_move(%__MODULE__{} = connection, _session_id, _ref, _session_pid),
    do: {nil, connection}

  @doc "Finds and removes the in-flight execution entry matching `monitor_ref`."
  @spec pop_in_flight_project_move_by_monitor(t(), reference()) ::
          {:ok,
           {String.t(), reference(), pid(), WorkingFolder.t(), String.t(), boolean(),
            :executing | {:crash_reconciling, term()}}, t()}
          | :error
  def pop_in_flight_project_move_by_monitor(
        %__MODULE__{in_flight_project_moves: in_flight} = connection,
        monitor_ref
      )
      when is_reference(monitor_ref) do
    case Enum.find(in_flight, fn {_id, {_ref, _session, mon, _src, _target, _mf, _phase}} ->
           mon == monitor_ref
         end) do
      {session_id, {ref, session_pid, ^monitor_ref, source, target_path, move_files?, phase}} ->
        next = %{connection | in_flight_project_moves: Map.delete(in_flight, session_id)}
        {:ok, {session_id, ref, session_pid, source, target_path, move_files?, phase}, next}

      nil ->
        :error
    end
  end

  @doc "Pops any pending restart recovery entry for `session_id`."
  @spec pop_restart_pending_project_move(t(), String.t()) ::
          {{:retired_executing, reference(), WorkingFolder.t(), String.t(), boolean()}
           | {:interrupted_prepare, reference(), pending_move_input()}
           | nil, t()}
  def pop_restart_pending_project_move(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    {entry, remaining} = Map.pop(connection.restart_pending_project_moves, session_id)
    {entry, %{connection | restart_pending_project_moves: remaining}}
  end

  @doc "Returns true when `session_id` has a pending restart recovery entry."
  @spec has_restart_pending_project_move?(t(), String.t()) :: boolean()
  def has_restart_pending_project_move?(%__MODULE__{} = connection, session_id)
      when is_binary(session_id),
      do: Map.has_key?(connection.restart_pending_project_moves, session_id)

  @doc "Returns true when `session_id` has a pending restart recovery entry belonging to `ref`."
  @spec restart_pending_for_request?(t(), String.t(), reference()) :: boolean()
  def restart_pending_for_request?(%__MODULE__{} = connection, session_id, ref)
      when is_binary(session_id) and is_reference(ref) do
    case Map.get(connection.restart_pending_project_moves, session_id) do
      {:retired_executing, ^ref, _source, _target, _move_files?} -> true
      {:interrupted_prepare, ^ref, _target} -> true
      _other -> false
    end
  end

  @doc "Sets the remaining restart-reconcile retry budget for `session_id`."
  @spec put_restart_reconcile_retries(t(), String.t(), non_neg_integer()) :: t()
  def put_restart_reconcile_retries(%__MODULE__{} = connection, session_id, retries)
      when is_binary(session_id) and is_integer(retries) and retries >= 0 do
    %{
      connection
      | restart_reconcile_retries:
          Map.put(connection.restart_reconcile_retries, session_id, retries)
    }
  end

  @doc "Consumes one restart-reconcile retry for `session_id` when remaining retries are positive."
  @spec consume_restart_reconcile_retry(t(), String.t()) :: {:retry | :exhausted, t()}
  def consume_restart_reconcile_retry(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    case Map.get(connection.restart_reconcile_retries, session_id, 0) do
      n when is_integer(n) and n > 0 ->
        {:retry,
         %{
           connection
           | restart_reconcile_retries:
               Map.put(connection.restart_reconcile_retries, session_id, n - 1)
         }}

      _other ->
        {:exhausted, clear_restart_reconcile_retries(connection, session_id)}
    end
  end

  @doc "Clears any restart-reconcile retry budget tracked for `session_id`."
  @spec clear_restart_reconcile_retries(t(), String.t()) :: t()
  def clear_restart_reconcile_retries(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    %{
      connection
      | restart_reconcile_retries: Map.delete(connection.restart_reconcile_retries, session_id)
    }
  end

  @doc "Records the active restart-reconcile token for `session_id`."
  @spec put_restart_reconcile_token(t(), String.t(), reference()) :: t()
  def put_restart_reconcile_token(%__MODULE__{} = connection, session_id, token)
      when is_binary(session_id) and is_reference(token) do
    {seq, connection} = take_attempt_seq(connection)

    %{
      connection
      | restart_reconcile_tokens: Map.put(connection.restart_reconcile_tokens, session_id, token),
        restart_reconcile_seqs: Map.put(connection.restart_reconcile_seqs, session_id, seq)
    }
  end

  @doc "Verifies `token` matches the active restart-reconcile token for `session_id` and atomically consumes both token and captured sequence."
  @spec consume_restart_reconcile(t(), String.t(), reference()) ::
          {:ok, pos_integer(), t()} | :error
  def consume_restart_reconcile(%__MODULE__{} = connection, session_id, token)
      when is_binary(session_id) and is_reference(token) do
    case Map.get(connection.restart_reconcile_tokens, session_id) do
      ^token ->
        %{
          connection
          | restart_reconcile_tokens: Map.delete(connection.restart_reconcile_tokens, session_id)
        }
        |> pop_restart_reconcile_seq(session_id)
        |> wrap_consumed_seq()

      _other ->
        :error
    end
  end

  @spec wrap_consumed_seq({pos_integer(), t()}) :: {:ok, pos_integer(), t()}
  defp wrap_consumed_seq({seq, next_conn}), do: {:ok, seq, next_conn}

  @spec pop_restart_reconcile_seq(t(), String.t()) :: {pos_integer(), t()}
  defp pop_restart_reconcile_seq(%__MODULE__{} = connection, session_id) do
    case Map.pop(connection.restart_reconcile_seqs, session_id) do
      {seq, remaining} when is_integer(seq) ->
        {seq, %{connection | restart_reconcile_seqs: remaining}}

      {nil, remaining} ->
        take_attempt_seq(%{connection | restart_reconcile_seqs: remaining})
    end
  end

  @doc "Returns true when `session_id` has an active restart-reconcile task in flight."
  @spec has_restart_reconcile_in_flight?(t(), String.t()) :: boolean()
  def has_restart_reconcile_in_flight?(%__MODULE__{} = connection, session_id)
      when is_binary(session_id),
      do: Map.has_key?(connection.restart_reconcile_tokens, session_id)

  @doc "Clears any active restart-reconcile token for `session_id`."
  @spec clear_restart_reconcile_token(t(), String.t()) :: t()
  def clear_restart_reconcile_token(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    %{
      connection
      | restart_reconcile_tokens: Map.delete(connection.restart_reconcile_tokens, session_id),
        restart_reconcile_seqs: Map.delete(connection.restart_reconcile_seqs, session_id)
    }
  end

  @doc "Records a pending folder resync entry for `session_id` when restart folder lookup failed."
  @spec put_pending_folder_resync(
          t(),
          String.t(),
          {:retired_executing, reference(), String.t(), boolean()}
          | {:awaiting_folder, reference(), String.t(),
             {:ok, boolean(), boolean()} | {:committed_with_error, term()}}
          | {:timeout_pending, reference(), String.t(), boolean()}
          | :folder_only
        ) :: t()
  def put_pending_folder_resync(%__MODULE__{} = connection, session_id, entry)
      when is_binary(session_id) do
    %{
      connection
      | pending_folder_resyncs: Map.put(connection.pending_folder_resyncs, session_id, entry)
    }
  end

  @doc "Pops any pending folder resync entry recorded for `session_id`."
  @spec pop_pending_folder_resync(t(), String.t()) ::
          {{:retired_executing, reference(), String.t(), boolean()}
           | {:awaiting_folder, reference(), String.t(),
              {:ok, boolean(), boolean()} | {:committed_with_error, term()}}
           | {:timeout_pending, reference(), String.t(), boolean()}
           | :folder_only
           | nil, t()}
  def pop_pending_folder_resync(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    {entry, remaining} = Map.pop(connection.pending_folder_resyncs, session_id)
    {entry, %{connection | pending_folder_resyncs: remaining}}
  end

  @doc "Returns true when `session_id` has a pending folder resync entry."
  @spec has_pending_folder_resync?(t(), String.t()) :: boolean()
  def has_pending_folder_resync?(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    Map.has_key?(connection.pending_folder_resyncs, session_id) or
      Map.get(connection.retained_timeout_resyncs, session_id, []) != []
  end

  @doc "Retains a displaced timeout folder resync entry for `session_id` without dropping its request correlation."
  @spec retain_timeout_resync(t(), String.t(), {reference(), String.t(), boolean()}) :: t()
  def retain_timeout_resync(
        %__MODULE__{} = connection,
        session_id,
        {ref, target_path, mf?} = entry
      )
      when is_binary(session_id) and is_reference(ref) and is_binary(target_path) and
             is_boolean(mf?) do
    existing = Map.get(connection.retained_timeout_resyncs, session_id, [])

    if Enum.any?(existing, &match?({^ref, _, _}, &1)) do
      connection
    else
      %{
        connection
        | retained_timeout_resyncs:
            Map.put(connection.retained_timeout_resyncs, session_id, [entry | existing])
      }
    end
  end

  @doc "Pops all retained timeout folder resync entries for `session_id`."
  @spec pop_retained_timeout_resyncs(t(), String.t()) ::
          {[{reference(), String.t(), boolean()}], t()}
  def pop_retained_timeout_resyncs(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    {entries, remaining} = Map.pop(connection.retained_timeout_resyncs, session_id, [])
    {Enum.reverse(entries), %{connection | retained_timeout_resyncs: remaining}}
  end

  @doc "Pops retained timeout resyncs matching `committed_path` for another request."
  @spec pop_stale_retained_timeout_resyncs(
          t(),
          String.t(),
          reference() | nil,
          String.t() | nil
        ) :: {[{reference(), String.t(), boolean()}], t()}
  def pop_stale_retained_timeout_resyncs(
        %__MODULE__{} = connection,
        session_id,
        committed_ref,
        committed_path
      )
      when is_binary(session_id) and is_binary(committed_path) do
    {matched, updated} =
      pop_matching_retained(
        connection.retained_timeout_resyncs,
        session_id,
        committed_ref,
        committed_path
      )

    {matched, %{connection | retained_timeout_resyncs: updated}}
  end

  def pop_stale_retained_timeout_resyncs(
        %__MODULE__{} = connection,
        _session_id,
        _committed_ref,
        _committed_path
      ),
      do: {[], connection}

  @doc "Clears any pending folder resync entry tracked for `session_id`."
  @spec clear_pending_folder_resync(t(), String.t()) :: t()
  def clear_pending_folder_resync(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    %{
      connection
      | pending_folder_resyncs: Map.delete(connection.pending_folder_resyncs, session_id)
    }
  end

  @doc "Converts a matching `:retired_executing`, `:timeout_pending`, or `:awaiting_folder` entry for `ref` once its outcome is known."
  @spec downgrade_pending_folder_resync(t(), String.t(), reference()) :: t()
  def downgrade_pending_folder_resync(%__MODULE__{} = connection, session_id, ref)
      when is_binary(session_id) and is_reference(ref) do
    case Map.get(connection.pending_folder_resyncs, session_id) do
      {:retired_executing, ^ref, _target_path, _move_files?} ->
        %{
          connection
          | pending_folder_resyncs:
              Map.put(connection.pending_folder_resyncs, session_id, :folder_only)
        }

      {:timeout_pending, ^ref, _target_path, _move_files?} ->
        %{
          connection
          | pending_folder_resyncs: Map.delete(connection.pending_folder_resyncs, session_id)
        }

      {:awaiting_folder, ^ref, _canonical, _outcome} ->
        %{
          connection
          | pending_folder_resyncs: Map.delete(connection.pending_folder_resyncs, session_id)
        }

      _other ->
        connection
    end
  end

  @doc "Registers a pending scratch-transfer watch for `ref` and `session_id`."
  @spec put_scratch_transfer_watch(
          t(),
          reference(),
          String.t(),
          reference(),
          WorkingFolder.t() | nil,
          String.t()
        ) :: t()
  def put_scratch_transfer_watch(
        %__MODULE__{} = connection,
        ref,
        session_id,
        monitor_ref,
        source,
        target_path
      )
      when is_reference(ref) and is_binary(session_id) and is_reference(monitor_ref) and
             is_binary(target_path) do
    put_pending_watch(connection, ref, session_id, monitor_ref, source, target_path)
  end

  @doc "Fetches a scratch-transfer watch entry by `ref`."
  @spec fetch_scratch_transfer_watch(t(), reference()) ::
          {:ok,
           {String.t(), reference() | nil, WorkingFolder.t() | nil, String.t(),
            :pending | {:resolved, term(), boolean()}}}
          | :error
  def fetch_scratch_transfer_watch(%__MODULE__{} = connection, ref) when is_reference(ref),
    do: Map.fetch(connection.scratch_transfer_watches, ref)

  @doc "Pops a scratch-transfer watch entry by `ref`."
  @spec pop_scratch_transfer_watch(t(), reference()) ::
          {{String.t(), reference() | nil, WorkingFolder.t() | nil, String.t(),
            :pending | {:resolved, term(), boolean()}}
           | nil, t()}
  def pop_scratch_transfer_watch(%__MODULE__{} = connection, ref) when is_reference(ref) do
    {entry, remaining} = Map.pop(connection.scratch_transfer_watches, ref)
    {entry, %{connection | scratch_transfer_watches: remaining}}
  end

  @doc "Retires all chat-only watches (`source == nil`) for `session_id` matching `committed_path`, returning their worker monitor refs."
  @spec retire_confirmed_chat_only_watches(t(), String.t(), String.t()) :: {[reference()], t()}
  def retire_confirmed_chat_only_watches(%__MODULE__{} = connection, session_id, committed_path)
      when is_binary(session_id) and is_binary(committed_path) do
    {retired, remaining} =
      Enum.split_with(connection.scratch_transfer_watches, fn
        {_ref, {^session_id, _mon, nil, target_path, _status}} ->
          same_canonical_target?(committed_path, target_path)

        _other ->
          false
      end)

    retired_refs = Enum.map(retired, &elem(&1, 0))

    monitor_refs =
      Enum.flat_map(retired, fn
        {_ref, {_id, mon, _src, _target, _status}} when is_reference(mon) -> [mon]
        _other -> []
      end)

    next_connection =
      Enum.reduce(
        retired_refs,
        %{connection | scratch_transfer_watches: Map.new(remaining)},
        &prune_attempt_seq_if_unused(&2, &1)
      )

    {monitor_refs, next_connection}
  end

  @doc "Returns true when `session_id` confirmed a newer folder change from a move ordered after `ref`."
  @spec watched_move_stale?(t(), String.t(), reference()) :: boolean()
  def watched_move_stale?(%__MODULE__{} = connection, session_id, ref)
      when is_binary(session_id) and is_reference(ref) do
    confirmed_seq = Map.get(connection.confirmed_folder_seqs, session_id, 0)

    case Map.fetch(connection.project_move_attempt_seqs, ref) do
      {:ok, attempt_seq} -> attempt_seq < confirmed_seq
      :error -> false
    end
  end

  @doc "Returns true when `session_id`'s latest confirmed folder sequence matches `ref`'s attempt sequence."
  @spec confirmed_folder_for_attempt?(t(), String.t(), reference()) :: boolean()
  def confirmed_folder_for_attempt?(%__MODULE__{} = connection, session_id, ref)
      when is_binary(session_id) and is_reference(ref) do
    case {Map.fetch(connection.confirmed_folder_seqs, session_id),
          Map.fetch(connection.project_move_attempt_seqs, ref)} do
      {{:ok, confirmed_seq}, {:ok, attempt_seq}} -> confirmed_seq == attempt_seq
      _other -> false
    end
  end

  @doc "Records `seq` as the newest confirmed folder sequence for `session_id` when it is strictly newer."
  @spec record_confirmed_folder_seq(t(), String.t(), pos_integer()) :: t()
  def record_confirmed_folder_seq(%__MODULE__{} = connection, session_id, seq)
      when is_binary(session_id) and is_integer(seq) and seq > 0 do
    current = Map.get(connection.confirmed_folder_seqs, session_id, 0)

    if seq > current do
      %{
        connection
        | confirmed_folder_seqs: Map.put(connection.confirmed_folder_seqs, session_id, seq)
      }
    else
      connection
    end
  end

  @doc "Records the attempt sequence of `ref` as the newest confirmed folder sequence for `session_id`."
  @spec record_confirmed_folder_seq_for_ref(t(), String.t(), reference()) :: t()
  def record_confirmed_folder_seq_for_ref(%__MODULE__{} = connection, session_id, ref)
      when is_binary(session_id) and is_reference(ref) do
    {connection, seq} = resolve_or_take_attempt_seq(connection, ref)
    record_confirmed_folder_seq(connection, session_id, seq)
  end

  @doc "Allocates and records a fresh monotonic confirmed folder sequence for `session_id`."
  @spec record_next_confirmed_folder_seq(t(), String.t()) :: t()
  def record_next_confirmed_folder_seq(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    {seq, connection} = take_attempt_seq(connection)
    record_confirmed_folder_seq(connection, session_id, seq)
  end

  @doc "Finds a pending scratch-transfer watch by worker `monitor_ref`."
  @spec fetch_scratch_transfer_watch_by_monitor(t(), reference()) ::
          {:ok, {reference(), String.t(), WorkingFolder.t() | nil, String.t()}} | :error
  def fetch_scratch_transfer_watch_by_monitor(
        %__MODULE__{scratch_transfer_watches: watches},
        monitor_ref
      )
      when is_reference(monitor_ref) do
    case Enum.find(watches, fn {_ref, {_id, mon, _src, _target, state}} ->
           mon == monitor_ref and state == :pending
         end) do
      {ref, {session_id, ^monitor_ref, source, target_path, :pending}} ->
        {:ok, {ref, session_id, source, target_path}}

      nil ->
        :error
    end
  end

  @doc "Records a resolved scratch-transfer outcome when restart reconciliation has not run yet."
  @spec resolve_scratch_transfer_watch(t(), reference(), term(), boolean()) :: t()
  def resolve_scratch_transfer_watch(
        %__MODULE__{} = connection,
        ref,
        result,
        published? \\ false
      )
      when is_reference(ref) and is_boolean(published?) do
    case Map.get(connection.scratch_transfer_watches, ref) do
      {session_id, _mon, source, target_path, _state} ->
        %{
          connection
          | scratch_transfer_watches:
              Map.put(
                connection.scratch_transfer_watches,
                ref,
                {session_id, nil, source, target_path, {:resolved, result, published?}}
              )
        }

      nil ->
        connection
    end
  end

  @doc "Removes and returns all resolved scratch-transfer watches for `session_id`, sorted newest attempt first."
  @spec pop_resolved_scratch_transfer_watches(t(), String.t()) ::
          {[
             {reference(), reference() | nil, WorkingFolder.t() | nil, String.t(), term(),
              boolean()}
           ], t()}
  def pop_resolved_scratch_transfer_watches(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    {matching, remaining} =
      Enum.split_with(connection.scratch_transfer_watches, fn
        {_ref, {^session_id, _mon, _src, _t, {:resolved, _result, _published?}}} -> true
        _other -> false
      end)

    entries =
      matching
      |> Enum.sort_by(
        fn {ref, _entry} -> Map.get(connection.project_move_attempt_seqs, ref, 0) end,
        :desc
      )
      |> Enum.map(fn {ref, {_id, mon, source, target_path, {:resolved, result, published?}}} ->
        {ref, mon, source, target_path, result, published?}
      end)

    {entries, %{connection | scratch_transfer_watches: Map.new(remaining)}}
  end

  @doc "Retires an in-flight move when `session_id` stops: watches executing workers or returns reconcile monitor for demonitoring."
  @spec retire_in_flight_for_stop(t(), String.t()) ::
          {{:executing | :crash_reconciling, String.t(), boolean()} | nil, reference() | nil, t()}
  def retire_in_flight_for_stop(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    case Map.pop(connection.in_flight_project_moves, session_id) do
      {{ref, _pid, monitor_ref, source, target_path, move_files?, :executing}, remaining} ->
        watch_source = if move_files?, do: source, else: nil

        next_connection =
          put_pending_watch(
            %{connection | in_flight_project_moves: remaining},
            ref,
            session_id,
            monitor_ref,
            watch_source,
            target_path
          )

        {{:executing, target_path, move_files?}, nil, next_connection}

      {{_ref, _pid, monitor_ref, _source, target_path, move_files?, {:crash_reconciling, _}},
       remaining} ->
        {{:crash_reconciling, target_path, move_files?}, monitor_ref,
         %{connection | in_flight_project_moves: remaining}}

      {nil, _in_flight} ->
        {nil, nil, connection}
    end
  end

  @doc "Retains an in-flight execution entry for restart/stop reconciliation after an early session exit reply."
  @spec retain_exited_in_flight_move(
          t(),
          String.t(),
          reference(),
          WorkingFolder.t(),
          String.t(),
          boolean()
        ) :: t()
  def retain_exited_in_flight_move(
        %__MODULE__{} = connection,
        session_id,
        ref,
        source,
        target_path,
        move_files?
      )
      when is_binary(session_id) and is_reference(ref) and is_binary(target_path) and
             is_boolean(move_files?) do
    early_checks =
      if move_files?,
        do:
          Map.put(connection.early_exit_scratch_checks, session_id, {ref, target_path, :unmoved}),
        else: connection.early_exit_scratch_checks

    %{
      connection
      | project_move_requests:
          delete_matching_request(connection.project_move_requests, session_id, ref),
        restart_pending_project_moves:
          Map.put(
            connection.restart_pending_project_moves,
            session_id,
            {:retired_executing, ref, source, target_path, move_files?}
          ),
        early_exit_scratch_checks: early_checks,
        restart_reconcile_tokens: Map.delete(connection.restart_reconcile_tokens, session_id)
    }
  end

  @doc "Records an unverified early-exit scratch transfer target for `session_id`, returning any displaced entry."
  @spec put_early_exit_scratch_check(
          t(),
          String.t(),
          reference(),
          String.t(),
          :unmoved | :unconfirmed
        ) :: {{reference(), String.t(), :unmoved | :unconfirmed} | nil, t()}
  def put_early_exit_scratch_check(
        %__MODULE__{} = connection,
        session_id,
        ref,
        target_path,
        kind
      )
      when is_binary(session_id) and is_reference(ref) and is_binary(target_path) and
             kind in [:unmoved, :unconfirmed] do
    displaced = Map.get(connection.early_exit_scratch_checks, session_id)

    updated = %{
      connection
      | early_exit_scratch_checks:
          Map.put(connection.early_exit_scratch_checks, session_id, {ref, target_path, kind})
    }

    {displaced, updated}
  end

  @doc "Pops any pending unmoved/unconfirmed scratch verification entry recorded for `session_id`."
  @spec pop_early_exit_scratch_check(t(), String.t()) ::
          {{reference(), String.t(), :unmoved | :unconfirmed} | nil, t()}
  def pop_early_exit_scratch_check(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    {entry, remaining} = Map.pop(connection.early_exit_scratch_checks, session_id)
    {entry, %{connection | early_exit_scratch_checks: remaining}}
  end

  @doc "Clears any stale early-exit scratch verification entry whose request ref differs from `committed_ref` and whose target matches `committed_path`."
  @spec clear_stale_early_exit_scratch_check(
          t(),
          String.t(),
          reference() | nil,
          String.t() | nil
        ) :: t()
  def clear_stale_early_exit_scratch_check(
        %__MODULE__{} = connection,
        session_id,
        committed_ref,
        committed_path
      )
      when is_binary(session_id) do
    case Map.get(connection.early_exit_scratch_checks, session_id) do
      {older_ref, early_target, _kind}
      when older_ref != committed_ref and is_binary(committed_path) ->
        if same_canonical_target?(committed_path, early_target) do
          %{
            connection
            | early_exit_scratch_checks:
                Map.delete(connection.early_exit_scratch_checks, session_id)
          }
        else
          connection
        end

      _other ->
        connection
    end
  end

  @spec same_canonical_target?(String.t(), String.t()) :: boolean()
  defp same_canonical_target?(left, right),
    do: canonical_target(left) == canonical_target(right)

  @spec canonical_target(String.t()) :: String.t()
  defp canonical_target(path) do
    case Root.canonical_path(path) do
      {:ok, canonical} -> canonical
      {:error, _reason} -> Path.expand(path)
    end
  end

  @doc "Returns true when `session_id` has an unverified early-exit scratch transfer target."
  @spec has_early_exit_scratch_check?(t(), String.t()) :: boolean()
  def has_early_exit_scratch_check?(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    Map.has_key?(connection.early_exit_scratch_checks, session_id) or
      Map.get(connection.retained_early_exit_scratch_checks, session_id, []) != []
  end

  @doc "Retains a displaced early-exit scratch check for `session_id`."
  @spec retain_early_exit_scratch_check(
          t(),
          String.t(),
          {reference(), String.t(), :unmoved | :unconfirmed}
        ) :: t()
  def retain_early_exit_scratch_check(
        %__MODULE__{} = connection,
        session_id,
        {ref, target_path, kind} = entry
      )
      when is_binary(session_id) and is_reference(ref) and is_binary(target_path) and
             kind in [:unmoved, :unconfirmed] do
    existing = Map.get(connection.retained_early_exit_scratch_checks, session_id, [])

    if Enum.any?(existing, &match?({^ref, _, _}, &1)) do
      connection
    else
      %{
        connection
        | retained_early_exit_scratch_checks:
            Map.put(
              connection.retained_early_exit_scratch_checks,
              session_id,
              [entry | existing]
            )
      }
    end
  end

  @doc "Pops all retained early-exit scratch checks for `session_id`."
  @spec pop_retained_early_exit_scratch_checks(t(), String.t()) ::
          {[{reference(), String.t(), :unmoved | :unconfirmed}], t()}
  def pop_retained_early_exit_scratch_checks(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    {entries, remaining} = Map.pop(connection.retained_early_exit_scratch_checks, session_id, [])
    {Enum.reverse(entries), %{connection | retained_early_exit_scratch_checks: remaining}}
  end

  @doc "Pops retained early-exit scratch checks matching `committed_path` for another request."
  @spec pop_stale_retained_early_exit_scratch_checks(
          t(),
          String.t(),
          reference() | nil,
          String.t() | nil
        ) :: {[{reference(), String.t(), :unmoved | :unconfirmed}], t()}
  def pop_stale_retained_early_exit_scratch_checks(
        %__MODULE__{} = connection,
        session_id,
        committed_ref,
        committed_path
      )
      when is_binary(session_id) and is_binary(committed_path) do
    {matched, updated} =
      pop_matching_retained(
        connection.retained_early_exit_scratch_checks,
        session_id,
        committed_ref,
        committed_path
      )

    {matched, %{connection | retained_early_exit_scratch_checks: updated}}
  end

  def pop_stale_retained_early_exit_scratch_checks(
        %__MODULE__{} = connection,
        _session_id,
        _committed_ref,
        _committed_path
      ),
      do: {[], connection}

  @spec pop_matching_retained(map(), String.t(), reference() | nil, String.t()) ::
          {list(), map()}
  defp pop_matching_retained(retained_map, session_id, committed_ref, committed_path) do
    entries = Map.get(retained_map, session_id, [])

    {matched, kept} =
      Enum.split_with(entries, fn {older_ref, early_target, _extra} ->
        older_ref != committed_ref and same_canonical_target?(committed_path, early_target)
      end)

    updated =
      if kept == [],
        do: Map.delete(retained_map, session_id),
        else: Map.put(retained_map, session_id, kept)

    {Enum.reverse(matched), updated}
  end

  @doc "Removes retained early-exit and timeout-resync entries belonging to `ref` for `session_id`."
  @spec clear_retained_entries_for_ref(t(), String.t(), reference()) :: t()
  def clear_retained_entries_for_ref(%__MODULE__{} = connection, session_id, ref)
      when is_binary(session_id) and is_reference(ref) do
    %{
      connection
      | retained_early_exit_scratch_checks:
          reject_retained_ref(connection.retained_early_exit_scratch_checks, session_id, ref),
        retained_timeout_resyncs:
          reject_retained_ref(connection.retained_timeout_resyncs, session_id, ref)
    }
  end

  @spec reject_retained_ref(map(), String.t(), reference()) :: map()
  defp reject_retained_ref(retained_map, session_id, ref) do
    case Map.get(retained_map, session_id) do
      entries when is_list(entries) ->
        case Enum.reject(entries, &match?({^ref, _, _}, &1)) do
          [] -> Map.delete(retained_map, session_id)
          kept -> Map.put(retained_map, session_id, kept)
        end

      _other ->
        retained_map
    end
  end

  @doc "Returns true when the current replacement session for `session_id` has not yet reported an authoritative folder."
  @spec folder_unconfirmed?(t(), String.t()) :: boolean()
  def folder_unconfirmed?(%__MODULE__{} = connection, session_id) when is_binary(session_id),
    do: MapSet.member?(connection.unconfirmed_folder_sessions, session_id)

  @doc "Marks `session_id` as having confirmed its current session folder."
  @spec confirm_session_folder(t(), String.t()) :: t()
  def confirm_session_folder(%__MODULE__{} = connection, session_id) when is_binary(session_id) do
    %{
      connection
      | unconfirmed_folder_sessions:
          MapSet.delete(connection.unconfirmed_folder_sessions, session_id)
    }
  end

  @doc "Returns true when a move with `move_files?: true` has already transferred scratch files for `session_id`."
  @spec scratch_transferred?(t(), String.t()) :: boolean()
  def scratch_transferred?(%__MODULE__{} = connection, session_id) when is_binary(session_id),
    do: Map.has_key?(connection.scratch_transferred_sessions, session_id)

  @doc "Records that scratch files have been transferred out of Scratch for `session_id`."
  @spec mark_scratch_transferred(t(), String.t()) :: t()
  def mark_scratch_transferred(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    %{
      connection
      | scratch_transferred_sessions:
          Map.put(connection.scratch_transferred_sessions, session_id, :active)
    }
  end

  @doc "Clears scratch-transferred tracking for `session_id`, deferring cleanup while pending watches remain."
  @spec clear_scratch_transferred(t(), String.t()) :: t()
  def clear_scratch_transferred(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    next_sessions =
      if Map.has_key?(connection.scratch_transferred_sessions, session_id) and
           has_pending_scratch_transfer_watch?(connection, session_id) do
        Map.put(connection.scratch_transferred_sessions, session_id, :cleanup_pending)
      else
        Map.delete(connection.scratch_transferred_sessions, session_id)
      end

    %{connection | scratch_transferred_sessions: next_sessions}
  end

  @doc "Clears deferred scratch-transferred tracking once a stopped session's last pending watch resolves."
  @spec prune_stopped_scratch_transferred(t(), String.t()) :: t()
  def prune_stopped_scratch_transferred(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    if Map.get(connection.scratch_transferred_sessions, session_id) == :cleanup_pending and
         not has_pending_scratch_transfer_watch?(connection, session_id) do
      %{
        connection
        | scratch_transferred_sessions:
            Map.delete(connection.scratch_transferred_sessions, session_id)
      }
    else
      connection
    end
  end

  @doc "Returns true when `session_id` has a pending scratch-transfer watch."
  @spec has_pending_scratch_transfer_watch?(t(), String.t()) :: boolean()
  def has_pending_scratch_transfer_watch?(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    Enum.any?(connection.scratch_transfer_watches, fn
      {_ref, {^session_id, _mon, _src, _target, :pending}} -> true
      _other -> false
    end)
  end

  @doc "Removes and returns all scratch-transfer watches belonging to `session_id`."
  @spec clear_scratch_transfer_watches(t(), String.t()) ::
          {[
             {reference(), reference() | nil, WorkingFolder.t() | nil, String.t(),
              :pending | {:resolved, term(), boolean()}}
           ], t()}
  def clear_scratch_transfer_watches(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    {matching, remaining} =
      Enum.split_with(connection.scratch_transfer_watches, fn {_ref, {id, _mon, _src, _t, _st}} ->
        id == session_id
      end)

    entries =
      Enum.map(matching, fn {ref, {_id, mon, source, target_path, state}} ->
        {ref, mon, source, target_path, state}
      end)

    popped_refs = Enum.map(matching, &elem(&1, 0))

    next_connection =
      Enum.reduce(
        popped_refs,
        %{connection | scratch_transfer_watches: Map.new(remaining)},
        &prune_attempt_seq_if_unused(&2, &1)
      )
      |> prune_stopped_scratch_transferred(session_id)

    {entries, next_connection}
  end

  @doc "Advances the monotonic status event generation for `session_id`."
  @spec note_conversation_status_event(t(), String.t()) :: t()
  def note_conversation_status_event(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    {status_gen, folder_gen} =
      Map.get(connection.conversation_event_generations, session_id, {0, 0})

    %{
      connection
      | conversation_event_generations:
          Map.put(
            connection.conversation_event_generations,
            session_id,
            {status_gen + 1, folder_gen}
          )
    }
  end

  @doc "Advances the monotonic folder event generation for `session_id`."
  @spec note_conversation_folder_event(t(), String.t()) :: t()
  def note_conversation_folder_event(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    {status_gen, folder_gen} =
      Map.get(connection.conversation_event_generations, session_id, {0, 0})

    %{
      connection
      | conversation_event_generations:
          Map.put(
            connection.conversation_event_generations,
            session_id,
            {status_gen, folder_gen + 1}
          )
    }
  end

  @doc "Returns the current `{status_gen, folder_gen}` counters for `session_id`."
  @spec conversation_event_generations(t(), String.t()) ::
          {non_neg_integer(), non_neg_integer()}
  def conversation_event_generations(%__MODULE__{} = connection, session_id)
      when is_binary(session_id),
      do: Map.get(connection.conversation_event_generations, session_id, {0, 0})

  @doc "Finishes a move request if `ref` still owns `session_id`."
  @spec finish_project_move(t(), String.t(), reference() | nil) :: t()
  def finish_project_move(
        %__MODULE__{project_move_requests: requests} = connection,
        session_id,
        ref
      )
      when is_binary(session_id) and is_reference(ref) do
    if current_project_move?(connection, session_id, ref) do
      %{
        connection
        | project_move_requests: Map.delete(requests, session_id),
          pending_project_moves: delete_pending_move_for_finish(connection, session_id, ref),
          pending_project_move_confirms:
            delete_confirm_if_ref(connection.pending_project_move_confirms, session_id, ref),
          preparing_project_moves:
            delete_preparing_if_ref(connection.preparing_project_moves, session_id, ref),
          concurrent_tool_prepare_refs:
            delete_concurrent_prepare_if_ref(
              connection.concurrent_tool_prepare_refs,
              session_id,
              ref
            ),
          restart_pending_project_moves:
            delete_restart_if_ref(connection.restart_pending_project_moves, session_id, ref)
      }
      |> prune_attempt_seq_if_unused(ref)
    else
      prune_attempt_seq_if_unused(connection, ref)
    end
  end

  def finish_project_move(%__MODULE__{} = connection, _session_id, _ref), do: connection

  @spec delete_pending_move_for_finish(t(), String.t(), reference()) :: map()
  defp delete_pending_move_for_finish(connection, session_id, ref) do
    if newer_concurrent_prepare?(connection, session_id, ref) do
      connection.pending_project_moves
    else
      Map.delete(connection.pending_project_moves, session_id)
    end
  end

  @spec newer_concurrent_prepare?(t(), String.t(), reference()) :: boolean()
  defp newer_concurrent_prepare?(connection, session_id, ref) do
    has_other_concurrent? =
      case Map.get(connection.concurrent_tool_prepare_refs, session_id) do
        other_ref when is_reference(other_ref) -> other_ref != ref
        _nil -> false
      end

    has_other_preparing? =
      case Map.get(connection.preparing_project_moves, session_id) do
        {other_ref, _pid, _input, _origin} when is_reference(other_ref) -> other_ref != ref
        _other -> false
      end

    has_other_concurrent? or has_other_preparing?
  end

  @spec delete_preparing_if_ref(map(), String.t(), reference()) :: map()
  defp delete_preparing_if_ref(preparing, session_id, ref) do
    case Map.get(preparing, session_id) do
      {^ref, _pid, _input, _origin} -> Map.delete(preparing, session_id)
      _other -> preparing
    end
  end

  @spec delete_concurrent_prepare_if_ref(map(), String.t(), reference()) :: map()
  defp delete_concurrent_prepare_if_ref(refs, session_id, ref) do
    case Map.get(refs, session_id) do
      ^ref -> Map.delete(refs, session_id)
      _other -> refs
    end
  end

  @spec delete_confirm_if_ref(map(), String.t(), reference()) :: map()
  defp delete_confirm_if_ref(confirms, session_id, ref) do
    case Map.get(confirms, session_id) do
      %{request_id: req_id} when is_reference(req_id) and req_id != ref -> confirms
      _matching_or_nil -> Map.delete(confirms, session_id)
    end
  end

  @spec delete_restart_if_ref(map(), String.t(), reference()) :: map()
  defp delete_restart_if_ref(restart_pending, session_id, ref) do
    if extract_ref(Map.get(restart_pending, session_id)) == ref do
      Map.delete(restart_pending, session_id)
    else
      restart_pending
    end
  end

  @doc "Pops and returns any queued tool-requested project move for `session_id`."
  @spec pop_pending_project_move(t(), String.t()) :: {pending_move_input() | nil, t()}
  def pop_pending_project_move(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    {path, remaining} = Map.pop(connection.pending_project_moves, session_id)
    {path, %{connection | pending_project_moves: remaining}}
  end

  @doc "Retains a scratch-file confirmation waiting to be presented for `session_id`."
  @spec put_pending_project_move_confirm(t(), String.t(), map()) :: t()
  def put_pending_project_move_confirm(%__MODULE__{} = connection, session_id, pending)
      when is_binary(session_id) and is_map(pending) do
    %{
      connection
      | pending_project_move_confirms:
          Map.put(connection.pending_project_move_confirms, session_id, pending)
    }
  end

  @doc "Pops and returns any retained scratch-file confirmation for `session_id`."
  @spec pop_pending_project_move_confirm(t(), String.t()) :: {map() | nil, t()}
  def pop_pending_project_move_confirm(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    {pending, remaining} = Map.pop(connection.pending_project_move_confirms, session_id)
    {pending, %{connection | pending_project_move_confirms: remaining}}
  end

  @doc "Clears any pending project move, retained scratch confirmation, preparation, restart recovery, in-flight execution, and active move request for `session_id`."
  @spec clear_pending_project_move(t(), String.t()) ::
          {{pending_move_input() | nil, map() | nil}, t()}
  def clear_pending_project_move(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    cleared_refs = refs_for_session(connection, session_id)
    {move, remaining_moves} = Map.pop(connection.pending_project_moves, session_id)
    {confirm, remaining_confirms} = Map.pop(connection.pending_project_move_confirms, session_id)
    remaining_requests = Map.delete(connection.project_move_requests, session_id)
    remaining_in_flight = Map.delete(connection.in_flight_project_moves, session_id)
    remaining_preparing = Map.delete(connection.preparing_project_moves, session_id)
    remaining_restart = Map.delete(connection.restart_pending_project_moves, session_id)
    remaining_retries = Map.delete(connection.restart_reconcile_retries, session_id)
    remaining_tokens = Map.delete(connection.restart_reconcile_tokens, session_id)
    remaining_reconcile_seqs = Map.delete(connection.restart_reconcile_seqs, session_id)

    next_connection =
      Enum.reduce(
        cleared_refs,
        %{
          connection
          | pending_project_moves: remaining_moves,
            pending_project_move_confirms: remaining_confirms,
            project_move_requests: remaining_requests,
            in_flight_project_moves: remaining_in_flight,
            preparing_project_moves: remaining_preparing,
            concurrent_tool_prepare_refs:
              Map.delete(connection.concurrent_tool_prepare_refs, session_id),
            restart_pending_project_moves: remaining_restart,
            restart_reconcile_retries: remaining_retries,
            restart_reconcile_tokens: remaining_tokens,
            restart_reconcile_seqs: remaining_reconcile_seqs,
            unconfirmed_folder_sessions:
              MapSet.delete(connection.unconfirmed_folder_sessions, session_id)
        },
        &prune_attempt_seq_if_unused(&2, &1)
      )

    {{move, confirm}, next_connection}
  end

  @doc "Records a dropped replacement pid for `session_id` when no live replacement could be attached."
  @spec record_unattached_restart_pid(t(), String.t(), pid()) :: t()
  def record_unattached_restart_pid(%__MODULE__{} = connection, session_id, pid)
      when is_binary(session_id) and is_pid(pid) do
    existing = Map.get(connection.unattached_restart_pids, session_id, [])

    if pid in existing do
      connection
    else
      %{
        connection
        | unattached_restart_pids:
            Map.put(connection.unattached_restart_pids, session_id, [pid | existing])
      }
    end
  end

  @doc "Returns true when `pid` was previously recorded as an unattached restart target for `session_id`."
  @spec unattached_restart_pid?(t(), String.t(), pid()) :: boolean()
  def unattached_restart_pid?(%__MODULE__{} = connection, session_id, pid)
      when is_binary(session_id) and is_pid(pid) do
    pid in Map.get(connection.unattached_restart_pids, session_id, [])
  end

  @doc "Clears recorded unattached restart pids for `session_id` after attachment or termination."
  @spec clear_unattached_restart_pids(t(), String.t()) :: t()
  def clear_unattached_restart_pids(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    %{
      connection
      | unattached_restart_pids: Map.delete(connection.unattached_restart_pids, session_id)
    }
  end

  @doc "Reconciles preparing, executing, scratch-transfer, and retained confirmation state across a session restart."
  @spec reconcile_project_move_session(t(), String.t(), pid(), pid()) ::
          {reference() | nil, t()}
  def reconcile_project_move_session(%__MODULE__{} = connection, session_id, old_pid, new_pid)
      when is_binary(session_id) and is_pid(old_pid) and is_pid(new_pid) do
    {demonitor_ref, connection} =
      reconcile_in_flight_on_restart(connection, session_id, old_pid)

    connection = reconcile_preparing_on_restart(connection, session_id, old_pid)

    unconfirmed =
      if old_pid != new_pid,
        do: MapSet.put(connection.unconfirmed_folder_sessions, session_id),
        else: connection.unconfirmed_folder_sessions

    connection = %{
      connection
      | restart_reconcile_tokens: Map.delete(connection.restart_reconcile_tokens, session_id),
        restart_reconcile_seqs: Map.delete(connection.restart_reconcile_seqs, session_id),
        unconfirmed_folder_sessions: unconfirmed
    }

    updated =
      case Map.fetch(connection.pending_project_move_confirms, session_id) do
        {:ok, %{session: ^old_pid} = pending} ->
          put_pending_project_move_confirm(connection, session_id, %{pending | session: new_pid})

        _other ->
          connection
      end

    {demonitor_ref, updated}
  end

  @spec reconcile_in_flight_on_restart(t(), String.t(), pid()) :: {reference() | nil, t()}
  defp reconcile_in_flight_on_restart(connection, session_id, old_pid) do
    case Map.get(connection.in_flight_project_moves, session_id) do
      {ref, ^old_pid, monitor_ref, source, target_path, move_files?, phase} ->
        remaining_requests =
          delete_matching_request(connection.project_move_requests, session_id, ref)

        {demonitor_ref, connection} =
          watch_executing_move_on_restart(
            connection,
            phase,
            ref,
            session_id,
            monitor_ref,
            source,
            target_path,
            move_files?
          )

        early_checks =
          if phase != :executing and move_files? do
            Map.put(
              connection.early_exit_scratch_checks,
              session_id,
              {ref, target_path, :unconfirmed}
            )
          else
            connection.early_exit_scratch_checks
          end

        restart_pending =
          Map.put(
            connection.restart_pending_project_moves,
            session_id,
            {:retired_executing, ref, source, target_path, move_files?}
          )

        {demonitor_ref,
         %{
           connection
           | in_flight_project_moves: Map.delete(connection.in_flight_project_moves, session_id),
             project_move_requests: remaining_requests,
             restart_pending_project_moves: restart_pending,
             early_exit_scratch_checks: early_checks,
             restart_reconcile_tokens: Map.delete(connection.restart_reconcile_tokens, session_id)
         }}

      _other ->
        {nil, connection}
    end
  end

  @spec watch_executing_move_on_restart(
          t(),
          :executing | {:crash_reconciling, term()},
          reference(),
          String.t(),
          reference(),
          WorkingFolder.t(),
          String.t(),
          boolean()
        ) :: {reference() | nil, t()}
  defp watch_executing_move_on_restart(
         connection,
         :executing,
         ref,
         session_id,
         monitor_ref,
         source,
         target_path,
         move_files?
       ) do
    watch_source = if move_files?, do: source, else: nil

    {nil, put_pending_watch(connection, ref, session_id, monitor_ref, watch_source, target_path)}
  end

  defp watch_executing_move_on_restart(
         connection,
         _phase,
         _ref,
         _session_id,
         monitor_ref,
         _source,
         _target_path,
         _move_files?
       ) do
    {monitor_ref, connection}
  end

  @spec put_pending_watch(
          t(),
          reference(),
          String.t(),
          reference(),
          WorkingFolder.t() | nil,
          String.t()
        ) :: t()
  defp put_pending_watch(connection, ref, session_id, monitor_ref, source, target_path) do
    {connection, attempt_seqs} = ensure_ref_attempt_seq(connection, ref)

    %{
      connection
      | scratch_transfer_watches:
          Map.put(
            connection.scratch_transfer_watches,
            ref,
            {session_id, monitor_ref, source, target_path, :pending}
          ),
        project_move_attempt_seqs: attempt_seqs
    }
  end

  @doc "Removes `ref` from `project_move_attempt_seqs` when no active or watched move record retains it."
  @spec prune_attempt_seq_if_unused(t(), reference() | nil) :: t()
  def prune_attempt_seq_if_unused(%__MODULE__{} = connection, ref) when is_reference(ref) do
    if ref_in_use?(connection, ref) do
      connection
    else
      %{
        connection
        | project_move_attempt_seqs: Map.delete(connection.project_move_attempt_seqs, ref)
      }
    end
  end

  def prune_attempt_seq_if_unused(%__MODULE__{} = connection, _ref), do: connection

  @spec take_attempt_seq(t()) :: {pos_integer(), t()}
  defp take_attempt_seq(%__MODULE__{next_project_move_seq: seq} = connection),
    do: {seq, %{connection | next_project_move_seq: seq + 1}}

  @spec ensure_ref_attempt_seq(t(), reference()) :: {t(), map()}
  defp ensure_ref_attempt_seq(connection, ref) do
    if Map.has_key?(connection.project_move_attempt_seqs, ref) do
      {connection, connection.project_move_attempt_seqs}
    else
      {seq, next_conn} = take_attempt_seq(connection)
      {next_conn, Map.put(next_conn.project_move_attempt_seqs, ref, seq)}
    end
  end

  @spec resolve_or_take_attempt_seq(t(), reference()) :: {t(), pos_integer()}
  defp resolve_or_take_attempt_seq(connection, ref) do
    case Map.fetch(connection.project_move_attempt_seqs, ref) do
      {:ok, seq} -> {connection, seq}
      :error -> take_attempt_seq(connection) |> then(fn {seq, conn} -> {conn, seq} end)
    end
  end

  @spec active_request_ref(map(), String.t()) :: reference() | nil
  defp active_request_ref(requests, session_id) do
    case Map.get(requests, session_id) do
      {ref, _epoch} when is_reference(ref) -> ref
      _other -> nil
    end
  end

  @spec refs_for_session(t(), String.t()) :: [reference()]
  defp refs_for_session(connection, session_id) do
    [
      active_request_ref(connection.project_move_requests, session_id),
      extract_ref(Map.get(connection.in_flight_project_moves, session_id)),
      extract_ref(Map.get(connection.preparing_project_moves, session_id)),
      extract_ref(Map.get(connection.restart_pending_project_moves, session_id))
    ]
    |> Enum.reject(&is_nil/1)
  end

  @spec extract_ref(term()) :: reference() | nil
  defp extract_ref({ref, _, _, _, _, _, _}) when is_reference(ref), do: ref
  defp extract_ref({ref, _, _, _}) when is_reference(ref), do: ref
  defp extract_ref({:retired_executing, ref, _, _, _}) when is_reference(ref), do: ref
  defp extract_ref({:interrupted_prepare, ref, _}) when is_reference(ref), do: ref
  defp extract_ref(_other), do: nil

  @spec ref_in_use?(t(), reference()) :: boolean()
  defp ref_in_use?(connection, ref) do
    Map.has_key?(connection.scratch_transfer_watches, ref) or
      Enum.any?(connection.project_move_requests, &match?({_, {^ref, _}}, &1)) or
      Enum.any?(
        connection.in_flight_project_moves,
        &match?({_, {^ref, _, _, _, _, _, _}}, &1)
      ) or
      Enum.any?(connection.preparing_project_moves, &match?({_, {^ref, _, _, _}}, &1)) or
      Enum.any?(connection.restart_pending_project_moves, &restart_entry_uses_ref?(&1, ref)) or
      Enum.any?(connection.pending_folder_resyncs, &resync_entry_uses_ref?(&1, ref)) or
      Enum.any?(connection.retained_timeout_resyncs, fn {_id, entries} ->
        Enum.any?(entries, &match?({^ref, _, _}, &1))
      end)
  end

  @spec resync_entry_uses_ref?({String.t(), term()}, reference()) :: boolean()
  defp resync_entry_uses_ref?({_id, {:retired_executing, ref, _t, _mf}}, ref), do: true
  defp resync_entry_uses_ref?({_id, {:awaiting_folder, ref, _c, _out}}, ref), do: true
  defp resync_entry_uses_ref?({_id, {:timeout_pending, ref, _t, _mf}}, ref), do: true
  defp resync_entry_uses_ref?(_other, _ref), do: false

  @spec restart_entry_uses_ref?({String.t(), term()}, reference()) :: boolean()
  defp restart_entry_uses_ref?({_id, {:retired_executing, ref, _s, _t, _mf}}, ref), do: true
  defp restart_entry_uses_ref?({_id, {:interrupted_prepare, ref, _t}}, ref), do: true
  defp restart_entry_uses_ref?(_other, _ref), do: false

  @spec delete_matching_request(map(), String.t(), reference()) :: map()
  defp delete_matching_request(requests, session_id, ref) do
    case Map.get(requests, session_id) do
      {^ref, _epoch} -> Map.delete(requests, session_id)
      _other -> requests
    end
  end

  @spec reconcile_preparing_on_restart(t(), String.t(), pid()) :: t()
  defp reconcile_preparing_on_restart(connection, session_id, old_pid) do
    case Map.get(connection.preparing_project_moves, session_id) do
      {ref, ^old_pid, input, :tool} ->
        current_concurrent? = current_concurrent_tool_prepare?(connection, session_id, ref)

        should_queue? =
          current_concurrent? or
            (current_project_move?(connection, session_id, ref) and
               not Map.has_key?(connection.pending_project_moves, session_id))

        connection = %{
          connection
          | preparing_project_moves: Map.delete(connection.preparing_project_moves, session_id),
            concurrent_tool_prepare_refs:
              Map.delete(connection.concurrent_tool_prepare_refs, session_id)
        }

        if should_queue?,
          do: put_pending_project_move(connection, session_id, input),
          else: connection

      {ref, ^old_pid, input, :prompt} ->
        remaining_requests =
          case Map.get(connection.project_move_requests, session_id) do
            {^ref, _epoch} -> Map.delete(connection.project_move_requests, session_id)
            _other -> connection.project_move_requests
          end

        restart_pending =
          if current_project_move?(connection, session_id, ref) do
            Map.put(
              connection.restart_pending_project_moves,
              session_id,
              {:interrupted_prepare, ref, input}
            )
          else
            connection.restart_pending_project_moves
          end

        %{
          connection
          | preparing_project_moves: Map.delete(connection.preparing_project_moves, session_id),
            concurrent_tool_prepare_refs:
              Map.delete(connection.concurrent_tool_prepare_refs, session_id),
            project_move_requests: remaining_requests,
            restart_pending_project_moves: restart_pending,
            restart_reconcile_tokens: Map.delete(connection.restart_reconcile_tokens, session_id)
        }

      _other ->
        %{
          connection
          | concurrent_tool_prepare_refs:
              Map.delete(connection.concurrent_tool_prepare_refs, session_id)
        }
    end
  end
end
