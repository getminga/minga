defmodule Minga.PrivateStore do
  @moduledoc """
  Cross-process, directory-pinned private file read-modify-publish helper backed by `priv/minga-atomic-save locked-store`.

  Opens the target's parent directory once, acquires `flock(LOCK_EX)` (or `LOCK_EX | LOCK_NB` for `:nonblock`) on `<basename>.lock` through that open descriptor, streams the existing bytes to the caller's callback, and publishes any replacement through a verified `0o700` ACL-free staging directory and `0o600` ACL-free file via `renameat` on the same pinned parent descriptor.
  """

  alias Minga.FileLock

  @default_timeout_ms 10_000
  @chunk_size 60_000

  @type mode :: :block | :nonblock
  @type current :: binary() | :missing
  @type decision(result) ::
          {:write, iodata()} | {:write, iodata(), result} | {:noop, result} | {:error, term()}

  @doc """
  Locks `target_path` (parent directory must exist), passes its current bytes or `:missing` to `fun`, and atomically writes or aborts while holding the pinned parent descriptor and OS `flock`.
  """
  @spec update(String.t(), mode(), (current() -> decision(result)), keyword()) ::
          :ok | {:ok, result} | {:error, term()}
        when result: term()
  def update(target_path, mode, fun, opts \\ [])
      when is_binary(target_path) and mode in [:block, :nonblock] and is_function(fun, 1) do
    timeout = Keyword.get(opts, :timeout, @default_timeout_ms)
    deadline_ms = FileLock.deadline_from_timeout(timeout)
    {lock_target, lock_key} = FileLock.prepare_lock(target_path)

    with :ok <- FileLock.acquire_local_lock(lock_key, mode, deadline_ms) do
      try do
        run_helper(lock_target, mode, fun, deadline_ms)
      after
        :global.del_lock(lock_key, [node()])
      end
    end
  end

  @spec run_helper(String.t(), mode(), (current() -> decision(result)), integer() | :infinity) ::
          :ok | {:ok, result} | {:error, term()}
        when result: term()
  defp run_helper(lock_target, mode, fun, deadline_ms) do
    owner = self()
    mode_arg = Atom.to_string(mode)
    {worker, monitor} = spawn_monitor(fn -> worker_main(owner, mode_arg, lock_target) end)

    remaining = remaining_timeout(deadline_ms)

    case await_current(worker, monitor, remaining) do
      {:ok, current} ->
        execute_callback_and_apply(worker, monitor, fun, current)

      {:error, _reason} = error ->
        await_worker_down(worker, monitor)
        error
    end
  end

  @spec execute_callback_and_apply(
          pid(),
          reference(),
          (current() -> decision(result)),
          current()
        ) :: :ok | {:ok, result} | {:error, term()}
        when result: term()
  defp execute_callback_and_apply(worker, monitor, fun, current) do
    decision = fun.(current)
    apply_decision(worker, monitor, decision)
  catch
    kind, reason ->
      abort_and_reap(worker, monitor)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  @spec apply_decision(pid(), reference(), decision(result)) ::
          :ok | {:ok, result} | {:error, term()}
        when result: term()
  defp apply_decision(worker, monitor, {:write, contents}) do
    send(worker, {:write, IO.iodata_to_binary(contents)})
    await_outcome(worker, monitor)
  end

  defp apply_decision(worker, monitor, {:write, contents, result}) do
    send(worker, {:write, IO.iodata_to_binary(contents)})

    case await_outcome(worker, monitor) do
      :ok -> {:ok, result}
      {:error, _reason} = error -> error
    end
  end

  defp apply_decision(worker, monitor, {:noop, result}) do
    send(worker, :abort)
    _ = await_outcome(worker, monitor)
    {:ok, result}
  end

  defp apply_decision(worker, monitor, {:error, _reason} = error) do
    send(worker, :abort)
    _ = await_outcome(worker, monitor)
    error
  end

  defp apply_decision(worker, monitor, invalid) do
    abort_and_reap(worker, monitor)
    {:error, {:invalid_private_store_decision, invalid}}
  end

  @spec abort_and_reap(pid(), reference()) :: :ok
  defp abort_and_reap(worker, monitor) do
    send(worker, :abort)

    receive do
      {^worker, _msg} ->
        await_worker_down(worker, monitor)

      {:DOWN, ^monitor, :process, ^worker, _reason} ->
        :ok
    after
      1_000 ->
        Process.exit(worker, :kill)
        await_worker_down(worker, monitor)
    end
  end

  @spec remaining_timeout(integer() | :infinity) :: pos_integer() | :infinity
  defp remaining_timeout(:infinity), do: :infinity

  defp remaining_timeout(deadline_ms),
    do: max(deadline_ms - System.monotonic_time(:millisecond), 1)

  @spec await_current(pid(), reference(), pos_integer() | :infinity) ::
          {:ok, current()} | {:error, term()}
  defp await_current(worker, monitor, timeout) do
    receive do
      {^worker, {:current, current}} ->
        {:ok, current}

      {^worker, {:error, reason}} ->
        {:error, reason}

      {:DOWN, ^monitor, :process, ^worker, reason} ->
        {:error, {:private_store_worker_exit, reason}}
    after
      timeout ->
        Process.exit(worker, :kill)
        {:error, :timeout}
    end
  end

  @spec await_outcome(pid(), reference()) :: :ok | {:error, term()}
  defp await_outcome(worker, monitor) do
    receive do
      {^worker, :ok} ->
        await_worker_down(worker, monitor)
        :ok

      {^worker, {:error, reason}} ->
        await_worker_down(worker, monitor)
        {:error, reason}

      {:DOWN, ^monitor, :process, ^worker, reason} ->
        {:error, {:private_store_worker_exit, reason}}
    end
  end

  @spec await_worker_down(pid(), reference()) :: :ok
  defp await_worker_down(worker, monitor) do
    receive do
      {^worker, _msg} ->
        await_worker_down(worker, monitor)

      {:DOWN, ^monitor, :process, ^worker, _reason} ->
        :ok
    after
      5_000 ->
        Process.exit(worker, :kill)
        Process.demonitor(monitor, [:flush])
        :ok
    end
  end

  @spec worker_main(pid(), String.t(), String.t()) :: :ok
  defp worker_main(owner, mode_arg, lock_target) do
    Process.flag(:trap_exit, true)
    owner_ref = Process.monitor(owner)

    case open_port(mode_arg, lock_target) do
      {:ok, port} ->
        try do
          worker_exchange(port, owner, owner_ref)
        after
          close_port(port)
        end

      {:error, _reason} = error ->
        send(owner, {self(), error})
    end

    :ok
  end

  @spec worker_exchange(port(), pid(), reference()) :: :ok
  defp worker_exchange(port, owner, owner_ref) do
    case read_current(port, owner_ref, []) do
      {:ok, current} ->
        send(owner, {self(), {:current, current}})
        await_owner_command(port, owner, owner_ref)

      {:error, reason} ->
        send(owner, {self(), {:error, reason}})
    end
  end

  @spec read_current(port(), reference(), [binary()]) :: {:ok, current()} | {:error, term()}
  defp read_current(port, owner_ref, acc) do
    case recv_packet(port, owner_ref) do
      {:ok, "M"} -> {:ok, :missing}
      {:ok, <<1, chunk::binary>>} -> read_current(port, owner_ref, [chunk | acc])
      {:ok, <<2>>} -> {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}
      {:ok, <<"E", reason::binary>>} -> {:error, map_error(reason)}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec await_owner_command(port(), pid(), reference()) :: :ok
  defp await_owner_command(port, owner, owner_ref) do
    receive do
      {:write, bytes} ->
        result =
          with :ok <- send_chunks(port, bytes),
               :ok <- send_packet(port, <<2>>),
               {:ok, reply} <- recv_packet(port, owner_ref) do
            interpret_commit_reply(reply)
          else
            {:error, reason} -> drain_helper_error(port, reason)
          end

        send(owner, {self(), result})

      :abort ->
        _ = send_packet(port, <<4>>)
        _ = recv_packet(port, owner_ref)
        send(owner, {self(), :ok})

      {:DOWN, ^owner_ref, :process, _owner, _reason} ->
        :ok
    end

    :ok
  end

  @spec drain_helper_error(port(), term()) :: {:error, term()}
  defp drain_helper_error(port, fallback_reason) do
    receive do
      {^port, {:data, <<"E", reason::binary>>}} -> {:error, map_error(reason)}
    after
      50 -> {:error, fallback_reason}
    end
  end

  @spec interpret_commit_reply(binary()) :: :ok | {:error, term()}
  defp interpret_commit_reply("I"), do: :ok
  defp interpret_commit_reply("W"), do: :ok
  defp interpret_commit_reply("A"), do: :ok
  defp interpret_commit_reply(<<"E", reason::binary>>), do: {:error, map_error(reason)}
  defp interpret_commit_reply(other), do: {:error, {:private_store_unexpected_reply, other}}

  @spec send_chunks(port(), binary()) :: :ok | {:error, term()}
  defp send_chunks(port, <<chunk::binary-size(@chunk_size), rest::binary>>) do
    with :ok <- send_packet(port, [1, chunk]), do: send_chunks(port, rest)
  end

  defp send_chunks(_port, <<>>), do: :ok
  defp send_chunks(port, bytes), do: send_packet(port, [1, bytes])

  @spec send_packet(port(), iodata()) :: :ok | {:error, :private_store_closed}
  defp send_packet(port, packet) do
    Port.command(port, packet)
    :ok
  rescue
    ArgumentError -> {:error, :private_store_closed}
  end

  @spec recv_packet(port(), reference()) :: {:ok, binary()} | {:error, term()}
  defp recv_packet(port, owner_ref) do
    receive do
      {^port, {:data, packet}} -> {:ok, packet}
      {:DOWN, ^owner_ref, :process, _owner, _reason} -> {:error, :owner_down}
      {^port, :eof} -> {:error, :private_store_helper_eof}
      {^port, {:exit_status, status}} -> {:error, {:private_store_helper_exit, status}}
      {:EXIT, ^port, reason} -> {:error, {:private_store_helper_exit, reason}}
    end
  end

  @spec map_error(binary()) :: atom() | {:private_store_failed, binary()}
  defp map_error("eacces"), do: :eacces
  defp map_error("eperm"), do: :eperm
  defp map_error("enoent"), do: :enoent
  defp map_error("enospc"), do: :enospc
  defp map_error("eexist"), do: :eexist
  defp map_error("eloop"), do: :eloop
  defp map_error("ebusy"), do: :ebusy
  defp map_error("unsafe_staging"), do: :unsafe_staging
  defp map_error("unsupported_acl"), do: :unsupported_acl
  defp map_error("write_target_changed"), do: :write_target_changed
  defp map_error(reason), do: {:private_store_failed, reason}

  @spec open_port(String.t(), String.t()) ::
          {:ok, port()} | {:error, {:private_store_unavailable, term()}}
  defp open_port(mode_arg, lock_target) do
    executable = Path.join(:code.priv_dir(:minga), "minga-atomic-save")

    {:ok,
     Port.open({:spawn_executable, executable}, [
       :binary,
       :eof,
       :exit_status,
       packet: 4,
       args: ["locked-store", mode_arg, lock_target]
     ])}
  rescue
    error in ErlangError -> {:error, {:private_store_unavailable, error.original}}
    ArgumentError -> {:error, {:private_store_unavailable, :badarg}}
  end

  @spec close_port(port()) :: :ok
  defp close_port(port) do
    Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end
end
