defmodule Minga.Buffer.CancellationGate do
  @moduledoc """
  Lock-free cancellation gates checked synchronously by buffer mutations and retries.

  Turn stop (`Cmd-.`) and reject-save confirmation (`SPC a d` `y` and `SPC a u` `y`) must stop edits immediately when the user acts, before asynchronous `Session` or `Buffer` mailbox round-trips complete. Each active turn gets a shared `:atomics` flag in ETS that callers flip at press time, and each active reject-save registers a token in a bag table for `{buffer_pid, task_id}` until the save-reject decision finishes.
  """

  alias Minga.Buffer.Author
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation.Admission

  require Author

  @turn_table :minga_cancellation_turns
  @reject_table :minga_cancellation_rejects

  @type turn_target :: {String.t(), String.t()}
  @type reject_token :: {pid(), [Author.id()], reference()}

  @doc "Ensures the cancellation gate ETS tables exist."
  @spec init() :: :ok
  def init do
    ensure_table(@turn_table, [
      :named_table,
      :public,
      :set,
      {:read_concurrency, true},
      {:write_concurrency, true}
    ])

    ensure_table(@reject_table, [
      :named_table,
      :public,
      :bag,
      {:read_concurrency, true},
      {:write_concurrency, true}
    ])

    :ok
  end

  @doc "Synchronizes ETS turn-gate entries for a session's active turn target transition."
  @spec sync_turn(pid(), String.t(), turn_target() | nil, turn_target() | nil) ::
          :atomics.atomics_ref() | nil
  def sync_turn(session_pid, session_id, prev_target, next_target)
      when is_pid(session_pid) and is_binary(session_id) do
    init()

    case next_target do
      {^session_id, _request_id} = target ->
        gate = ensure_turn_gate(session_pid, session_id, target)
        :ets.insert(@turn_table, {{:session_pid, session_pid}, {target, gate}})
        :ets.insert(@turn_table, {{:task_turn, session_id}, {target, gate}})
        gate

      nil ->
        clear_inactive_turn(session_pid, session_id, prev_target)
        nil
    end
  end

  @doc "Ensures and returns the `:atomics` stop gate for an active `{session_id, request_id}` turn."
  @spec ensure_turn_gate(pid(), String.t(), turn_target()) :: :atomics.atomics_ref()
  def ensure_turn_gate(session_pid, session_id, {session_id, _request_id} = target)
      when is_pid(session_pid) and is_binary(session_id) do
    init()

    gate =
      case :ets.lookup(@turn_table, {:turn, target}) do
        [{{:turn, ^target}, existing}] ->
          existing

        [] ->
          fresh = :atomics.new(1, [])

          if :ets.insert_new(@turn_table, {{:turn, target}, fresh}) do
            fresh
          else
            [{{:turn, ^target}, existing}] = :ets.lookup(@turn_table, {:turn, target})
            existing
          end
      end

    :ets.insert(@turn_table, {{:session_pid, session_pid}, {target, gate}})
    :ets.insert(@turn_table, {{:task_turn, session_id}, {target, gate}})
    gate
  end

  @doc "Removes a terminating session's ETS turn-gate entries."
  @spec retire_session(pid(), String.t(), turn_target() | nil) :: :ok
  def retire_session(session_pid, session_id, active_target)
      when is_pid(session_pid) and is_binary(session_id) do
    if :ets.whereis(@turn_table) != :undefined do
      :ets.delete(@turn_table, {:session_pid, session_pid})

      case :ets.lookup(@turn_table, {:task_turn, session_id}) do
        [{{:task_turn, ^session_id}, {target, _gate}}] ->
          :ets.delete(@turn_table, {:task_turn, session_id})
          :ets.delete(@turn_table, {:turn, target})

        [] ->
          :ok
      end

      if active_target, do: :ets.delete(@turn_table, {:turn, active_target})
    end

    :ok
  end

  @doc "Marks the turn stop gate cancelled synchronously for a `{session_id, request_id}` target."
  @spec cancel_turn(GenServer.server(), term()) :: :ok
  def cancel_turn(session, {session_id, request_id} = target)
      when is_binary(session_id) and is_binary(request_id) do
    if :ets.whereis(@turn_table) != :undefined do
      case :ets.lookup(@turn_table, {:turn, target}) do
        [{{:turn, ^target}, gate}] -> :atomics.put(gate, 1, 1)
        [] -> :ok
      end

      with pid when is_pid(pid) <- local_pid(session),
           [{{:session_pid, ^pid}, {^target, gate}}] <-
             :ets.lookup(@turn_table, {:session_pid, pid}) do
        :atomics.put(gate, 1, 1)
      else
        _ -> :ok
      end
    end

    :ok
  end

  def cancel_turn(_session, _target), do: :ok

  @doc "Marks the active turn stop gate cancelled synchronously for a session server."
  @spec cancel_session(GenServer.server()) :: :ok
  def cancel_session(session) do
    if :ets.whereis(@turn_table) != :undefined do
      with pid when is_pid(pid) <- local_pid(session),
           [{{:session_pid, ^pid}, {_target, gate}}] <-
             :ets.lookup(@turn_table, {:session_pid, pid}) do
        :atomics.put(gate, 1, 1)
      else
        _ -> :ok
      end
    end

    :ok
  end

  @doc "Marks the active turn stop gate cancelled synchronously for a session ID."
  @spec cancel_for_id(GenServer.server(), String.t()) :: :ok
  def cancel_for_id(session, expected_session_id) when is_binary(expected_session_id) do
    if :ets.whereis(@turn_table) != :undefined do
      case :ets.lookup(@turn_table, {:task_turn, expected_session_id}) do
        [{{:task_turn, ^expected_session_id}, {_target, gate}}] -> :atomics.put(gate, 1, 1)
        [] -> :ok
      end

      with pid when is_pid(pid) <- local_pid(session),
           [{{:session_pid, ^pid}, {{^expected_session_id, _request_id}, gate}}] <-
             :ets.lookup(@turn_table, {:session_pid, pid}) do
        :atomics.put(gate, 1, 1)
      else
        _ -> :ok
      end
    end

    :ok
  end

  @doc "Acquires a confirmation-time reject-save token blocking `task_ids` edits on `buffer`."
  @spec begin_reject_save(pid(), [Author.id()]) :: reject_token()
  def begin_reject_save(buffer, task_ids) when is_pid(buffer) and is_list(task_ids) do
    ids =
      task_ids
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    ref = make_ref()

    if ids != [] do
      init()

      Enum.each(ids, fn task_id ->
        :ets.insert(@reject_table, {{:reject_save, buffer, task_id}, ref})
      end)
    end

    {buffer, ids, ref}
  end

  @doc "Releases a previously acquired confirmation-time reject-save token."
  @spec end_reject_save(reject_token() | nil) :: :ok
  def end_reject_save(nil), do: :ok
  def end_reject_save({_buffer, [], _ref}), do: :ok

  def end_reject_save({buffer, ids, ref}) when is_pid(buffer) and is_list(ids) do
    if :ets.whereis(@reject_table) != :undefined do
      Enum.each(ids, fn task_id ->
        :ets.delete_object(@reject_table, {{:reject_save, buffer, task_id}, ref})
      end)
    end

    :ok
  end

  @doc "Returns true when the given `:atomics` stop reference has been cancelled."
  @spec cancelled_ref?(:atomics.atomics_ref() | nil) :: boolean()
  def cancelled_ref?(nil), do: false
  def cancelled_ref?(ref), do: :atomics.get(ref, 1) == 1

  @doc "Resolves the turn-stop `:atomics` gate for a buffer mutation or parked wait."
  @spec gate_for(EditSource.undo_source(), Admission.t() | nil) :: :atomics.atomics_ref() | nil
  def gate_for(source, %Admission{turn_gate: nil, session: session}) when is_pid(session) do
    if node(session) == node() do
      session_turn_gate(session) || task_turn_gate(source)
    else
      task_turn_gate(source)
    end
  end

  def gate_for(source, %Admission{turn_gate: nil}), do: task_turn_gate(source)
  def gate_for(_source, %Admission{turn_gate: gate}), do: gate
  def gate_for(source, _admission), do: task_turn_gate(source)

  @doc "Checks whether a buffer mutation for `source` and `admission` is cancelled by stop or reject-save."
  @spec check_mutation(pid(), EditSource.undo_source(), Admission.t() | nil) ::
          :ok | {:error, :stopped}
  def check_mutation(buffer, source, admission) when is_pid(buffer) do
    cond do
      admission_sealed?(admission) -> {:error, :stopped}
      cancelled_ref?(gate_for(source, admission)) -> {:error, :stopped}
      reject_save_active?(buffer, source) -> {:error, :stopped}
      true -> :ok
    end
  end

  @doc "Returns true when a parked wait has been cancelled by stop press or reject-save confirmation."
  @spec wait_cancelled?(pid(), map()) :: boolean()
  def wait_cancelled?(buffer, wait) when is_pid(buffer) and is_map(wait) do
    {_target, admission} = Map.get(wait, :checked, {nil, nil})

    cancelled_ref?(Map.get(wait, :turn_gate)) or
      check_mutation(buffer, wait.source, admission) != :ok
  end

  @spec clear_inactive_turn(pid(), String.t(), turn_target() | nil) :: :ok
  defp clear_inactive_turn(session_pid, session_id, prev_target) do
    :ets.delete(@turn_table, {:session_pid, session_pid})
    clear_turn_target(session_id, prev_target)
  end

  @spec clear_turn_target(String.t(), turn_target() | nil) :: :ok
  defp clear_turn_target(_session_id, nil), do: :ok

  defp clear_turn_target(session_id, prev_target) do
    case :ets.lookup(@turn_table, {:turn, prev_target}) do
      [{{:turn, ^prev_target}, gate}] ->
        if :atomics.get(gate, 1) == 0 do
          :ets.delete(@turn_table, {:turn, prev_target})
          delete_matching_task_turn(session_id, prev_target)
        end

      [] ->
        delete_matching_task_turn(session_id, prev_target)
    end

    :ok
  end

  @spec delete_matching_task_turn(String.t(), turn_target()) :: :ok
  defp delete_matching_task_turn(session_id, target) do
    case :ets.lookup(@turn_table, {:task_turn, session_id}) do
      [{{:task_turn, ^session_id}, {^target, _gate}}] ->
        :ets.delete(@turn_table, {:task_turn, session_id})

      _ ->
        :ok
    end

    :ok
  end

  @spec session_turn_gate(pid()) :: :atomics.atomics_ref() | nil
  defp session_turn_gate(session_pid) do
    if :ets.whereis(@turn_table) != :undefined do
      case :ets.lookup(@turn_table, {:session_pid, session_pid}) do
        [{{:session_pid, ^session_pid}, {_target, gate}}] -> gate
        [] -> nil
      end
    end
  end

  @spec task_turn_gate(EditSource.undo_source()) :: :atomics.atomics_ref() | nil
  defp task_turn_gate(source) when Author.is_key(source) do
    if :ets.whereis(@turn_table) != :undefined do
      task_id = elem(source, 1)

      case :ets.lookup(@turn_table, {:task_turn, task_id}) do
        [{{:task_turn, ^task_id}, {_target, gate}}] -> gate
        [] -> nil
      end
    end
  end

  defp task_turn_gate(_source), do: nil

  @spec admission_sealed?(Admission.t() | nil) :: boolean()
  defp admission_sealed?(%Admission{gate: gate}), do: :atomics.get(gate, 1) == 2
  defp admission_sealed?(nil), do: false

  @spec reject_save_active?(pid(), EditSource.undo_source()) :: boolean()
  defp reject_save_active?(buffer, source) when Author.is_key(source) do
    :ets.whereis(@reject_table) != :undefined and
      :ets.member(@reject_table, {:reject_save, buffer, elem(source, 1)})
  end

  defp reject_save_active?(_buffer, _source), do: false

  @spec local_pid(GenServer.server()) :: pid() | nil
  defp local_pid(pid) when is_pid(pid) and node(pid) == node(), do: pid
  defp local_pid(pid) when is_pid(pid), do: nil

  defp local_pid(server) do
    case GenServer.whereis(server) do
      pid when is_pid(pid) and node(pid) == node() -> pid
      _ -> nil
    end
  end

  @spec ensure_table(atom(), [term()]) :: :ok
  defp ensure_table(name, opts) do
    if :ets.whereis(name) == :undefined do
      try do
        :ets.new(name, opts)
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end
end
