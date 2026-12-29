defmodule Minga.Distribution.AttachmentGrant do
  @moduledoc """
  A short, one-use handoff from the registry worker to the connection manager.

  The holder owns both the registry transaction and an anonymous ETS table.
  Taking its one row linearizes acceptance against revocation. The table is
  destroyed before unlocking, even on expiry. Keeping the SQLite handle in
  the row also pins the transaction until ETS teardown on brutal task death.
  """

  alias Minga.Distribution.Config

  @opaque t :: {pid(), :ets.t()}
  @hold_ms 1_000

  @spec acquire(Config.source(), (-> :ok | {:error, term()}), tuple(), pid()) ::
          {:ok, t()} | {:error, term()}
  def acquire(source, check, {row, {editor, _}} = key, driver) do
    worker = self()
    tag = make_ref()

    task = fn ->
      Process.flag(:sensitive, true)
      for pid <- [editor, row.owner, driver], do: Process.monitor(pid)

      result =
        Config.with_registry_lock(source, fn lock ->
          with :ok <- check.(), do: hold(worker, tag, key, lock)
        end)

      if result != :ok, do: send(worker, {tag, result})
    end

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

  defp hold(worker, tag, key, lock) do
    table = :ets.new(__MODULE__, [:public, :set])

    try do
      expires = System.monotonic_time(:millisecond) + @hold_ms
      :ets.insert(table, {key, expires, lock})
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
      [{^key, expires, _lock}] ->
        current = System.monotonic_time(:millisecond) < expires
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
