defmodule Minga.Distribution.Work do
  @moduledoc """
  No-queue execution budget for remote I/O outside the Editor effect scheduler.

  Only admission and retirement run here. The owner sends its payload directly to
  the admitted worker. Its reply alias is also the owner's worker monitor: exactly
  one reply or failure wins, even on timeout, cancellation or supervisor restart.
  """
  use GenServer

  alias Minga.Distribution.{AttachmentGrant, ConnectionManager}

  @type target :: ConnectionManager.destination() | node()
  @type job :: %{
          peer: node(),
          target: target(),
          key: term(),
          owner: reference(),
          manager: reference() | nil,
          timer: reference(),
          failure: {pid(), term()} | nil
        }
  @type state :: %{pid() => job()}

  @spec capacity() :: pos_integer()
  def capacity, do: Application.get_env(:minga, :remote_work_per_host, 8)

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @spec start(target(), term(), (-> term()), keyword()) :: {:ok, reference()} | {:error, atom()}
  def start(target, tag, work, opts \\ []) do
    with {:ok, pid} <- admit(target, opts) do
      ref =
        :erlang.monitor(:process, pid, [{:alias, :reply_demonitor}, {:tag, {:remote_failed, tag}}])

      send(pid, {:run, {self(), ref}, tag, work})
      {:ok, ref}
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "For callers with their own monitor or an existing correlated failure message."
  @spec child(target(), (-> term()), keyword()) :: {:ok, pid()} | {:error, atom()}
  def child(target, work, opts \\ []) do
    with {:ok, pid} <- admit(target, opts) do
      send(pid, {:run, nil, nil, work})
      {:ok, pid}
    end
  end

  defp admit(target, opts) do
    key = Keyword.get_lazy(opts, :key, &make_ref/0)
    timeout = Keyword.get(opts, :timeout, 17_000)
    failure = if opts[:failure], do: {self(), opts[:failure]}

    if current?(target),
      do:
        GenServer.call(
          __MODULE__,
          {:admit, target, key, timeout, failure, opts[:cleanup] == true}
        ),
      else: {:error, :disconnected}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "Waits on a bounded operation from an isolated caller, never an input or metadata owner."
  @spec run(target(), (-> term()), keyword()) :: term()
  def run(target, work, opts \\ []) do
    with {:ok, ref} <- start(target, :call, work, opts) do
      receive do
        {:remote_result, ^ref, :call, result} -> accept(ref, result)
        {{:remote_failed, :call}, ^ref, :process, _, reason} -> {:error, reason}
      end
    end
  end

  @doc "Reserves only the local handoff, never the preceding network operation."
  @spec handoff(target(), pid(), reference(), term()) :: term()
  def handoff(%{} = row, recipient, ref, result) do
    case ConnectionManager.reserve_result(row, recipient, ref) do
      {:ok, grant} -> {:reserved, row, grant, result}
      {:error, _} -> exit(:disconnected)
    end
  end

  def handoff(peer, _, _, result) do
    if current?(peer), do: result, else: exit(:disconnected)
  end

  @doc "Consumes a queued result in its recipient, with no registry I/O on the owner."
  @spec accept(reference(), term()) :: term()
  def accept(ref, {:reserved, row, grant, result}) do
    if AttachmentGrant.consume(grant, {row, {self(), ref}}) and current?(row),
      do: result,
      else: {:error, :disconnected}
  end

  def accept(_, result), do: result

  @spec retire(ConnectionManager.destination()) :: :ok
  def retire(row), do: GenServer.cast(__MODULE__, {:retire, row})

  @doc "Worker-only dispatch check. A file-backed grant must still name the same private registry entry."
  @spec authorized?(target()) :: boolean()
  def authorized?(%{} = row), do: ConnectionManager.revalidate(row)
  def authorized?(peer), do: current?(peer)

  @spec authorize(target()) :: :ok | {:error, :destination_changed}
  def authorize(target),
    do: if(authorized?(target), do: :ok, else: {:error, :destination_changed})

  @spec offered(target()) :: :ok | {:error, :disconnected}
  def offered(target), do: if(current?(target), do: :ok, else: {:error, :disconnected})

  @spec current?(target()) :: boolean()
  def current?(%{} = row), do: ConnectionManager.offered?(row)
  def current?(peer), do: peer == node() or peer in Node.list(:connected)

  @impl true
  def init(nil) do
    Process.flag(:trap_exit, true)
    {:ok, %{}}
  end

  @impl true
  def handle_call({:admit, target, key, timeout, failure, cleanup}, {caller, _}, jobs) do
    owner = if cleanup, do: self(), else: caller
    peer = if is_map(target), do: target.node, else: target

    cond do
      Enum.any?(jobs, fn {_, job} -> job.peer == peer and job.key == key end) ->
        {:reply, {:error, :busy}, jobs}

      Enum.count(jobs, fn {_, job} -> job.peer == peer end) >= capacity() ->
        {:reply, {:error, :remote_busy}, jobs}

      true ->
        coordinator = self()
        pid = spawn_link(fn -> execute(target, coordinator) end)
        timer = Process.send_after(self(), {:timeout, pid}, timeout)
        manager = if is_map(target), do: Process.monitor(target.owner)

        job = %{
          peer: peer,
          key: key,
          target: target,
          timer: timer,
          owner: Process.monitor(owner),
          manager: manager,
          failure: failure
        }

        {:reply, {:ok, pid}, Map.put(jobs, pid, job)}
    end
  end

  def handle_call(:completed, {pid, _}, jobs) do
    Process.unlink(pid)
    {:reply, :ok, release(jobs, pid)}
  end

  @impl true
  def handle_cast({:retire, row}, jobs) do
    for {pid, %{target: ^row}} <- jobs, do: Process.exit(pid, :disconnected)
    {:noreply, jobs}
  end

  @impl true
  def handle_info({:timeout, pid}, jobs) do
    if Map.has_key?(jobs, pid), do: Process.exit(pid, :kill)
    {:noreply, jobs}
  end

  def handle_info({:DOWN, ref, :process, _, _}, jobs) do
    for {pid, job} <- jobs, ref in [job.manager, job.owner], do: Process.exit(pid, :kill)
    {:noreply, jobs}
  end

  def handle_info({:EXIT, pid, _}, jobs) do
    case jobs do
      %{^pid => %{failure: failure}} ->
        if failure do
          {owner, message} = failure
          send(owner, message)
        end

        {:noreply, release(jobs, pid)}

      _ ->
        {:noreply, jobs}
    end
  end

  defp release(jobs, pid) do
    {job, jobs} = Map.pop!(jobs, pid)
    Process.cancel_timer(job.timer)
    Process.demonitor(job.owner, [:flush])
    if job.manager, do: Process.demonitor(job.manager, [:flush])
    jobs
  end

  defp execute(target, coordinator) do
    Process.flag(:sensitive, true)

    receive do
      {:run, reply, tag, work} ->
        unless authorized?(target), do: exit(:disconnected)
        result = work.()
        result = if reply, do: handoff(target, elem(reply, 0), elem(reply, 1), result)
        :ok = GenServer.call(coordinator, :completed)

        if reply do
          {_, ref} = reply
          send(ref, {:remote_result, ref, tag, result})
        end
    end
  end
end
