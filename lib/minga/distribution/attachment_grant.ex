defmodule Minga.Distribution.AttachmentGrant do
  @moduledoc """
  A short, one-use handoff from the registry worker to the connection manager.

  The holder owns both the registry transaction and an anonymous ETS table.
  Taking its one row linearizes acceptance against revocation. The table is
  destroyed before unlocking, even on expiry. Keeping the SQLite handle in
  the row also pins the transaction until ETS teardown on brutal task death.
  """

  alias Minga.Distribution.Config

  @opaque t :: {pid(), :ets.tid()}
  @hold_ms 1_000

  @spec acquire(Config.source(), (-> :ok | {:error, term()}), tuple(), pid()) ::
          {:ok, t()} | {:error, term()}
  def acquire(source, check, key, driver) do
    worker = self()
    tag = make_ref()
    task = fn -> run(source, check, key, driver, worker, tag) end

    with {:ok, holder} <- Task.Supervisor.start_child(Minga.Distribution.Tasks, task) do
      ref = Process.monitor(holder)

      receive do
        {^tag, result} ->
          Process.demonitor(ref, [:flush])
          result

        {:DOWN, ^ref, :process, ^holder, _} ->
          {:error, :destination_changed}
      end
    end
  end

  defp run(source, check, {row, {editor, _}} = key, driver, worker, tag) do
    Process.flag(:sensitive, true)
    for pid <- [editor, row.owner, driver], do: Process.monitor(pid)

    result =
      Config.with_registry_lock(source, fn lock ->
        with :ok <- check.(), do: hold(worker, tag, key, driver, lock)
      end)

    if result != :ok, do: send(worker, {tag, result})
  end

  defp hold(worker, tag, key, driver, lock) do
    table = :ets.new(__MODULE__, [:public, :set])

    try do
      expires = System.monotonic_time(:millisecond) + @hold_ms
      :ets.insert(table, {key, driver, expires, lock})
      send(worker, {tag, {:ok, {self(), table}}})

      receive do
        {:release, ^table} -> :ok
        {:DOWN, _, :process, _, _} -> :ok
      after
        @hold_ms -> :ok
      end
    after
      :ets.delete(table)
    end
  end

  @spec consume(t(), tuple()) :: boolean()
  def consume({holder, table}, key) do
    case :ets.take(table, key) do
      [{^key, driver, expires, _lock}] ->
        # DOWN can still be queued at the holder. Check after the take, with
        # the editor already monitoring this driver through installation.
        current = System.monotonic_time(:millisecond) < expires and Process.alive?(driver)
        send(holder, {:release, table})
        current

      [] ->
        false
    end
  rescue
    ArgumentError -> false
  end

  @spec release(t()) :: :ok
  def release({holder, table}) do
    :ets.delete_all_objects(table)
    send(holder, {:release, table})
    :ok
  rescue
    ArgumentError -> :ok
  end
end
