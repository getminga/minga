defmodule MingaEditor.State.AgentConnection do
  @moduledoc """
  Agent provider configuration and live editor ingest connection.

  Provider configuration, the local arrival budget and the session manager that starts local sessions are immutable after startup; the ingest process may be replaced as the editor's supervised agent integration restarts. `route_usage` holds the plan usage contributed model routes last reported.

  `tasks` is every task the editor follows (`MingaEditor.Agent.Tasks`): each session's latest state and open approval, whichever tab shows it.

  `transcript_sync` is the one transcript read the Editor has out to its active local Session (`MingaEditor.Agent.TranscriptSync`).

  `turn_requests` holds each composer send and stop the Editor has out to a Session (`MingaEditor.Agent.TurnRequest`).

  `arrival_budget_ms` is the time a local Agent tab arrival waits for its Session before it shows the tab as unavailable (`MingaEditor.Agent.Arrival`).
  """

  alias MingaAgent.InferenceRoute.StatusChangedEvent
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
          pending_project_moves: %{optional(String.t()) => String.t()},
          pending_project_move_confirms: %{optional(String.t()) => map()},
          project_move_requests: %{optional(String.t()) => {reference(), non_neg_integer()}},
          in_flight_project_moves: %{
            optional(String.t()) =>
              {reference(), pid(), reference(), WorkingFolder.t(), String.t(),
               :executing | {:crash_reconciling, term()}}
          },
          conversation_event_generations: %{
            optional(String.t()) => {non_neg_integer(), non_neg_integer()}
          }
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
            pending_project_moves: %{},
            pending_project_move_confirms: %{},
            project_move_requests: %{},
            in_flight_project_moves: %{},
            conversation_event_generations: %{}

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
  @spec put_pending_project_move(t(), String.t(), String.t()) :: t()
  def put_pending_project_move(%__MODULE__{} = connection, session_id, canonical_path)
      when is_binary(session_id) and is_binary(canonical_path) do
    %{
      connection
      | pending_project_moves:
          Map.put(connection.pending_project_moves, session_id, canonical_path)
    }
  end

  @doc "Starts a new move request identity for `session_id`, clearing any superseded pending move or confirmation."
  @spec begin_project_move(t(), String.t(), reference()) :: t()
  def begin_project_move(%__MODULE__{} = connection, session_id, ref)
      when is_binary(session_id) and is_reference(ref) do
    %{
      connection
      | project_move_requests: Map.put(connection.project_move_requests, session_id, {ref, 0}),
        pending_project_moves: Map.delete(connection.pending_project_moves, session_id),
        pending_project_move_confirms:
          Map.delete(connection.pending_project_move_confirms, session_id)
    }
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
        {ref, 0, %{connection | project_move_requests: Map.put(requests, session_id, {ref, 0})}}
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

  @doc "Records the single in-flight move execution and worker monitor for `session_id`."
  @spec start_in_flight_project_move(
          t(),
          String.t(),
          reference(),
          pid(),
          reference(),
          WorkingFolder.t(),
          String.t(),
          :executing | {:crash_reconciling, term()}
        ) :: t()
  def start_in_flight_project_move(
        %__MODULE__{} = connection,
        session_id,
        ref,
        session_pid,
        monitor_ref,
        source,
        target_path,
        phase \\ :executing
      )
      when is_binary(session_id) and is_reference(ref) and is_pid(session_pid) and
             is_reference(monitor_ref) and is_binary(target_path) do
    %{
      connection
      | in_flight_project_moves:
          Map.put(
            connection.in_flight_project_moves,
            session_id,
            {ref, session_pid, monitor_ref, source, target_path, phase}
          )
    }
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
      {_ref, _session_pid, monitor_ref, _source, _target_path, _phase} -> monitor_ref
      nil -> nil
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
    match?({^ref, ^session_pid, _mon, _src, _target, _phase}, Map.get(in_flight, session_id))
  end

  def in_flight_project_move_matches?(_connection, _session_id, _ref, _session_pid), do: false

  @doc "Clears the in-flight execution entry when `{ref, session_pid}` finishes, returning its monitor ref."
  @spec clear_in_flight_project_move(t(), String.t(), reference() | nil, pid() | nil) ::
          {reference() | nil, t()}
  def clear_in_flight_project_move(%__MODULE__{} = connection, session_id, ref, session_pid)
      when is_binary(session_id) and is_reference(ref) and is_pid(session_pid) do
    case Map.get(connection.in_flight_project_moves, session_id) do
      {^ref, ^session_pid, monitor_ref, _source, _target_path, _phase} ->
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
           {String.t(), reference(), pid(), WorkingFolder.t(), String.t(),
            :executing | {:crash_reconciling, term()}}, t()}
          | :error
  def pop_in_flight_project_move_by_monitor(
        %__MODULE__{in_flight_project_moves: in_flight} = connection,
        monitor_ref
      )
      when is_reference(monitor_ref) do
    case Enum.find(in_flight, fn {_id, {_ref, _session, mon, _src, _target, _phase}} ->
           mon == monitor_ref
         end) do
      {session_id, {ref, session_pid, ^monitor_ref, source, target_path, phase}} ->
        next = %{connection | in_flight_project_moves: Map.delete(in_flight, session_id)}
        {:ok, {session_id, ref, session_pid, source, target_path, phase}, next}

      nil ->
        :error
    end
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
          pending_project_moves: Map.delete(connection.pending_project_moves, session_id),
          pending_project_move_confirms:
            Map.delete(connection.pending_project_move_confirms, session_id)
      }
    else
      connection
    end
  end

  def finish_project_move(%__MODULE__{} = connection, _session_id, _ref), do: connection

  @doc "Pops and returns any queued tool-requested project move for `session_id`."
  @spec pop_pending_project_move(t(), String.t()) :: {String.t() | nil, t()}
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

  @doc "Clears any pending project move, retained scratch confirmation, in-flight execution, and active move request for `session_id`."
  @spec clear_pending_project_move(t(), String.t()) :: {{String.t() | nil, map() | nil}, t()}
  def clear_pending_project_move(%__MODULE__{} = connection, session_id)
      when is_binary(session_id) do
    {move, remaining_moves} = Map.pop(connection.pending_project_moves, session_id)
    {confirm, remaining_confirms} = Map.pop(connection.pending_project_move_confirms, session_id)
    remaining_requests = Map.delete(connection.project_move_requests, session_id)
    remaining_in_flight = Map.delete(connection.in_flight_project_moves, session_id)

    {{move, confirm},
     %{
       connection
       | pending_project_moves: remaining_moves,
         pending_project_move_confirms: remaining_confirms,
         project_move_requests: remaining_requests,
         in_flight_project_moves: remaining_in_flight
     }}
  end

  @doc "Refreshes the session pid on a retained scratch confirmation and retires any dead in-flight worker after a session restart."
  @spec reconcile_project_move_session(t(), String.t(), pid(), pid()) ::
          {{reference(), WorkingFolder.t(), String.t(), reference()} | nil, t()}
  def reconcile_project_move_session(%__MODULE__{} = connection, session_id, old_pid, new_pid)
      when is_binary(session_id) and is_pid(old_pid) and is_pid(new_pid) do
    {retired_in_flight, connection} =
      case Map.get(connection.in_flight_project_moves, session_id) do
        {ref, ^old_pid, monitor_ref, source, target_path, _phase} ->
          remaining_requests =
            case Map.get(connection.project_move_requests, session_id) do
              {^ref, _epoch} -> Map.delete(connection.project_move_requests, session_id)
              _other -> connection.project_move_requests
            end

          {{ref, source, target_path, monitor_ref},
           %{
             connection
             | in_flight_project_moves:
                 Map.delete(connection.in_flight_project_moves, session_id),
               project_move_requests: remaining_requests
           }}

        _other ->
          {nil, connection}
      end

    updated =
      case Map.fetch(connection.pending_project_move_confirms, session_id) do
        {:ok, %{session: ^old_pid} = pending} ->
          put_pending_project_move_confirm(connection, session_id, %{pending | session: new_pid})

        _other ->
          connection
      end

    {retired_in_flight, updated}
  end
end
