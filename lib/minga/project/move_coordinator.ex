defmodule Minga.Project.MoveCoordinator do
  @moduledoc """
  Coordinates per-destination claims, adoptions, and rollbacks for project moves.

  When one chat creates and publishes a project directory before its `Session` finishes committing, another chat can adopt that directory through the existing-project path while the first chat is still validating. Serializing short publish, claim, adoption, and rollback transitions per canonical destination path ensures a refused move never deletes a directory or `.git` repository that another chat has claimed or adopted.
  """

  use GenServer

  alias Minga.Core.FileIdentity

  @typedoc "A claim token tied to the coordinator instance that granted the lock."
  @type claim :: {pid(), reference()}

  @typep lock_waiter :: {GenServer.from(), reference(), pid(), reference()}

  @typep entry :: %{
           locked_by: reference() | nil,
           locked_monitor: reference() | nil,
           lock_waiters: :queue.queue(lock_waiter()),
           identity: FileIdentity.t() | nil,
           claims: MapSet.t(reference()),
           adopted?: boolean()
         }

  @typep monitor_info ::
           {:lock, String.t(), reference()}
           | {:waiter, String.t(), reference()}
           | {:claim, String.t(), reference()}

  @typep state :: %{
           destinations: %{String.t() => entry()},
           monitors: %{reference() => monitor_info()}
         }

  @doc "Starts the move destination coordinator."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, :ok, name: name)
  end

  @doc "Runs `fun` while holding the per-destination serialization lock for `canonical`."
  @spec with_lock(
          String.t(),
          (-> result) | (pid() | nil -> result),
          GenServer.server(),
          timeout()
        ) ::
          result
        when result: var
  def with_lock(canonical, fun, server \\ __MODULE__, timeout \\ 30_000)
      when is_binary(canonical) and (is_function(fun, 0) or is_function(fun, 1)) do
    case resolve_server(server) do
      coord_pid when is_pid(coord_pid) ->
        lock_ref = make_ref()

        try do
          :ok = GenServer.call(coord_pid, {:acquire_lock, canonical, lock_ref, self()}, timeout)
        catch
          :exit, reason ->
            GenServer.cast(coord_pid, {:cancel_lock, canonical, lock_ref})
            :erlang.raise(:exit, reason, __STACKTRACE__)
        end

        try do
          invoke_locked(fun, coord_pid)
        after
          release_lock(coord_pid, canonical, lock_ref)
        end

      nil ->
        invoke_locked(fun, nil)
    end
  end

  @doc "Records a claim on a newly published destination on the exact granting coordinator."
  @spec record_created_claim(String.t(), FileIdentity.t() | nil, pid(), GenServer.server() | nil) ::
          claim() | nil
  def record_created_claim(canonical, identity, pid \\ self(), server \\ __MODULE__)

  def record_created_claim(_canonical, _identity, _pid, nil), do: nil

  def record_created_claim(canonical, identity, pid, server)
      when is_binary(canonical) and is_pid(pid) do
    with coord_pid when is_pid(coord_pid) <- resolve_server(server),
         claim_ref when is_reference(claim_ref) <-
           safe_claim_call(coord_pid, canonical, identity, pid) do
      {coord_pid, claim_ref}
    else
      _unavailable -> nil
    end
  end

  @doc "Records `canonical` as adopted while already holding its lock, returning `:ok` only when confirmed."
  @spec record_adopted(String.t(), claim() | reference() | nil, GenServer.server() | nil) ::
          :ok | {:error, :coordinator_unavailable | :missing_directory}
  def record_adopted(canonical, claim \\ nil, server \\ __MODULE__)
  def record_adopted(_canonical, _claim, nil), do: {:error, :coordinator_unavailable}

  def record_adopted(canonical, claim, server) when is_binary(canonical) do
    do_record_adopted(canonical, claim, server)
  end

  @doc "Marks `canonical` as adopted under its per-destination lock, returning `:ok` only when confirmed."
  @spec confirm_adopted(
          String.t(),
          claim() | reference() | nil,
          GenServer.server(),
          timeout()
        ) :: :ok | {:error, :coordinator_unavailable | :missing_directory}
  def confirm_adopted(canonical, claim \\ nil, server \\ __MODULE__, timeout \\ 30_000)
      when is_binary(canonical) do
    case resolve_server(server) do
      coord_pid when is_pid(coord_pid) ->
        with_lock(
          canonical,
          fn
            locked_pid when is_pid(locked_pid) ->
              do_record_adopted(canonical, claim, locked_pid, timeout)

            nil ->
              {:error, :coordinator_unavailable}
          end,
          coord_pid,
          timeout
        )

      nil ->
        {:error, :coordinator_unavailable}
    end
  catch
    :exit, _reason -> {:error, :coordinator_unavailable}
  end

  @doc "Claims an existing destination path under its per-destination lock."
  @spec claim_existing(String.t(), pid(), GenServer.server()) :: claim() | nil
  def claim_existing(canonical, pid \\ self(), server \\ __MODULE__)
      when is_binary(canonical) and is_pid(pid) do
    with_lock(
      canonical,
      fn coord_pid ->
        if is_pid(coord_pid) do
          record_created_claim(canonical, dir_identity(canonical), pid, coord_pid)
        else
          nil
        end
      end,
      server
    )
  catch
    :exit, _reason -> nil
  end

  @doc "Marks `canonical` as adopted and releases `claim` if provided."
  @spec mark_adopted(String.t(), claim() | reference() | nil, GenServer.server()) :: :ok
  def mark_adopted(canonical, claim \\ nil, server \\ __MODULE__)

  def mark_adopted(canonical, {coord_pid, claim_ref}, server)
      when is_binary(canonical) and is_pid(coord_pid) and is_reference(claim_ref) do
    _ = mark_adopted_on(coord_pid, canonical, claim_ref)

    case resolve_server(server) do
      current_pid when is_pid(current_pid) and current_pid != coord_pid ->
        _ = mark_adopted_on(current_pid, canonical, nil)

      _same_or_unavailable ->
        :ok
    end

    :ok
  end

  def mark_adopted(canonical, claim_ref, server) when is_binary(canonical) do
    case resolve_server(server) do
      coord_pid when is_pid(coord_pid) -> mark_adopted_on(coord_pid, canonical, claim_ref)
      nil -> :ok
    end
  end

  @doc "Releases an active destination claim without removing anything on disk."
  @spec release_claim(String.t(), claim() | reference() | nil, GenServer.server()) :: :ok
  def release_claim(canonical, claim, server \\ __MODULE__)
  def release_claim(_canonical, nil, _server), do: :ok

  def release_claim(canonical, {coord_pid, claim_ref}, _server)
      when is_binary(canonical) and is_pid(coord_pid) and is_reference(claim_ref) do
    do_release_claim(canonical, claim_ref, coord_pid)
  end

  def release_claim(canonical, claim_ref, server)
      when is_binary(canonical) and is_reference(claim_ref) do
    do_release_claim(canonical, claim_ref, server)
  end

  @doc "Runs `rollback_fn` inside the granting coordinator under `canonical`'s lock only if `claim` is live and unadopted."
  @spec rollback_if_unadopted(
          String.t(),
          claim() | reference() | nil,
          FileIdentity.t() | nil,
          (-> term()),
          GenServer.server()
        ) :: :rolled_back | :retained
  def rollback_if_unadopted(canonical, claim, identity, rollback_fn, server \\ __MODULE__)
  def rollback_if_unadopted(_canonical, nil, _identity, _rollback_fn, _server), do: :retained

  def rollback_if_unadopted(canonical, {coord_pid, claim_ref}, identity, rollback_fn, _server)
      when is_binary(canonical) and is_pid(coord_pid) and is_reference(claim_ref) and
             is_function(rollback_fn, 0) do
    do_rollback_if_unadopted(canonical, claim_ref, identity, rollback_fn, coord_pid)
  end

  def rollback_if_unadopted(canonical, claim_ref, identity, rollback_fn, server)
      when is_binary(canonical) and is_reference(claim_ref) and is_function(rollback_fn, 0) do
    do_rollback_if_unadopted(canonical, claim_ref, identity, rollback_fn, server)
  end

  @impl true
  @spec init(:ok) :: {:ok, state()}
  def init(:ok) do
    {:ok, %{destinations: %{}, monitors: %{}}}
  end

  @impl true
  @spec handle_call(term(), GenServer.from(), state()) ::
          {:reply, term(), state()} | {:noreply, state()}
  def handle_call({:acquire_lock, canonical, lock_ref, pid}, from, state) do
    entry = Map.get(state.destinations, canonical, empty_entry())

    if is_nil(entry.locked_by) do
      mon_ref = Process.monitor(pid)
      updated = %{entry | locked_by: lock_ref, locked_monitor: mon_ref}

      {:reply, :ok,
       %{
         state
         | destinations: Map.put(state.destinations, canonical, updated),
           monitors: Map.put(state.monitors, mon_ref, {:lock, canonical, lock_ref})
       }}
    else
      mon_ref = Process.monitor(pid)
      waiters = :queue.in({from, lock_ref, pid, mon_ref}, entry.lock_waiters)
      updated = %{entry | lock_waiters: waiters}

      {:noreply,
       %{
         state
         | destinations: Map.put(state.destinations, canonical, updated),
           monitors: Map.put(state.monitors, mon_ref, {:waiter, canonical, lock_ref})
       }}
    end
  end

  def handle_call({:release_lock, canonical, lock_ref}, _from, state) do
    {:reply, :ok, do_release_lock(state, canonical, lock_ref)}
  end

  def handle_call({:claim, canonical, identity, pid}, _from, state) do
    entry =
      state.destinations
      |> Map.get(canonical, empty_entry())
      |> sync_identity(identity)

    claim_ref = make_ref()
    mon_ref = Process.monitor(pid)

    updated = %{
      entry
      | identity: identity || entry.identity,
        claims: MapSet.put(entry.claims, claim_ref)
    }

    {:reply, claim_ref,
     %{
       state
       | destinations: Map.put(state.destinations, canonical, updated),
         monitors: Map.put(state.monitors, mon_ref, {:claim, canonical, claim_ref})
     }}
  end

  def handle_call({:mark_adopted, canonical, identity, claim_ref}, _from, state)
      when is_tuple(identity) do
    entry =
      state.destinations
      |> Map.get(canonical, empty_entry())
      |> sync_identity(identity)

    {updated_claims, monitors} = drop_claim(entry.claims, state.monitors, canonical, claim_ref)

    updated = %{
      entry
      | identity: identity,
        claims: updated_claims,
        adopted?: true
    }

    {:reply, :ok,
     %{
       state
       | destinations: Map.put(state.destinations, canonical, updated),
         monitors: monitors
     }}
  end

  def handle_call({:mark_adopted, canonical, _missing_identity, claim_ref}, _from, state) do
    next_state =
      case Map.get(state.destinations, canonical) do
        nil ->
          state

        entry ->
          {updated_claims, monitors} =
            drop_claim(entry.claims, state.monitors, canonical, claim_ref)

          updated = %{entry | claims: updated_claims}
          put_or_prune_entry(%{state | monitors: monitors}, canonical, updated)
      end

    {:reply, {:error, :missing_directory}, next_state}
  end

  def handle_call({:release_claim, canonical, claim_ref}, _from, state) do
    case Map.get(state.destinations, canonical) do
      nil ->
        {:reply, :ok, state}

      entry ->
        {updated_claims, monitors} =
          drop_claim(entry.claims, state.monitors, canonical, claim_ref)

        updated = %{entry | claims: updated_claims}
        {:reply, :ok, put_or_prune_entry(%{state | monitors: monitors}, canonical, updated)}
    end
  end

  def handle_call(
        {:execute_rollback, canonical, claim_ref, current_identity, expected_identity,
         rollback_fn},
        _from,
        state
      ) do
    case Map.get(state.destinations, canonical) do
      nil ->
        {:reply, :retained, state}

      entry ->
        has_claim? = is_reference(claim_ref) and MapSet.member?(entry.claims, claim_ref)

        {updated_claims, monitors} =
          drop_claim(entry.claims, state.monitors, canonical, claim_ref)

        updated = %{entry | claims: updated_claims}

        can_rollback? =
          has_claim? and MapSet.size(updated_claims) == 0 and not updated.adopted? and
            is_tuple(expected_identity) and current_identity == expected_identity

        next_entry =
          if can_rollback? do
            _ = safe_run_rollback(rollback_fn)
            %{updated | identity: nil, adopted?: false}
          else
            updated
          end

        next_state = put_or_prune_entry(%{state | monitors: monitors}, canonical, next_entry)
        {:reply, if(can_rollback?, do: :rolled_back, else: :retained), next_state}
    end
  end

  @impl true
  @spec handle_cast(term(), state()) :: {:noreply, state()}
  def handle_cast({:cancel_lock, canonical, lock_ref}, state) do
    case Map.get(state.destinations, canonical) do
      %{locked_by: ^lock_ref} ->
        {:noreply, do_release_lock(state, canonical, lock_ref)}

      _other ->
        {:noreply, drop_waiter(state, canonical, lock_ref)}
    end
  end

  @impl true
  @spec handle_info(term(), state()) :: {:noreply, state()}
  def handle_info({:DOWN, mon_ref, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, mon_ref) do
      {nil, monitors} ->
        {:noreply, %{state | monitors: monitors}}

      {{:lock, canonical, lock_ref}, monitors} ->
        {:noreply, do_release_lock(%{state | monitors: monitors}, canonical, lock_ref)}

      {{:waiter, canonical, lock_ref}, monitors} ->
        {:noreply, drop_waiter(%{state | monitors: monitors}, canonical, lock_ref)}

      {{:claim, canonical, claim_ref}, monitors} ->
        {:noreply, drop_down_claim(%{state | monitors: monitors}, canonical, claim_ref)}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @spec empty_entry() :: entry()
  defp empty_entry do
    %{
      locked_by: nil,
      locked_monitor: nil,
      lock_waiters: :queue.new(),
      identity: nil,
      claims: MapSet.new(),
      adopted?: false
    }
  end

  @spec sync_identity(entry(), FileIdentity.t() | nil) :: entry()
  defp sync_identity(%{identity: existing} = entry, identity)
       when is_tuple(existing) and is_tuple(identity) and existing != identity do
    %{entry | identity: identity, claims: MapSet.new(), adopted?: false}
  end

  defp sync_identity(entry, _identity), do: entry

  @spec release_lock(GenServer.server(), String.t(), reference()) :: :ok
  defp release_lock(server, canonical, lock_ref) do
    GenServer.call(server, {:release_lock, canonical, lock_ref}, 30_000)
  catch
    :exit, _reason -> :ok
  end

  @spec do_release_lock(state(), String.t(), reference()) :: state()
  defp do_release_lock(state, canonical, lock_ref) do
    case Map.get(state.destinations, canonical) do
      %{locked_by: ^lock_ref} = entry ->
        monitors = demonitor_ref(state.monitors, entry.locked_monitor)
        grant_next_lock(%{state | monitors: monitors}, canonical, entry)

      _other ->
        state
    end
  end

  @spec grant_next_lock(state(), String.t(), entry()) :: state()
  defp grant_next_lock(state, canonical, entry) do
    case :queue.out(entry.lock_waiters) do
      {:empty, waiters} ->
        updated = %{entry | locked_by: nil, locked_monitor: nil, lock_waiters: waiters}
        put_or_prune_entry(state, canonical, updated)

      {{:value, {from, next_ref, _pid, mon_ref}}, waiters} ->
        GenServer.reply(from, :ok)
        updated = %{entry | locked_by: next_ref, locked_monitor: mon_ref, lock_waiters: waiters}

        %{
          state
          | destinations: Map.put(state.destinations, canonical, updated),
            monitors: Map.put(state.monitors, mon_ref, {:lock, canonical, next_ref})
        }
    end
  end

  @spec drop_waiter(state(), String.t(), reference()) :: state()
  defp drop_waiter(state, canonical, lock_ref) do
    case Map.get(state.destinations, canonical) do
      nil ->
        state

      entry ->
        {removed, remaining} =
          entry.lock_waiters
          |> :queue.to_list()
          |> Enum.split_with(fn {_from, ref, _pid, _mon} -> ref == lock_ref end)

        monitors =
          Enum.reduce(removed, state.monitors, fn {_from, _ref, _pid, mon_ref}, acc ->
            demonitor_ref(acc, mon_ref)
          end)

        put_or_prune_entry(
          %{state | monitors: monitors},
          canonical,
          %{entry | lock_waiters: :queue.from_list(remaining)}
        )
    end
  end

  @spec drop_down_claim(state(), String.t(), reference()) :: state()
  defp drop_down_claim(state, canonical, claim_ref) do
    case Map.get(state.destinations, canonical) do
      nil ->
        state

      entry ->
        updated = %{entry | claims: MapSet.delete(entry.claims, claim_ref)}
        put_or_prune_entry(state, canonical, updated)
    end
  end

  @spec drop_claim(MapSet.t(reference()), map(), String.t(), reference() | nil) ::
          {MapSet.t(reference()), map()}
  defp drop_claim(claims, monitors, _canonical, nil), do: {claims, monitors}

  defp drop_claim(claims, monitors, canonical, claim_ref) do
    monitors =
      case Enum.find(monitors, fn {_mon_ref, info} ->
             info == {:claim, canonical, claim_ref}
           end) do
        {mon_ref, _info} -> demonitor_ref(monitors, mon_ref)
        nil -> monitors
      end

    {MapSet.delete(claims, claim_ref), monitors}
  end

  @spec demonitor_ref(map(), reference() | nil) :: map()
  defp demonitor_ref(monitors, nil), do: monitors

  defp demonitor_ref(monitors, mon_ref) do
    Process.demonitor(mon_ref, [:flush])
    Map.delete(monitors, mon_ref)
  end

  @spec put_or_prune_entry(state(), String.t(), entry()) :: state()
  defp put_or_prune_entry(state, canonical, entry) do
    empty? =
      is_nil(entry.locked_by) and :queue.is_empty(entry.lock_waiters) and
        MapSet.size(entry.claims) == 0 and not entry.adopted?

    destinations =
      if empty?,
        do: Map.delete(state.destinations, canonical),
        else: Map.put(state.destinations, canonical, entry)

    %{state | destinations: destinations}
  end

  @spec safe_run_rollback((-> term())) :: :ok
  defp safe_run_rollback(rollback_fn) do
    _ = rollback_fn.()
    :ok
  rescue
    _exception -> :ok
  catch
    _kind, _reason -> :ok
  end

  @spec dir_identity(String.t()) :: FileIdentity.t() | nil
  defp dir_identity(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory} = stat} -> FileIdentity.from_stat(stat)
      _other -> nil
    end
  end

  @spec invoke_locked((-> result) | (pid() | nil -> result), pid() | nil) :: result
        when result: var
  defp invoke_locked(fun, coord_pid) when is_function(fun, 1), do: fun.(coord_pid)
  defp invoke_locked(fun, _coord_pid) when is_function(fun, 0), do: fun.()

  @spec safe_claim_call(pid(), String.t(), FileIdentity.t() | nil, pid()) :: reference() | nil
  defp safe_claim_call(coord_pid, canonical, identity, pid) do
    GenServer.call(coord_pid, {:claim, canonical, identity, pid})
  catch
    :exit, _reason -> nil
  end

  @spec do_record_adopted(
          String.t(),
          claim() | reference() | nil,
          GenServer.server(),
          timeout()
        ) :: :ok | {:error, :coordinator_unavailable | :missing_directory}
  defp do_record_adopted(canonical, claim, server, timeout \\ 30_000)

  defp do_record_adopted(canonical, {coord_pid, claim_ref}, _server, timeout)
       when is_pid(coord_pid) and is_reference(claim_ref) do
    GenServer.call(
      coord_pid,
      {:mark_adopted, canonical, dir_identity(canonical), claim_ref},
      timeout
    )
  catch
    :exit, _reason -> {:error, :coordinator_unavailable}
  end

  defp do_record_adopted(canonical, claim_ref, server, timeout) do
    case resolve_server(server) do
      coord_pid when is_pid(coord_pid) ->
        GenServer.call(
          coord_pid,
          {:mark_adopted, canonical, dir_identity(canonical), claim_ref},
          timeout
        )

      nil ->
        {:error, :coordinator_unavailable}
    end
  catch
    :exit, _reason -> {:error, :coordinator_unavailable}
  end

  @spec mark_adopted_on(pid(), String.t(), reference() | nil) :: :ok
  defp mark_adopted_on(coord_pid, canonical, claim_ref) do
    with_lock(
      canonical,
      fn locked_pid ->
        if is_pid(locked_pid) do
          _ =
            GenServer.call(
              locked_pid,
              {:mark_adopted, canonical, dir_identity(canonical), claim_ref}
            )
        end

        :ok
      end,
      coord_pid
    )
  catch
    :exit, _reason -> :ok
  end

  @spec do_release_claim(String.t(), reference(), GenServer.server()) :: :ok
  defp do_release_claim(canonical, claim_ref, server) do
    with_lock(
      canonical,
      fn coord_pid ->
        if is_pid(coord_pid) do
          GenServer.call(coord_pid, {:release_claim, canonical, claim_ref})
        else
          :ok
        end
      end,
      server
    )
  catch
    :exit, _reason -> :ok
  end

  @spec do_rollback_if_unadopted(
          String.t(),
          reference(),
          FileIdentity.t() | nil,
          (-> term()),
          GenServer.server()
        ) :: :rolled_back | :retained
  defp do_rollback_if_unadopted(canonical, claim_ref, identity, rollback_fn, server) do
    with_lock(
      canonical,
      fn coord_pid ->
        if is_pid(coord_pid) do
          GenServer.call(
            coord_pid,
            {:execute_rollback, canonical, claim_ref, dir_identity(canonical), identity,
             rollback_fn},
            30_000
          )
        else
          :retained
        end
      end,
      server
    )
  catch
    :exit, _reason -> :retained
  end

  @spec resolve_server(GenServer.server()) :: pid() | nil
  defp resolve_server(server) when is_pid(server) do
    if node(server) == node() and not Process.alive?(server), do: nil, else: server
  end

  defp resolve_server(server), do: GenServer.whereis(server)
end
