defmodule Minga.Buffer.Persistence.DestinationCommit do
  @moduledoc "Runs an authorized destination operation without tying its lifetime to the buffer."

  alias Minga.Buffer.CancellationGate

  @typep result :: :ok | {:error, term()}

  @doc "Registers the writer before checking permission, then awaits the backend's reply."
  @spec run(CancellationGate.write_participant(), (-> result()), (-> result())) :: result()
  def run(claim, check, commit) do
    owner = self()
    {worker, monitor} = spawn_monitor(fn -> wait_to_commit(owner, claim, commit) end)

    receive do
      {^worker, :ready} ->
        authorize(worker, monitor, check)

      {:DOWN, ^monitor, :process, ^worker, _reason} ->
        {:error, :io}
    end
  end

  @spec authorize(pid(), reference(), (-> result())) :: result()
  defp authorize(worker, monitor, check) do
    case check_permission(worker, monitor, check) do
      :ok ->
        send(worker, {self(), :commit})
        await_result(worker, monitor)

      {:error, _reason} = refusal ->
        abort(worker, monitor)
        refusal
    end
  end

  @spec check_permission(pid(), reference(), (-> result())) :: result()
  defp check_permission(worker, monitor, check) do
    check.()
  catch
    kind, reason ->
      abort(worker, monitor)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  @spec abort(pid(), reference()) :: :ok
  defp abort(worker, monitor) do
    send(worker, {self(), :abort})

    receive do
      {:DOWN, ^monitor, :process, ^worker, _reason} -> :ok
    end
  end

  @spec await_result(pid(), reference()) :: result()
  defp await_result(worker, monitor) do
    receive do
      {^worker, {:commit_finished, result}} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^worker, _reason} ->
        {:error, :write_outcome_unconfirmed}
    end
  end

  @spec wait_to_commit(pid(), CancellationGate.write_participant(), (-> result())) :: :ok
  defp wait_to_commit(owner, claim, commit) do
    monitor = Process.monitor(owner)
    :ok = CancellationGate.join_file_commit(claim)
    send(owner, {self(), :ready})

    result =
      try do
        receive do
          {^owner, :commit} ->
            # The file server now owns the request. Buffer death cannot cancel it.
            Process.demonitor(monitor, [:flush])
            commit.()

          {^owner, :abort} ->
            :aborted

          {:DOWN, ^monitor, :process, ^owner, _reason} ->
            :aborted
        end
      after
        CancellationGate.end_file_commit(claim)
      end

    unless result == :aborted, do: send(owner, {self(), {:commit_finished, result}})
    :ok
  end
end
