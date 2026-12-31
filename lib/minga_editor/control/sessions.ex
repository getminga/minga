defmodule MingaEditor.Control.Sessions do
  @moduledoc """
  Editor-side control boundary and async workflow coordinator for warm MCP-owned agent sessions.

  Manages `start_session`, `send_prompt`, `read_turn`, `cancel_turn`, `clear_session`, `close_session`, and `list_sessions` without blocking `MingaEditor`'s mailbox. Non-blocking requests use `:gen_server.send_request/2` and bounded connection-task waiters live in `MingaEditor.Agent.MCPSessions`.
  """

  alias MingaAgent.ModelSelection
  alias MingaAgent.Session
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaAgent.Session.TaskTurn
  alias MingaEditor.Agent.MCPSessions
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Conversation
  alias MingaEditor.State.Conversations
  alias MingaEditor.State.Windows

  @max_listed_sessions 100

  @type session_error ::
          :not_found
          | :not_mcp_session
          | :provider_turn_unconfirmed
          | :session_busy
          | :session_capacity
          | :session_start_failed
          | :session_unavailable
          | :submission_conflict
          | :unknown_or_expired
          | :waiter_capacity

  @doc "Starts a warm background `MingaAgent.Session` owned by the BEAM MCP server without changing focus or splits."
  @spec start_session(EditorState.t(), pid(), map()) ::
          {{:wait, reference(), String.t()} | {:error, session_error()}, EditorState.t()}
  def start_session(%EditorState{} = state, caller_pid, args)
      when is_pid(caller_pid) and is_map(args) do
    mcp = state.agent_connection.mcp_sessions

    case MCPSessions.check_session_capacity(mcp) do
      :ok ->
        do_start_session(state, mcp, caller_pid, args)

      {:error, _reason} = error ->
        {error, state}
    end
  end

  @spec do_start_session(EditorState.t(), MCPSessions.t(), pid(), map()) ::
          {{:wait, reference(), String.t()}, EditorState.t()}
  defp do_start_session(state, _mcp, caller_pid, args) do
    model = Map.get(args, :model)
    thinking = Map.get(args, :thinking)
    label = Map.get(args, :label)

    start_opts =
      [
        follow_up: {:mcp_session, label, model},
        recover_interrupted_work?: false,
        session_start_hook_enabled?: true
      ]
      |> maybe_put(:model_name, model)
      |> maybe_put(:thinking_level, thinking)

    {state, session_id} = AgentSession.start_background_conversation(state, start_opts)

    waiter = %{
      ref: make_ref(),
      session_id: session_id,
      pid: caller_pid,
      monitor: Process.monitor(caller_pid)
    }

    now_ms = System.monotonic_time(:millisecond)

    mcp =
      MCPSessions.register_starting(
        state.agent_connection.mcp_sessions,
        session_id,
        [label: label, model: model, thinking: thinking, now_ms: now_ms],
        waiter
      )

    {{:wait, waiter.ref, session_id}, EditorState.put_mcp_sessions(state, mcp)}
  end

  @doc "Sends a prompt to an idle MCP-owned session or returns an idempotent receipt for a matching `submission_id`."
  @spec send_prompt(EditorState.t(), pid(), String.t(), String.t(), String.t(), boolean()) ::
          {{:ok, map()} | {:wait, reference(), map()} | {:error, session_error()},
           EditorState.t()}
  def send_prompt(%EditorState{} = state, caller_pid, session_id, prompt, submission_id, wait?)
      when is_pid(caller_pid) and is_binary(session_id) and is_binary(prompt) and
             is_binary(submission_id) and is_boolean(wait?) do
    mcp = state.agent_connection.mcp_sessions
    tasks = state.agent_connection.tasks
    now_ms = System.monotonic_time(:millisecond)

    case MCPSessions.check_submission(mcp, submission_id, session_id, prompt) do
      {:error, _reason} = error ->
        {error, state}

      {:existing, turn} ->
        handle_existing_submission(state, mcp, tasks, caller_pid, turn, wait?, now_ms)

      :new ->
        start_new_prompt(state, caller_pid, now_ms, %{
          session_id: session_id,
          prompt: prompt,
          submission_id: submission_id,
          wait?: wait?
        })
    end
  end

  @doc "Reads or registers a bounded waiter for an existing turn handle."
  @spec read_turn(EditorState.t(), pid(), String.t(), boolean()) ::
          {{:ok, map()} | {:wait, reference(), map()} | {:error, session_error()},
           EditorState.t()}
  def read_turn(%EditorState{} = state, caller_pid, turn_handle, wait?)
      when is_pid(caller_pid) and is_binary(turn_handle) and is_boolean(wait?) do
    mcp = state.agent_connection.mcp_sessions
    tasks = state.agent_connection.tasks
    now_ms = System.monotonic_time(:millisecond)

    case MCPSessions.fetch_turn(mcp, turn_handle) do
      {:ok, turn} ->
        receipt = MCPSessions.format_receipt(turn, tasks, now_ms)
        maybe_wait_for_turn(state, mcp, caller_pid, turn_handle, receipt, wait?)

      :error ->
        {{:error, :unknown_or_expired}, state}
    end
  end

  @doc "Requests cancellation of the active turn on an MCP-owned session."
  @spec cancel_turn(EditorState.t(), pid(), String.t()) ::
          {{:ok, map()} | {:wait, reference()} | {:error, session_error()}, EditorState.t()}
  def cancel_turn(%EditorState{} = state, caller_pid, session_id)
      when is_pid(caller_pid) and is_binary(session_id) do
    mcp = state.agent_connection.mcp_sessions

    case fetch_owned_session(state, mcp, session_id) do
      {:error, _reason} = error ->
        {error, state}

      {:ok, %{active_turn: nil}} ->
        {{:ok, %{"session_id" => session_id, "cancelled" => false, "turn_handle" => nil}}, state}

      {:ok, %{active_turn: turn_handle} = entry} ->
        request_turn_cancel(state, mcp, caller_pid, entry, turn_handle)
    end
  end

  @doc "Clears conversation history on an idle MCP-owned session without rotating its ID."
  @spec clear_session(EditorState.t(), pid(), String.t()) ::
          {{:wait, reference()} | {:error, session_error()}, EditorState.t()}
  def clear_session(%EditorState{} = state, caller_pid, session_id)
      when is_pid(caller_pid) and is_binary(session_id) do
    mcp = state.agent_connection.mcp_sessions
    tasks = state.agent_connection.tasks

    case fetch_owned_session(state, mcp, session_id) do
      {:error, _reason} = error ->
        {error, state}

      {:ok, entry} ->
        cond do
          not is_pid(entry.pid) or not Process.alive?(entry.pid) ->
            {{:error, :session_unavailable}, state}

          not is_nil(entry.active_turn) or session_busy_in_tasks?(tasks, entry.pid) ->
            {{:error, :session_busy}, state}

          true ->
            request_session_clear(state, mcp, caller_pid, entry)
        end
    end
  end

  @doc "Removes MCP ownership, cancels any active turn waiter, and returns the session PID to stop off-mailbox."
  @spec close_session(EditorState.t(), String.t()) ::
          {{:ok, pid() | nil, GenServer.server()} | {:error, session_error()}, EditorState.t()}
  def close_session(%EditorState{} = state, session_id) when is_binary(session_id) do
    mcp = state.agent_connection.mcp_sessions

    case fetch_owned_session(state, mcp, session_id) do
      {:error, _reason} = error ->
        {error, state}

      {:ok, _entry} ->
        now_ms = System.monotonic_time(:millisecond)

        {mcp, entry, settled_turn, waiters} =
          MCPSessions.remove_session(mcp, session_id, :cancelled, "Session closed.", now_ms)

        if entry && entry.monitor do
          Process.demonitor(entry.monitor, [:flush])
        end

        if settled_turn do
          notify_turn_waiters(waiters, settled_turn, state.agent_connection.tasks, now_ms)
        end

        state =
          state
          |> EditorState.put_mcp_sessions(mcp)
          |> cleanup_closed_conversation(session_id, entry && entry.pid)

        {{:ok, entry && entry.pid, state.agent_connection.session_manager}, state}
    end
  end

  @doc "Lists active sessions visible to the MCP server, filtered by `:mcp` or `:all`."
  @spec list_sessions(EditorState.t(), :mcp | :all) :: {:ok, map()}
  def list_sessions(%EditorState{} = state, owner_filter) when owner_filter in [:mcp, :all] do
    mcp = state.agent_connection.mcp_sessions
    tasks = state.agent_connection.tasks
    now_ms = System.monotonic_time(:millisecond)

    mcp_items =
      mcp.sessions
      |> Map.values()
      |> Enum.sort_by(&{&1.created_at_ms, &1.session_id})
      |> Enum.map(&format_session_info(&1, tasks, now_ms))

    ui_items =
      if owner_filter == :all do
        list_ui_sessions(state, mcp, tasks, now_ms)
      else
        []
      end

    all_items = mcp_items ++ ui_items
    total = length(all_items)
    bounded = Enum.take(all_items, @max_listed_sessions)

    {:ok,
     %{
       "sessions" => bounded,
       "total" => total,
       "truncated" => total > @max_listed_sessions
     }}
  end

  @doc "Cancels an active turn waiter after its bounded wait timer expired."
  @spec cancel_waiter(EditorState.t(), reference()) :: EditorState.t()
  def cancel_waiter(%EditorState{} = state, waiter_ref) when is_reference(waiter_ref) do
    {waiter, mcp} =
      MCPSessions.pop_turn_waiter(state.agent_connection.mcp_sessions, waiter_ref)

    if waiter, do: Process.demonitor(waiter.monitor, [:flush])
    EditorState.put_mcp_sessions(state, mcp)
  end

  @doc "Cancels a `start_session` waiter after its bounded wait timer expired."
  @spec cancel_start_waiter(EditorState.t(), reference()) :: EditorState.t()
  def cancel_start_waiter(%EditorState{} = state, waiter_ref) when is_reference(waiter_ref) do
    {waiter, mcp} =
      MCPSessions.pop_start_waiter(state.agent_connection.mcp_sessions, waiter_ref)

    if waiter, do: Process.demonitor(waiter.monitor, [:flush])
    EditorState.put_mcp_sessions(state, mcp)
  end

  @doc "Notifies any `start_session` waiter once the background `Session` binds."
  @spec on_session_bound(EditorState.t(), String.t(), pid()) :: EditorState.t()
  def on_session_bound(%EditorState{} = state, session_id, session_pid)
      when is_binary(session_id) and is_pid(session_pid) do
    mcp = state.agent_connection.mcp_sessions

    if MCPSessions.owned?(mcp, session_id) do
      monitor = Process.monitor(session_pid)
      {model, thinking} = panel_model_and_thinking(state, session_id)

      {mcp, waiter, entry} =
        MCPSessions.bind_session(mcp, session_id, session_pid, monitor, model, thinking)

      if waiter && entry do
        Process.demonitor(waiter.monitor, [:flush])
        now_ms = System.monotonic_time(:millisecond)

        info =
          format_session_info(entry, state.agent_connection.tasks, now_ms)
          |> Map.put("workspace_root", MingaEditor.MCP.Tools.resolve_workspace_root(state))

        send(waiter.pid, {:mcp_session_ready, waiter.ref, {:ok, info}})
      end

      EditorState.put_mcp_sessions(state, mcp)
    else
      state
    end
  end

  @doc "Notifies any `start_session` waiter if session startup failed."
  @spec on_session_start_failed(EditorState.t(), String.t()) :: EditorState.t()
  def on_session_start_failed(%EditorState{} = state, session_id) when is_binary(session_id) do
    mcp = state.agent_connection.mcp_sessions

    if MCPSessions.owned?(mcp, session_id) do
      {mcp, waiter} = MCPSessions.fail_start(mcp, session_id)

      if waiter do
        Process.demonitor(waiter.monitor, [:flush])
        send(waiter.pid, {:mcp_session_ready, waiter.ref, {:error, :session_start_failed}})
      end

      state
      |> EditorState.put_mcp_sessions(mcp)
      |> cleanup_closed_conversation(session_id, nil)
    else
      state
    end
  end

  @doc "Handles `:agent_session_stopped` events for MCP-owned sessions."
  @spec on_session_stopped(EditorState.t(), String.t(), pid(), term()) :: EditorState.t()
  def on_session_stopped(%EditorState{} = state, session_id, pid, reason)
      when is_binary(session_id) and is_pid(pid) do
    mcp = state.agent_connection.mcp_sessions

    target_id =
      case MCPSessions.session_id_for_pid(mcp, pid) do
        {:ok, id} -> id
        :error -> if MCPSessions.owned?(mcp, session_id), do: session_id, else: nil
      end

    if target_id do
      now_ms = System.monotonic_time(:millisecond)

      {status, message} =
        if reason in [:normal, :shutdown] or match?({:shutdown, _}, reason) do
          {:cancelled, "Session stopped."}
        else
          {:failed, "Session exited before reporting a result."}
        end

      {mcp, entry, settled_turn, waiters} =
        MCPSessions.remove_session(mcp, target_id, status, message, now_ms)

      if entry && entry.monitor do
        Process.demonitor(entry.monitor, [:flush])
      end

      if settled_turn do
        notify_turn_waiters(waiters, settled_turn, state.agent_connection.tasks, now_ms)
      end

      EditorState.put_mcp_sessions(state, mcp)
    else
      state
    end
  end

  @doc "Marks an MCP turn as accepted once the `Session` begins executing its request."
  @spec on_turn_accepted(EditorState.t(), pid(), String.t(), String.t()) :: EditorState.t()
  def on_turn_accepted(%EditorState{} = state, session_pid, turn_handle, request_id)
      when is_pid(session_pid) and is_binary(turn_handle) and is_binary(request_id) do
    mcp =
      MCPSessions.accept_turn(
        state.agent_connection.mcp_sessions,
        session_pid,
        turn_handle,
        request_id
      )

    EditorState.put_mcp_sessions(state, mcp)
  end

  @doc "Settles an MCP turn with its final result and token/cache telemetry, waking all waiters."
  @spec on_turn_completed(
          EditorState.t(),
          pid(),
          String.t(),
          String.t(),
          TaskTurn.result(),
          TaskTurn.mcp_telemetry()
        ) :: EditorState.t()
  def on_turn_completed(
        %EditorState{} = state,
        session_pid,
        turn_handle,
        _request_id,
        result,
        telemetry
      )
      when is_pid(session_pid) and is_binary(turn_handle) do
    now_ms = System.monotonic_time(:millisecond)

    {mcp, settled, waiters} =
      MCPSessions.complete_turn(
        state.agent_connection.mcp_sessions,
        session_pid,
        turn_handle,
        result,
        telemetry,
        now_ms
      )

    state = EditorState.put_mcp_sessions(state, mcp)

    state =
      if settled do
        state = sync_task_status_on_turn_settled(state, session_pid, settled.state)
        notify_turn_waiters(waiters, settled, state.agent_connection.tasks, now_ms)
        state
      else
        state
      end

    state
  end

  @spec sync_task_status_on_turn_settled(EditorState.t(), pid(), MCPSessions.turn_state()) ::
          EditorState.t()
  defp sync_task_status_on_turn_settled(state, session_pid, :done),
    do: TaskWorkflow.observe(state, session_pid, {:status_changed, :idle})

  defp sync_task_status_on_turn_settled(state, session_pid, :cancelled),
    do: TaskWorkflow.observe(state, session_pid, {:status_changed, :stopped})

  defp sync_task_status_on_turn_settled(state, session_pid, :failed),
    do: TaskWorkflow.observe(state, session_pid, {:status_changed, :error})

  defp sync_task_status_on_turn_settled(state, _session_pid, _other), do: state

  @doc "Applies task event observations for MCP metadata sync and immediate `needs_you` wakeups."
  @spec on_task_observed(EditorState.t(), Tasks.t(), pid(), term()) :: EditorState.t()
  def on_task_observed(%EditorState{} = state, before_tasks, session_pid, event)
      when is_pid(session_pid) do
    state = sync_connection_metadata(state, session_pid, event)

    if Tasks.attention(before_tasks, state.agent_connection.tasks, session_pid) == :started do
      on_session_needs_you(state, session_pid)
    else
      state
    end
  end

  @doc "Wakes any waiters watching an MCP turn that just entered `needs_you`."
  @spec on_session_needs_you(EditorState.t(), pid()) :: EditorState.t()
  def on_session_needs_you(%EditorState{} = state, session_pid) when is_pid(session_pid) do
    mcp = state.agent_connection.mcp_sessions

    with {:ok, session_id} <- MCPSessions.session_id_for_pid(mcp, session_pid),
         {:ok, %{active_turn: turn_handle}} when is_binary(turn_handle) <-
           MCPSessions.fetch_session(mcp, session_id),
         {:ok, turn} <- MCPSessions.fetch_turn(mcp, turn_handle) do
      {waiters, mcp} = MCPSessions.pop_waiters_for_turn(mcp, turn_handle)
      now_ms = System.monotonic_time(:millisecond)
      notify_turn_waiters(waiters, turn, state.agent_connection.tasks, now_ms)
      EditorState.put_mcp_sessions(state, mcp)
    else
      _other -> state
    end
  end

  @doc "Handles async `Session` GenServer replies and waiter/session monitor `:DOWN` messages."
  @spec response(EditorState.t(), term()) :: {:handled, EditorState.t()} | :unrelated
  def response(%EditorState{} = state, {:DOWN, ref, :process, pid, reason}) do
    mcp = state.agent_connection.mcp_sessions

    case MCPSessions.handle_monitor_down(mcp, ref, pid) do
      {:turn_waiter, next_mcp} ->
        {:handled, EditorState.put_mcp_sessions(state, next_mcp)}

      {:start_waiter, next_mcp} ->
        {:handled, EditorState.put_mcp_sessions(state, next_mcp)}

      {:pending_waiter, next_mcp} ->
        {:handled, EditorState.put_mcp_sessions(state, next_mcp)}

      :unrelated ->
        handle_session_or_request_down(state, mcp, ref, pid, reason)
    end
  end

  def response(%EditorState{} = state, message) do
    mcp = state.agent_connection.mcp_sessions

    Enum.find_value(mcp.pending_requests, :unrelated, fn {key, req} ->
      case :gen_server.check_response(message, req.request_id) do
        :no_reply -> nil
        reply -> {:handled, settle_pending_request(state, key, req, reply)}
      end
    end)
  end

  # ── Internal Helpers ─────────────────────────────────────────────────────────

  @spec handle_existing_submission(
          EditorState.t(),
          MCPSessions.t(),
          Tasks.t(),
          pid(),
          MCPSessions.turn_record(),
          boolean(),
          integer()
        ) ::
          {{:ok, map()} | {:wait, reference(), map()} | {:error, session_error()},
           EditorState.t()}
  defp handle_existing_submission(state, mcp, tasks, caller_pid, turn, wait?, now_ms) do
    receipt = MCPSessions.format_receipt(turn, tasks, now_ms)
    maybe_wait_for_turn(state, mcp, caller_pid, turn.handle, receipt, wait?)
  end

  @spec start_new_prompt(
          EditorState.t(),
          pid(),
          integer(),
          %{
            session_id: String.t(),
            prompt: String.t(),
            submission_id: String.t(),
            wait?: boolean()
          }
        ) ::
          {{:ok, map()} | {:wait, reference(), map()} | {:error, session_error()},
           EditorState.t()}
  defp start_new_prompt(
         state,
         caller_pid,
         now_ms,
         %{session_id: session_id, prompt: prompt, submission_id: submission_id, wait?: wait?}
       ) do
    mcp = state.agent_connection.mcp_sessions
    tasks = state.agent_connection.tasks

    with {:ok, entry} <- fetch_owned_session(state, mcp, session_id),
         :ok <- check_session_ready_for_prompt(entry, tasks),
         :ok <- check_waiter_cap(mcp, wait?) do
      turn_handle = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      {mcp, turn} = MCPSessions.start_turn(mcp, entry, turn_handle, prompt, submission_id, now_ms)
      req_id = Session.request_mcp_prompt(entry.pid, session_id, prompt, turn_handle)
      req_key = make_ref()

      mcp =
        MCPSessions.put_pending_request(mcp, req_key, %{
          kind: :prompt,
          request_id: req_id,
          session_id: session_id,
          turn_handle: turn_handle
        })

      receipt = MCPSessions.format_receipt(turn, tasks, now_ms)

      if wait? do
        waiter = %{
          ref: make_ref(),
          turn_handle: turn_handle,
          pid: caller_pid,
          monitor: Process.monitor(caller_pid)
        }

        {:ok, mcp} = MCPSessions.add_turn_waiter(mcp, waiter)
        {{:wait, waiter.ref, receipt}, EditorState.put_mcp_sessions(state, mcp)}
      else
        {{:ok, receipt}, EditorState.put_mcp_sessions(state, mcp)}
      end
    else
      {:error, _reason} = error ->
        {error, state}
    end
  end

  @spec maybe_wait_for_turn(
          EditorState.t(),
          MCPSessions.t(),
          pid(),
          String.t(),
          map(),
          boolean()
        ) ::
          {{:ok, map()} | {:wait, reference(), map()} | {:error, :waiter_capacity},
           EditorState.t()}
  defp maybe_wait_for_turn(state, mcp, caller_pid, turn_handle, receipt, true) do
    if receipt["state"] in ["starting", "working"] do
      waiter = %{
        ref: make_ref(),
        turn_handle: turn_handle,
        pid: caller_pid,
        monitor: Process.monitor(caller_pid)
      }

      case MCPSessions.add_turn_waiter(mcp, waiter) do
        {:ok, next_mcp} ->
          {{:wait, waiter.ref, receipt}, EditorState.put_mcp_sessions(state, next_mcp)}

        {:error, :waiter_capacity} ->
          Process.demonitor(waiter.monitor, [:flush])
          {{:error, :waiter_capacity}, state}
      end
    else
      {{:ok, receipt}, state}
    end
  end

  defp maybe_wait_for_turn(state, _mcp, _caller_pid, _turn_handle, receipt, false),
    do: {{:ok, receipt}, state}

  @spec check_session_ready_for_prompt(MCPSessions.session_entry(), Tasks.t()) ::
          :ok | {:error, :session_unavailable | :session_busy}
  defp check_session_ready_for_prompt(entry, tasks) do
    cond do
      not is_pid(entry.pid) or not Process.alive?(entry.pid) ->
        {:error, :session_unavailable}

      not is_nil(entry.active_turn) or session_busy_in_tasks?(tasks, entry.pid) ->
        {:error, :session_busy}

      true ->
        :ok
    end
  end

  @spec check_waiter_cap(MCPSessions.t(), boolean()) :: :ok | {:error, :waiter_capacity}
  defp check_waiter_cap(_mcp, false), do: :ok
  defp check_waiter_cap(mcp, true), do: MCPSessions.check_waiter_capacity(mcp)

  @spec request_turn_cancel(
          EditorState.t(),
          MCPSessions.t(),
          pid(),
          MCPSessions.session_entry(),
          String.t()
        ) :: {{:ok, map()} | {:wait, reference()}, EditorState.t()}
  defp request_turn_cancel(state, mcp, caller_pid, entry, turn_handle) do
    {:ok, turn} = MCPSessions.fetch_turn(mcp, turn_handle)

    if is_pid(entry.pid) and Process.alive?(entry.pid) do
      req_id =
        if is_binary(turn.request_id) do
          Session.request_stop_turn(entry.pid, {entry.session_id, turn.request_id})
        else
          Session.request_abort(entry.pid)
        end

      waiter_ref = make_ref()
      req_key = make_ref()

      mcp =
        MCPSessions.put_pending_request(mcp, req_key, %{
          kind: :cancel,
          request_id: req_id,
          session_id: entry.session_id,
          turn_handle: turn_handle,
          waiter_ref: waiter_ref,
          waiter_pid: caller_pid,
          waiter_monitor: Process.monitor(caller_pid)
        })

      {{:wait, waiter_ref}, EditorState.put_mcp_sessions(state, mcp)}
    else
      now_ms = System.monotonic_time(:millisecond)

      {mcp, settled, waiters} =
        MCPSessions.settle_turn_status(
          mcp,
          turn_handle,
          :cancelled,
          "Session unavailable.",
          now_ms
        )

      if settled do
        notify_turn_waiters(waiters, settled, state.agent_connection.tasks, now_ms)
      end

      {{:ok,
        %{
          "session_id" => entry.session_id,
          "cancelled" => true,
          "turn_handle" => turn_handle,
          "state" => "cancelled"
        }}, EditorState.put_mcp_sessions(state, mcp)}
    end
  end

  @spec request_session_clear(
          EditorState.t(),
          MCPSessions.t(),
          pid(),
          MCPSessions.session_entry()
        ) :: {{:wait, reference()}, EditorState.t()}
  defp request_session_clear(state, mcp, caller_pid, entry) do
    req_id = Session.request_clear_mcp_session(entry.pid, entry.session_id)
    waiter_ref = make_ref()
    req_key = make_ref()

    mcp =
      MCPSessions.put_pending_request(mcp, req_key, %{
        kind: :clear,
        request_id: req_id,
        session_id: entry.session_id,
        waiter_ref: waiter_ref,
        waiter_pid: caller_pid,
        waiter_monitor: Process.monitor(caller_pid)
      })

    {{:wait, waiter_ref}, EditorState.put_mcp_sessions(state, mcp)}
  end

  @spec handle_session_or_request_down(
          EditorState.t(),
          MCPSessions.t(),
          reference(),
          pid(),
          term()
        ) ::
          {:handled, EditorState.t()} | :unrelated
  defp handle_session_or_request_down(state, mcp, ref, pid, reason) do
    case MCPSessions.session_id_for_pid(mcp, pid) do
      {:ok, session_id} ->
        case MCPSessions.fetch_session(mcp, session_id) do
          {:ok, %{monitor: ^ref}} ->
            {:handled, on_session_stopped(state, session_id, pid, reason)}

          _other ->
            check_pending_request_down(state, mcp, {:DOWN, ref, :process, pid, reason})
        end

      :error ->
        check_pending_request_down(state, mcp, {:DOWN, ref, :process, pid, reason})
    end
  end

  @spec check_pending_request_down(EditorState.t(), MCPSessions.t(), term()) ::
          {:handled, EditorState.t()} | :unrelated
  defp check_pending_request_down(state, mcp, message) do
    Enum.find_value(mcp.pending_requests, :unrelated, fn {key, req} ->
      case :gen_server.check_response(message, req.request_id) do
        :no_reply -> nil
        reply -> {:handled, settle_pending_request(state, key, req, reply)}
      end
    end)
  end

  @spec settle_pending_request(
          EditorState.t(),
          reference(),
          MCPSessions.pending_request(),
          term()
        ) ::
          EditorState.t()
  defp settle_pending_request(state, key, %{kind: :prompt, turn_handle: turn_handle}, reply) do
    mcp = MCPSessions.delete_pending_request(state.agent_connection.mcp_sessions, key)
    state = EditorState.put_mcp_sessions(state, mcp)

    case reply do
      {:reply, :ok} ->
        state

      {:reply, {:sent, _queue_target}} ->
        state

      {:reply, {:error, reason}} ->
        settle_prompt_error(state, mcp, turn_handle, reason)

      {:error, _exit_reason} ->
        now_ms = System.monotonic_time(:millisecond)

        {mcp, settled, waiters} =
          MCPSessions.settle_turn_status(
            mcp,
            turn_handle,
            :failed,
            "Agent session exited before accepting the prompt.",
            now_ms
          )

        if settled do
          notify_turn_waiters(waiters, settled, state.agent_connection.tasks, now_ms)
        end

        EditorState.put_mcp_sessions(state, mcp)
    end
  end

  defp settle_pending_request(
         state,
         key,
         %{kind: :cancel, session_id: session_id, turn_handle: turn_handle} = req,
         reply
       ) do
    if is_reference(req.waiter_monitor), do: Process.demonitor(req.waiter_monitor, [:flush])
    mcp = MCPSessions.delete_pending_request(state.agent_connection.mcp_sessions, key)
    now_ms = System.monotonic_time(:millisecond)

    case reply do
      {:reply, :ok} ->
        {mcp, settled, waiters} =
          MCPSessions.settle_turn_status(mcp, turn_handle, :cancelled, "Turn cancelled.", now_ms)

        if settled do
          notify_turn_waiters(waiters, settled, state.agent_connection.tasks, now_ms)
        end

        notify_cancel_caller(req.waiter_pid, req.waiter_ref, %{
          "session_id" => session_id,
          "cancelled" => true,
          "turn_handle" => turn_handle,
          "state" => "cancelled"
        })

        EditorState.put_mcp_sessions(state, mcp)

      {:reply, {:error, :stale_turn}} ->
        settle_stale_cancel(state, mcp, req, now_ms)

      {:reply, {:error, reason}}
      when reason in [:stop_unconfirmed, :effect_reconciliation_failed] ->
        settle_failed_cancel(state, mcp, req, reason, now_ms)

      {:error, _reason} ->
        {mcp, settled, waiters} =
          MCPSessions.settle_turn_status(mcp, turn_handle, :cancelled, "Session stopped.", now_ms)

        if settled do
          notify_turn_waiters(waiters, settled, state.agent_connection.tasks, now_ms)
        end

        notify_cancel_caller(req.waiter_pid, req.waiter_ref, %{
          "session_id" => session_id,
          "cancelled" => true,
          "turn_handle" => turn_handle,
          "state" => "cancelled"
        })

        EditorState.put_mcp_sessions(state, mcp)
    end
  end

  defp settle_pending_request(
         state,
         key,
         %{kind: :clear, session_id: session_id} = req,
         reply
       ) do
    if is_reference(req.waiter_monitor), do: Process.demonitor(req.waiter_monitor, [:flush])
    mcp = MCPSessions.delete_pending_request(state.agent_connection.mcp_sessions, key)

    outcome =
      case reply do
        {:reply, :ok} ->
          {:ok, %{"session_id" => session_id, "cleared" => true}}

        {:reply, {:error, code}} when code in [:session_busy, :provider_turn_unconfirmed] ->
          {:error, code}

        {:reply, {:error, _reason}} ->
          {:error, :session_unavailable}

        {:error, _reason} ->
          {:error, :session_unavailable}
      end

    if is_pid(req.waiter_pid),
      do: send(req.waiter_pid, {:mcp_clear_ready, req.waiter_ref, outcome})

    EditorState.put_mcp_sessions(state, mcp)
  end

  @spec settle_prompt_error(EditorState.t(), MCPSessions.t(), String.t(), term()) ::
          EditorState.t()
  defp settle_prompt_error(state, mcp, turn_handle, reason) do
    now_ms = System.monotonic_time(:millisecond)

    {status, message} =
      if reason in [:task_aborted, :task_stopped] or MCPSessions.cancelling?(mcp, turn_handle) do
        {:cancelled, "Turn cancelled."}
      else
        Minga.Log.warning(:agent, "[MCP.Sessions] prompt refused: #{inspect(reason)}")
        {:failed, prompt_failure_message(reason)}
      end

    {mcp, settled, waiters} =
      MCPSessions.settle_turn_status(mcp, turn_handle, status, message, now_ms)

    if settled do
      notify_turn_waiters(waiters, settled, state.agent_connection.tasks, now_ms)
    end

    EditorState.put_mcp_sessions(state, mcp)
  end

  @spec settle_failed_cancel(
          EditorState.t(),
          MCPSessions.t(),
          map(),
          :stop_unconfirmed | :effect_reconciliation_failed,
          integer()
        ) :: EditorState.t()
  defp settle_failed_cancel(state, mcp, req, reason, now_ms) do
    message = MingaEditor.Agent.ErrorWords.describe(reason)

    {mcp, settled, waiters} =
      MCPSessions.settle_turn_status(mcp, req.turn_handle, :failed, message, now_ms)

    if settled do
      notify_turn_waiters(waiters, settled, state.agent_connection.tasks, now_ms)
    end

    notify_cancel_caller(req.waiter_pid, req.waiter_ref, %{
      "session_id" => req.session_id,
      "cancelled" => false,
      "turn_handle" => req.turn_handle,
      "state" => "failed",
      "message" => message
    })

    EditorState.put_mcp_sessions(state, mcp)
  end

  @spec settle_stale_cancel(EditorState.t(), MCPSessions.t(), map(), integer()) :: EditorState.t()
  defp settle_stale_cancel(state, mcp, req, now_ms) do
    case MCPSessions.fetch_turn(mcp, req.turn_handle) do
      {:ok, %{state: turn_state}} when turn_state in [:starting, :working] ->
        {mcp, settled, waiters} =
          MCPSessions.settle_turn_status(
            mcp,
            req.turn_handle,
            :cancelled,
            "Turn cancelled.",
            now_ms
          )

        if settled do
          notify_turn_waiters(waiters, settled, state.agent_connection.tasks, now_ms)
        end

        notify_cancel_caller(req.waiter_pid, req.waiter_ref, %{
          "session_id" => req.session_id,
          "cancelled" => true,
          "turn_handle" => req.turn_handle,
          "state" => "cancelled"
        })

        EditorState.put_mcp_sessions(state, mcp)

      {:ok, %{state: terminal_state}} ->
        notify_cancel_caller(req.waiter_pid, req.waiter_ref, %{
          "session_id" => req.session_id,
          "cancelled" => false,
          "turn_handle" => req.turn_handle,
          "state" => Atom.to_string(terminal_state)
        })

        EditorState.put_mcp_sessions(state, mcp)

      :error ->
        notify_cancel_caller(req.waiter_pid, req.waiter_ref, %{
          "session_id" => req.session_id,
          "cancelled" => false,
          "turn_handle" => req.turn_handle,
          "state" => "cancelled"
        })

        EditorState.put_mcp_sessions(state, mcp)
    end
  end

  @spec notify_cancel_caller(pid() | nil, reference(), map()) :: :ok
  defp notify_cancel_caller(pid, ref, payload) when is_pid(pid) do
    send(pid, {:mcp_cancel_ready, ref, {:ok, payload}})
    :ok
  end

  defp notify_cancel_caller(_pid, _ref, _payload), do: :ok

  @spec fetch_owned_session(EditorState.t(), MCPSessions.t(), String.t()) ::
          {:ok, MCPSessions.session_entry()} | {:error, :not_found | :not_mcp_session}
  defp fetch_owned_session(state, mcp, session_id) do
    case MCPSessions.fetch_session(mcp, session_id) do
      {:ok, entry} ->
        {:ok, entry}

      :error ->
        if known_non_mcp_session?(state, session_id) do
          {:error, :not_mcp_session}
        else
          {:error, :not_found}
        end
    end
  end

  @spec known_non_mcp_session?(EditorState.t(), String.t()) :: boolean()
  defp known_non_mcp_session?(state, session_id) do
    match?({:ok, _}, Conversations.fetch(state, session_id)) or
      Enum.any?(state.agent_connection.tasks.entries, fn
        {_pid, %Tasks.Entry{task_id: ^session_id}} -> true
        _other -> false
      end)
  end

  @spec session_busy_in_tasks?(Tasks.t(), pid()) :: boolean()
  defp session_busy_in_tasks?(tasks, pid) when is_pid(pid) do
    case Tasks.fetch(tasks, pid) do
      {:ok, entry} -> Tasks.Entry.state(entry) in [:working, :needs_you, :waiting]
      :error -> false
    end
  end

  @spec notify_turn_waiters(
          [MCPSessions.turn_waiter()],
          MCPSessions.turn_record(),
          Tasks.t(),
          integer()
        ) :: :ok
  defp notify_turn_waiters(waiters, turn, tasks, now_ms) do
    receipt = MCPSessions.format_receipt(turn, tasks, now_ms)

    Enum.each(waiters, fn waiter ->
      Process.demonitor(waiter.monitor, [:flush])
      send(waiter.pid, {:mcp_turn_ready, waiter.ref, receipt})
    end)

    :ok
  end

  @spec sync_connection_metadata(EditorState.t(), pid(), term()) :: EditorState.t()
  defp sync_connection_metadata(
         state,
         session_pid,
         {:connection_changed,
          %ConnectionSnapshot{model_selection: %ModelSelection{} = selection}}
       ) do
    model = "#{selection.route.model_provider}:#{selection.route.model_id}"
    thinking = selection.policy.reasoning.effort

    mcp =
      MCPSessions.update_session_metadata(
        state.agent_connection.mcp_sessions,
        session_pid,
        model,
        thinking
      )

    EditorState.put_mcp_sessions(state, mcp)
  end

  defp sync_connection_metadata(state, _session_pid, _event), do: state

  @spec panel_model_and_thinking(EditorState.t(), String.t()) ::
          {String.t() | nil, String.t() | nil}
  defp panel_model_and_thinking(state, session_id) do
    case Conversations.fetch(state, session_id) do
      {:ok, %Conversation{ui: %{panel: panel}}} ->
        model = if panel.model_name in [nil, "", "unknown"], do: nil, else: panel.model_name
        {model, panel.thinking_level}

      :error ->
        {nil, nil}
    end
  end

  @spec cleanup_closed_conversation(EditorState.t(), String.t(), pid() | nil) :: EditorState.t()
  defp cleanup_closed_conversation(state, session_id, session_pid) do
    state =
      if is_pid(session_pid) do
        TaskWorkflow.stopped(state, session_pid)
      else
        state
      end

    case Windows.find_conversation(state.workspace.windows, session_id) do
      nil ->
        state
        |> MingaEditor.Agent.DraftWorkflow.flush_held_image_attaches(session_id, :not_ready)
        |> Conversations.close(session_id)

      _shown ->
        state
    end
  end

  @spec list_ui_sessions(EditorState.t(), MCPSessions.t(), Tasks.t(), integer()) :: [map()]
  defp list_ui_sessions(state, mcp, tasks, now_ms) do
    state.conversations
    |> Map.values()
    |> Enum.reject(fn %Conversation{id: id} -> MCPSessions.owned?(mcp, id) end)
    |> Enum.sort_by(& &1.opened_order)
    |> Enum.map(&format_ui_conversation(&1, tasks, now_ms))
  end

  @spec format_ui_conversation(Conversation.t(), Tasks.t(), integer()) :: map()
  defp format_ui_conversation(%Conversation{} = conv, tasks, now_ms) do
    {task_state, needs_you} =
      case conv.session && Tasks.fetch(tasks, conv.session) do
        {:ok, entry} ->
          raw_state = Tasks.Entry.state(entry) || :idle

          ny =
            if raw_state == :needs_you,
              do: MCPSessions.needs_you_payload(entry, now_ms),
              else: nil

          {Atom.to_string(raw_state), ny}

        _other ->
          {Atom.to_string(conv.status || :idle), nil}
      end

    model =
      case conv.ui.panel.model_name do
        m when is_binary(m) and m not in ["", "unknown"] -> m
        _other -> nil
      end

    %{
      "session_id" => conv.id,
      "owner" => "ui",
      "label" => nil,
      "model" => model,
      "thinking" => conv.ui.panel.thinking_level,
      "state" => task_state,
      "active_turn_handle" => nil,
      "needs_you" => needs_you
    }
  end

  @spec format_session_info(MCPSessions.session_entry(), Tasks.t(), integer()) :: map()
  defp format_session_info(entry, tasks, now_ms) do
    {session_state, needs_you} = mcp_session_state(entry, tasks, now_ms)

    %{
      "session_id" => entry.session_id,
      "owner" => "mcp",
      "label" => entry.label,
      "model" => entry.model,
      "thinking" => entry.thinking,
      "state" => session_state,
      "active_turn_handle" => entry.active_turn,
      "needs_you" => needs_you
    }
  end

  @spec mcp_session_state(MCPSessions.session_entry(), Tasks.t(), integer()) ::
          {String.t(), map() | nil}
  defp mcp_session_state(%{status: :starting}, _tasks, _now_ms), do: {"starting", nil}

  defp mcp_session_state(%{pid: pid, active_turn: active_turn}, tasks, now_ms) when is_pid(pid) do
    case Tasks.fetch(tasks, pid) do
      {:ok, entry} ->
        case Tasks.Entry.state(entry) do
          :needs_you -> {"needs_you", MCPSessions.needs_you_payload(entry, now_ms)}
          :working -> {"working", nil}
          :waiting -> {"waiting", nil}
          :failed -> {"failed", nil}
          :stopped -> {"stopped", nil}
          :done when is_binary(active_turn) -> {"working", nil}
          _idle_or_done -> {"idle", nil}
        end

      :error ->
        if is_binary(active_turn), do: {"working", nil}, else: {"idle", nil}
    end
  end

  defp mcp_session_state(_entry, _tasks, _now_ms), do: {"idle", nil}

  @spec prompt_failure_message(term()) :: String.t()
  defp prompt_failure_message(:credentials_not_configured),
    do: "Agent model credentials are not configured."

  defp prompt_failure_message(:credentials_pending),
    do: "Agent credentials are still initializing."

  defp prompt_failure_message(:provider_not_ready),
    do: "Agent model provider is not ready."

  defp prompt_failure_message(:task_session_busy),
    do: "Session already has an active turn."

  defp prompt_failure_message(:read_only),
    do: "Session working folder is read-only."

  defp prompt_failure_message(_reason),
    do: "Session refused the prompt."

  @spec maybe_put(keyword(), atom(), term()) :: keyword()
  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)
end
