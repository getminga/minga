defmodule Minga.FileLock do
  @moduledoc """
  Cross-instance advisory file lock backed by `priv/minga-atomic-save lock`.

  Serializes mutations both within the current BEAM node (`:global.trans/4`) and across separate Minga OS processes (`flock(LOCK_EX)`). Because the kernel owns the lock through the helper's open file descriptor, abrupt caller death or BEAM `SIGKILL` releases the lock automatically without leaving stale lock files that block future writes. The lock file itself is never unlinked.
  """

  @default_timeout_ms 10_000

  @doc """
  Acquires an exclusive advisory lock on `target_path <> ".lock"` (requiring `target_path`'s parent directory to exist), runs `fun`, and releases the lock before returning.
  """
  @spec with_lock(String.t(), (-> result), keyword()) :: result | {:error, term()}
        when result: term()
  def with_lock(target_path, fun, opts \\ [])
      when is_binary(target_path) and is_function(fun, 0) do
    timeout = Keyword.get(opts, :timeout, @default_timeout_ms)
    deadline_ms = deadline_from_timeout(timeout)
    {lock_target, lock_key} = prepare_lock(target_path)
    lock_path = lock_target <> ".lock"

    with :ok <- acquire_local_lock(lock_key, :block, deadline_ms) do
      try do
        run_os_lock_until(lock_path, fun, deadline_ms)
      after
        :global.del_lock(lock_key, [node()])
      end
    end
  end

  @doc "Converts a timeout value into a monotonic millisecond deadline (or `:infinity`)."
  @spec deadline_from_timeout(timeout()) :: integer() | :infinity
  def deadline_from_timeout(:infinity), do: :infinity

  def deadline_from_timeout(timeout) when is_integer(timeout),
    do: System.monotonic_time(:millisecond) + timeout

  @doc "Computes the OS-matching target path and in-node `:global` lock key for `target_path`."
  @spec prepare_lock(String.t()) :: {String.t(), {{module(), term()}, pid()}}
  def prepare_lock(target_path) when is_binary(target_path) do
    lock_target = absolute_target(target_path)
    {lock_target, {{__MODULE__, global_lock_key(lock_target)}, self()}}
  end

  @doc "Acquires the in-node `:global` lock in `:block` or `:nonblock` mode up to `deadline_ms`."
  @spec acquire_local_lock({{module(), term()}, pid()}, :block | :nonblock, integer() | :infinity) ::
          :ok | {:error, :ebusy | :timeout}
  def acquire_local_lock(lock_key, :nonblock, _deadline_ms) do
    if :global.set_lock(lock_key, [node()], 0), do: :ok, else: {:error, :ebusy}
  end

  def acquire_local_lock(lock_key, :block, deadline_ms) do
    if :global.set_lock(lock_key, [node()], 0) do
      :ok
    else
      retry_local_lock(lock_key, deadline_ms)
    end
  end

  @spec run_os_lock_until(String.t(), (-> result), integer() | :infinity) ::
          result | {:error, term()}
        when result: term()
  defp run_os_lock_until(lock_path, fun, :infinity), do: with_os_lock(lock_path, fun, :infinity)

  defp run_os_lock_until(lock_path, fun, deadline_ms) do
    remaining = max(deadline_ms - System.monotonic_time(:millisecond), 0)
    if remaining == 0, do: {:error, :timeout}, else: with_os_lock(lock_path, fun, remaining)
  end

  @spec retry_local_lock({{module(), term()}, pid()}, integer() | :infinity) ::
          :ok | {:error, :timeout}
  defp retry_local_lock(lock_key, :infinity) do
    receive do
    after
      10 -> acquire_local_lock(lock_key, :block, :infinity)
    end
  end

  defp retry_local_lock(lock_key, deadline_ms) do
    remaining = deadline_ms - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :timeout}
    else
      wait = min(remaining, 10)

      receive do
      after
        wait -> acquire_local_lock(lock_key, :block, deadline_ms)
      end
    end
  end

  # Preserve symlinked parent + `..` traversal verbatim (never call Path.expand/1)
  # so the OS resolves the same directory entry as the caller's mutation.
  @spec absolute_target(String.t()) :: String.t()
  defp absolute_target("/" <> _rest = path), do: path
  defp absolute_target(relative), do: Path.join(File.cwd!(), relative)

  @spec global_lock_key(String.t()) :: term()
  defp global_lock_key(target_path) do
    case File.stat(Path.dirname(target_path)) do
      {:ok, %File.Stat{major_device: dev, inode: ino}} ->
        {:inode, dev, ino, Path.basename(target_path)}

      {:error, _reason} ->
        target_path
    end
  end

  @spec with_os_lock(String.t(), (-> result), pos_integer() | :infinity) ::
          result | {:error, term()}
        when result: term()
  defp with_os_lock(lock_path, fun, timeout) do
    owner = self()
    {worker, monitor} = spawn_monitor(fn -> run_worker(owner, lock_path) end)

    case await_locked(worker, monitor, timeout) do
      :ok ->
        try do
          fun.()
        after
          release_worker(worker, monitor)
        end

      {:error, _reason} = error ->
        await_worker_down(worker, monitor)
        error
    end
  end

  @spec await_locked(pid(), reference(), pos_integer() | :infinity) :: :ok | {:error, term()}
  defp await_locked(worker, monitor, timeout) do
    receive do
      {^worker, :locked} ->
        :ok

      {^worker, {:error, reason}} ->
        {:error, reason}

      {:DOWN, ^monitor, :process, ^worker, reason} ->
        {:error, {:file_lock_worker_exit, reason}}
    after
      timeout ->
        Process.exit(worker, :kill)
        {:error, :file_lock_timeout}
    end
  end

  @spec release_worker(pid(), reference()) :: :ok
  defp release_worker(worker, monitor) do
    send(worker, :release)
    await_worker_down(worker, monitor)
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

  @spec run_worker(pid(), String.t()) :: :ok
  defp run_worker(owner, lock_path) do
    Process.flag(:trap_exit, true)
    owner_ref = Process.monitor(owner)

    case open_port(lock_path) do
      {:ok, port} ->
        try do
          hold_lock(port, owner, owner_ref)
        after
          close_port(port)
        end

      {:error, _reason} = error ->
        send(owner, {self(), error})
    end

    :ok
  end

  @spec hold_lock(port(), pid(), reference()) :: :ok
  defp hold_lock(port, owner, owner_ref) do
    case await_helper_reply(port, owner_ref) do
      {:ok, "L"} ->
        send(owner, {self(), :locked})
        await_release(port, owner_ref)

      {:ok, <<"E", reason::binary>>} ->
        send(owner, {self(), {:error, map_helper_error(reason)}})

      {:error, reason} ->
        send(owner, {self(), {:error, reason}})
    end
  end

  @spec map_helper_error(binary()) :: atom() | {:file_lock_failed, binary()}
  defp map_helper_error("eacces"), do: :eacces
  defp map_helper_error("eperm"), do: :eperm
  defp map_helper_error("enoent"), do: :enoent
  defp map_helper_error("enospc"), do: :enospc
  defp map_helper_error("eexist"), do: :eexist
  defp map_helper_error("eloop"), do: :eloop
  defp map_helper_error(reason), do: {:file_lock_failed, reason}

  @spec await_release(port(), reference()) :: :ok
  defp await_release(port, owner_ref) do
    receive do
      :release ->
        send_release(port)
        _ = await_helper_reply(port, owner_ref)
        :ok

      {:DOWN, ^owner_ref, :process, _owner, _reason} ->
        :ok

      {^port, :eof} ->
        :ok

      {^port, {:exit_status, _status}} ->
        :ok

      {:EXIT, ^port, _reason} ->
        :ok
    end
  end

  @spec await_helper_reply(port(), reference()) :: {:ok, binary()} | {:error, term()}
  defp await_helper_reply(port, owner_ref) do
    receive do
      {^port, {:data, packet}} ->
        {:ok, packet}

      {:DOWN, ^owner_ref, :process, _owner, _reason} ->
        {:error, :owner_down}

      {^port, :eof} ->
        {:error, :file_lock_helper_eof}

      {^port, {:exit_status, status}} ->
        {:error, {:file_lock_helper_exit, status}}

      {:EXIT, ^port, reason} ->
        {:error, {:file_lock_helper_exit, reason}}
    end
  end

  @spec send_release(port()) :: :ok
  defp send_release(port) do
    Port.command(port, <<4>>)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec open_port(String.t()) :: {:ok, port()} | {:error, {:file_lock_unavailable, term()}}
  defp open_port(lock_path) do
    executable = Path.join(:code.priv_dir(:minga), "minga-atomic-save")

    {:ok,
     Port.open({:spawn_executable, executable}, [
       :binary,
       :eof,
       :exit_status,
       packet: 4,
       args: ["lock", lock_path]
     ])}
  rescue
    error in ErlangError -> {:error, {:file_lock_unavailable, error.original}}
    ArgumentError -> {:error, {:file_lock_unavailable, :badarg}}
  end

  @spec close_port(port()) :: :ok
  defp close_port(port) do
    Port.close(port)
    :ok
  rescue
    ArgumentError -> :ok
  end
end
