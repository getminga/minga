defmodule MingaEditor.Shell.Traditional.ReviewWriteRelay do
  @moduledoc "Owns a Reject effect's admitted Buffer calls even if the scheduler stops its worker."

  alias Minga.Buffer.Process, as: BufferProcess

  @type write :: {pid(), BufferProcess.review_target(), BufferProcess.review_buffer_reject_mode()}
  @type receipt :: {pid(), result()}
  @typep result ::
           BufferProcess.review_buffer_reject_result() | {:error, :write_outcome_unconfirmed}
  @typep state :: {pid(), reference(), MapSet.t(write()), [receipt()]}
  @typep request :: {pid(), GenServer.from(), :gen_server.request_id()}

  @spec start(GenServer.server(), pid(), [write()]) :: DynamicSupervisor.on_start_child()
  def start(supervisor, editor, writes) do
    allowed = MapSet.new(writes)

    Task.Supervisor.start_child(supervisor, fn ->
      idle({editor, Process.monitor(editor), allowed, []})
    end)
  end

  @spec reject(pid(), write()) :: result()
  def reject(relay, write), do: GenServer.call(relay, {:reject, write}, :infinity)

  @doc "Closes admission without interrupting a call that is already in the Buffer's mailbox."
  @spec close(pid()) :: {:released, [receipt()]} | {:draining, pid(), [receipt()]}
  def close(relay), do: GenServer.call(relay, :close)

  @spec idle(state()) :: :ok
  defp idle({editor, monitor, allowed, receipts} = state) do
    receive do
      {:"$gen_call", {caller, _tag} = from, {:reject, {buffer, target, mode} = write}} ->
        if Process.alive?(editor) and Process.alive?(caller) and MapSet.member?(allowed, write) do
          request = BufferProcess.request_review_reject(buffer, target, mode)
          next = {editor, monitor, MapSet.delete(allowed, write), receipts}
          await_receipt(next, {buffer, from, request}, :open)
        else
          GenServer.reply(from, {:error, :stale_review})
          idle(state)
        end

      {:"$gen_call", {^editor, _} = from, :close} ->
        GenServer.reply(from, {:released, Enum.reverse(receipts)})

      {:DOWN, ^monitor, :process, ^editor, _reason} ->
        :ok
    end
  end

  @spec await_receipt(state(), request(), :open | :closing) :: :ok
  defp await_receipt(
         {editor, monitor, allowed, receipts} = state,
         {buffer, caller, id} = request,
         phase
       ) do
    receive do
      {:"$gen_call", {^editor, _} = from, :close} ->
        GenServer.reply(from, {:draining, buffer, Enum.reverse(receipts)})
        await_receipt({editor, monitor, allowed, []}, request, :closing)

      {:DOWN, ^monitor, :process, ^editor, _reason} ->
        await_receipt(state, request, :closing)

      message ->
        case :gen_server.check_response(message, id) do
          {:reply, result} ->
            settle(state, caller, {buffer, result}, phase)

          {:error, _gone} ->
            settle(state, caller, {buffer, {:error, :write_outcome_unconfirmed}}, phase)

          :no_reply ->
            await_receipt(state, request, phase)
        end
    end
  end

  @spec settle(state(), GenServer.from(), receipt(), :open | :closing) :: :ok
  defp settle({editor, monitor, allowed, receipts}, caller, {_, result} = receipt, phase) do
    GenServer.reply(caller, result)
    receipts = [receipt | receipts]

    case phase do
      :open -> idle({editor, monitor, allowed, receipts})
      :closing -> send(editor, {:review_writer_settled, self(), Enum.reverse(receipts)})
    end

    :ok
  end
end
