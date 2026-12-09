defmodule Minga.Project.FileFind.WorkerTest do
  @moduledoc "Tests cancellation against a real external process tree."

  # This test spawns a real shell process and child, which requires serialized execution.
  use ExUnit.Case, async: false

  alias Minga.Project.FileFind.Worker
  alias Minga.Test.FifoGate
  alias Minga.Test.ProcessTreeSignal

  @moduletag :tmp_dir
  @moduletag timeout: 60_000

  test "cancelling discovery terminates the external process and descendants", %{tmp_dir: tmp_dir} do
    signal = ProcessTreeSignal.open!(tmp_dir)
    command = {System.find_executable("sh"), ["-c", discovery_script(signal)], tmp_dir}
    {:ok, worker} = Worker.start(self(), command, fn output, status -> {output, status} end)
    ref = Process.monitor(worker)
    signal = ProcessTreeSignal.await_line(signal, "ready")

    Worker.cancel(worker)

    assert_receive {:DOWN, ^ref, :process, ^worker, :normal}
    assert ProcessTreeSignal.await_closed(signal) == ""
  end

  test "owner shutdown terminates the external process and descendants", %{tmp_dir: tmp_dir} do
    signal = ProcessTreeSignal.open!(tmp_dir)
    command = {System.find_executable("sh"), ["-c", discovery_script(signal)], tmp_dir}
    parent = self()

    owner =
      spawn(fn ->
        {:ok, worker} = Worker.start(self(), command, fn output, status -> {output, status} end)
        send(parent, {:owner_worker, worker})

        receive do
          :keep_alive -> :ok
        end
      end)

    assert_receive {:owner_worker, worker}
    ref = Process.monitor(worker)
    signal = ProcessTreeSignal.await_line(signal, "ready")

    Process.exit(owner, :shutdown)

    assert_receive {:DOWN, ^ref, :process, ^worker, :normal}
    assert ProcessTreeSignal.await_closed(signal) == ""
  end

  test "discovery accepts exact output limits and reports the first exceeded limit", %{
    tmp_dir: tmp_dir
  } do
    output = "first\nsecond\n"
    shell = System.find_executable("sh")

    byte_limit = byte_size(output)

    cases = [
      {byte_limit, 2, "exit", {output, 0}},
      {byte_limit, 1, "hold", {:error, "Project file discovery exceeded the file-count limit"}},
      {byte_limit - 1, 1, "hold", {:error, "Project file discovery exceeded the byte limit"}}
    ]

    for {bytes, files, action, expected} <- cases do
      # The command prints only once the worker is running with its limits set.
      gate = FifoGate.open!(tmp_dir)

      script =
        FifoGate.shell_wait(gate) <>
          "; printf 'first\\nsecond\\n'; if [ \"$1\" = hold ]; then exec sleep 60; fi"

      command = {shell, ["-c", script, "discovery", action], tmp_dir}

      assert {:ok, worker} =
               Worker.start(self(), command, fn data, status -> {data, status} end,
                 max_output_bytes: bytes,
                 max_file_count: files
               )

      monitor = Process.monitor(worker)
      FifoGate.release(gate)
      assert_receive {:file_find_done, ^worker, ^expected}
      assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
    end
  end

  # A discovery command with a descendant. Both hold the signal open, so it closes only when both are dead.
  @spec discovery_script(ProcessTreeSignal.t()) :: String.t()
  defp discovery_script(signal),
    do: ProcessTreeSignal.shell_open(signal) <> "; sleep 60 & echo ready >&9; wait"
end
