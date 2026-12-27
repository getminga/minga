defmodule MingaAgent.Tools.ShellCollectorTest do
  use ExUnit.Case, async: true

  alias Minga.Test.FakeCommand
  alias MingaAgent.Tools.{SandboxPolicy, Shell}

  @stream_truncated "\n\n[stream truncated at 51KB]\n"

  test "batches output while the command is running and flushes the tail with the observed exit status" do
    collector = start_collector()

    send_next(collector, {:data, "line one\n"})
    send_next(collector, {:data, "line two\n"})
    refute_received {:shell_chunk, _}

    advance(collector, 200)
    send_next(collector, :timeout)
    assert_received {:shell_chunk, "line one\nline two\n"}

    send_next(collector, {:data, "line three\n"})
    refute_received {:shell_chunk, _}

    assert finish(collector, 42) == {:ok, "line one\nline two\nline three\n[exit code: 42]"}
    assert_received {:shell_chunk, "line three\n"}
    assert_received {:shell_exit, 42}
    refute_received {:shell_exit, _}
  end

  test "reports a silent command as running without adding that message to its output" do
    collector = start_collector(running_indicator_ms: 100)

    advance(collector, 99)
    send_next(collector, :timeout)
    refute_received {:shell_chunk, _}

    advance(collector, 100)
    send_next(collector, :timeout)
    assert_received {:shell_chunk, "[running...]\n"}

    send_next(collector, {:data, "done\n"})
    assert finish(collector, 0) == {:ok, "done"}
    assert_received {:shell_chunk, "done\n"}
  end

  test "streams exactly the byte allowance and only announces truncation once" do
    collector = start_collector()
    kept = :binary.copy("x", 51_200)

    advance(collector, 200)
    send_next(collector, {:data, kept <> "discarded"})
    assert_received {:shell_chunk, ^kept}
    assert_received {:shell_chunk, @stream_truncated}

    advance(collector, 400)
    send_next(collector, {:data, "also discarded"})
    assert {:ok, _} = finish(collector, 0)
    refute_received {:shell_chunk, _}
  end

  test "reassembles split UTF-8 across flushes and leaves a whole code point out at the cap" do
    collector = start_collector()
    kept = "€" <> :binary.copy("x", 51_196)
    <<0xE2, remaining::binary>> = kept

    advance(collector, 200)
    send_next(collector, {:data, <<0xE2>>})
    refute_received {:shell_chunk, _}

    advance(collector, 400)
    send_next(collector, {:data, remaining <> <<0xE2>>})
    assert_received {:shell_chunk, ^kept}

    advance(collector, 600)
    send_next(collector, {:data, <<0x82, 0xAC>>})
    assert_received {:shell_chunk, @stream_truncated}

    assert finish(collector, 0) == {:ok, binary_part(kept, 0, 768) <> "…"}
    refute_received {:shell_chunk, _}
  end

  test "continued output does not renew the deadline or turn a timeout into an observed exit" do
    %{id: id, task: task} = collector = start_collector()

    advance(collector, 400)
    send_next(collector, {:data, "before "})
    advance(collector, 999)
    send_next(collector, {:data, "timeout"})

    advance(collector, 1_000)
    FakeCommand.emit(task.pid, id, {:data, " not part of the result"})
    FakeCommand.emit(task.pid, id, {:exit_status, 0})

    assert await(task) == {:error, {:incomplete, :timeout, "before timeout"}}
    assert_received {:fake_command, ^id, :stopped}
    refute_received {:shell_exit, _}
  end

  defp start_collector(opts \\ []) do
    owner = self()
    id = make_ref()
    clock = :atomics.new(1, [])
    workspace = "/work"

    opts =
      Keyword.merge(opts,
        sandbox: %SandboxPolicy{workspace: workspace},
        command_backend: FakeCommand.backend(id),
        monotonic_ms: fn -> :atomics.get(clock, 1) end,
        on_output: fn chunk ->
          send(owner, {:shell_chunk, chunk})
          :ok
        end,
        on_exit_status: fn status ->
          send(owner, {:shell_exit, status})
          :ok
        end
      )

    task = Task.async(fn -> Shell.execute("fixture", workspace, 1, opts) end)
    assert_receive {:fake_command, ^id, :waiting}
    %{id: id, task: task, clock: clock}
  end

  defp advance(%{clock: clock}, now), do: :atomics.put(clock, 1, now)

  defp send_next(%{id: id, task: task}, event) do
    FakeCommand.emit(task.pid, id, event)
    assert_receive {:fake_command, ^id, :waiting}
  end

  defp finish(%{id: id, task: task}, status) do
    FakeCommand.emit(task.pid, id, {:exit_status, status})
    await(task)
  end

  defp await(task),
    do: Task.await(task, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
end
