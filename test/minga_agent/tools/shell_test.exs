defmodule MingaAgent.Tools.ShellTest do
  # Spawns shell OS processes, which must not run async.
  use ExUnit.Case, async: false

  alias Minga.Test.{FifoGate, ProcessTreeSignal}
  alias Minga.Test.ShellHarness, as: Shell

  @collector_debounce_ms 200
  # Real OS commands with wall-clock timeouts make these inherently slow (~500-1000ms).
  # Excluded from test.llm; runs in test.heavy and full suite.
  @moduletag :heavy

  setup do: %{tmp_dir: Minga.Test.TempDir.create!()}

  @external_command_timeout_seconds 15

  test "ordinary output includes a background writer after the shell exits", %{tmp_dir: dir} do
    leader = ProcessTreeSignal.open!(dir)
    writer = FifoGate.open!(dir)

    command =
      "#{ProcessTreeSignal.shell_open(leader)}; printf head; " <>
        "(exec 9>&-; #{FifoGate.shell_wait(writer)}; printf tail) & exit 0"

    task = Task.async(fn -> Shell.execute(command, dir, @external_command_timeout_seconds) end)
    assert ProcessTreeSignal.await_closed(leader) == ""
    FifoGate.release(writer)
    assert {:ok, "headtail"} = Task.await(task, wait_timeout())
  end

  test "an ordinary shell cannot queue unbounded output while its consumer stalls", %{
    tmp_dir: dir
  } do
    parent = self()
    signal = ProcessTreeSignal.open!(dir)
    flood = FifoGate.open!(dir)

    command = """
    #{ProcessTreeSignal.shell_open(signal)}
    trap '' TERM
    printf 'ready\\n'
    #{FifoGate.shell_wait(flood)}
    echo flooding >&9
    exec yes flood
    """

    {clock, monotonic_ms} = collector_clock()

    task =
      Task.async(fn ->
        Shell.execute(command, dir, @external_command_timeout_seconds,
          monotonic_ms: monotonic_ms,
          on_data: fn _ -> :atomics.put(clock, 1, @collector_debounce_ms) end,
          on_output: fn
            "ready\n" ->
              send(parent, :ready_to_flood)

              receive do
                :resume_output -> :ok
              end

            _other ->
              :ok
          end
        )
      end)

    assert_receive :ready_to_flood
    FifoGate.release(flood)
    signal = ProcessTreeSignal.await_line(signal, "flooding")
    # The producer is at the flood step; give it time to fill the stopped reader's pipe.
    Process.sleep(100)
    assert {:message_queue_len, queued} = Process.info(task.pid, :message_queue_len)
    assert queued <= 2
    expire_collector(clock)
    send(task.pid, :resume_output)
    assert {:error, {:incomplete, :timeout, "ready"}} = Task.await(task, wait_timeout())
    assert ProcessTreeSignal.await_closed(signal) == ""
  end

  test "a TERM-resistant background child cannot write after shell timeout", %{tmp_dir: dir} do
    signal = ProcessTreeSignal.open!(dir)
    write_gate = FifoGate.open!(dir)

    command = """
    #{ProcessTreeSignal.shell_open(signal)}
    (trap '' TERM; echo ready >&9; printf '\\n'; #{FifoGate.shell_wait(write_gate)}; printf late > late-effect) &
    wait
    """

    {clock, monotonic_ms} = collector_clock()

    task =
      Task.async(fn ->
        Shell.execute(command, dir, @external_command_timeout_seconds,
          monotonic_ms: monotonic_ms,
          on_data: fn _ -> expire_collector(clock) end
        )
      end)

    signal = ProcessTreeSignal.await_line(signal, "ready")
    assert {:error, {:incomplete, :timeout, ""}} = Task.await(task, wait_timeout())

    assert ProcessTreeSignal.await_closed(signal) == ""
    refute File.exists?(Path.join(dir, "late-effect"))
  end

  test "a shell worker exit closes the operation before its child can write", %{tmp_dir: dir} do
    parent = self()
    signal = ProcessTreeSignal.open!(dir)
    write_gate = FifoGate.open!(dir)
    replacement_gate = FifoGate.open!(dir)

    command = """
    #{ProcessTreeSignal.shell_open(signal)}
    (trap '' TERM; printf 'armed\\n'; #{FifoGate.shell_wait(write_gate)}; printf late > owner-exit-effect) &
    wait
    """

    {worker, monitor} =
      spawn_monitor(fn ->
        assert {:ok, port} = MingaAgent.Tools.Shell.Operation.open([command], dir, [])

        receive do
          {^port, {:data, "armed\n"}} ->
            send(parent, {:shell_child_armed, port})

            receive do
              {^port, {:exit_status, status}} ->
                flunk("shell exited before cancellation: #{status}")
            end

          {^port, message} ->
            flunk("shell did not report readiness: #{inspect(message)}")
        end
      end)

    assert_receive {:shell_child_armed, old_port}
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
    assert ProcessTreeSignal.await_closed(signal) == ""
    refute File.exists?(Path.join(dir, "owner-exit-effect"))

    # A delayed cancellation against the old Port must not affect its replacement.
    replacement_command =
      "printf 'replacement ready\\n'; #{FifoGate.shell_wait(replacement_gate)}; printf replacement"

    assert {:ok, replacement} =
             MingaAgent.Tools.Shell.Operation.open([replacement_command], dir, [])

    assert_receive {^replacement, {:data, "replacement ready\n"}}
    assert :ok = MingaAgent.Tools.Shell.Operation.cancel(old_port)
    assert :ok = MingaAgent.Tools.Shell.Operation.cancel(old_port)
    FifoGate.release(replacement_gate)
    assert_receive {^replacement, {:data, "replacement"}}
    assert_receive {^replacement, {:exit_status, 0}}
  end

  test "orphaned children that close stdout are terminated when the shell exits normally", %{
    tmp_dir: dir
  } do
    signal = ProcessTreeSignal.open!(dir)
    leader_gate = FifoGate.open!(dir)
    write_gate = FifoGate.open!(dir)

    # The child closes the output pipe before the leader exits, but keeps the death signal open.
    command = """
    #{ProcessTreeSignal.shell_open(signal)}
    (trap '' TERM; exec >/dev/null 2>&1; echo ready >&9; #{FifoGate.shell_wait(write_gate)}; printf late > orphan-effect) &
    #{FifoGate.shell_wait(leader_gate)}
    exit 0
    """

    task = Task.async(fn -> Shell.execute(command, dir, @external_command_timeout_seconds) end)
    signal = ProcessTreeSignal.await_line(signal, "ready")
    FifoGate.release(leader_gate)
    assert {:ok, ""} = Task.await(task, wait_timeout())
    assert ProcessTreeSignal.await_closed(signal) == ""
    refute File.exists?(Path.join(dir, "orphan-effect"))
  end

  test "aborting a shell task kills its descendant tree", %{tmp_dir: dir} do
    signal = ProcessTreeSignal.open!(dir)
    write_gate = FifoGate.open!(dir)

    command = """
    #{ProcessTreeSignal.shell_open(signal)}
    (trap '' TERM; echo ready >&9; #{FifoGate.shell_wait(write_gate)}; printf late > abort-effect) &
    wait
    """

    task =
      Task.async(fn ->
        Shell.execute(command, dir, @external_command_timeout_seconds)
      end)

    signal = ProcessTreeSignal.await_line(signal, "ready")

    # Abort the task (simulates session cancellation / worker death).
    Task.shutdown(task, :brutal_kill)

    assert ProcessTreeSignal.await_closed(signal) == ""
    refute File.exists?(Path.join(dir, "abort-effect"))
  end

  defp collector_clock do
    offset = :atomics.new(1, signed: false)
    {offset, fn -> System.monotonic_time(:millisecond) + :atomics.get(offset, 1) end}
  end

  defp expire_collector(clock),
    do: :atomics.put(clock, 1, @external_command_timeout_seconds * 1_000)

  describe "execute/3" do
    test "runs a simple command", %{tmp_dir: dir} do
      assert {:ok, output} = Shell.execute("echo hello", dir, 5)
      assert output == "hello"
    end

    test "returns exit code for failing commands", %{tmp_dir: dir} do
      assert {:ok, output} = Shell.execute("exit 42", dir, 5)
      assert output =~ "[exit code: 42]"
    end

    test "captures stderr in the output", %{tmp_dir: dir} do
      assert {:ok, output} = Shell.execute("echo error >&2", dir, 5)
      assert output =~ "error"
    end

    test "keeps the head and the tail of verbose output, with a marker between them", %{
      tmp_dir: dir
    } do
      line = :binary.copy("x", 99) <> "\n"
      bytes = :binary.copy(line, 700) <> "last line\n"
      File.write!(Path.join(dir, "verbose.txt"), bytes)

      assert {:ok, output} =
               Shell.execute("cat verbose.txt; echo exit-status-is-separate", dir, 5)

      assert String.starts_with?(output, binary_part(bytes, 0, 20_480))
      assert output =~ ~r/\[\.\.\. \d+ bytes of output omitted \.\.\.\]/
      assert String.ends_with?(output, "last line\nexit-status-is-separate")
      assert byte_size(output) <= 51_200 + 64
    end

    test "keeps a command running past the view budget instead of stopping it", %{tmp_dir: dir} do
      assert {:ok, output} =
               Shell.execute("yes line | head -n 20000; echo finished", dir, 5)

      assert String.ends_with?(output, "line\nfinished")
    end

    test "cuts lines over 768 bytes with an ellipsis and drops the rest of the line", %{
      tmp_dir: dir
    } do
      File.write!(Path.join(dir, "wide.txt"), :binary.copy("w", 2_000) <> "\nnext\n")
      assert {:ok, output} = Shell.execute("cat wide.txt", dir, 5)

      assert output == :binary.copy("w", 768) <> "…\nnext"
    end

    test "preserves valid UTF-8 when truncating multibyte output", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "utf8.txt"), :binary.copy(:binary.copy("€", 100) <> "\n", 300))
      assert {:ok, output} = Shell.execute("cat utf8.txt", dir, 5)

      assert String.valid?(output)
      assert output =~ "€"
      assert output =~ "bytes of output omitted"
      assert is_binary(JSON.encode!(%{output: output}))
    end

    test "runs in the specified directory", %{tmp_dir: dir} do
      assert {:ok, output} = Shell.execute("pwd", dir, 5)
      assert {:ok, canonical} = Minga.Project.Root.canonical_path(dir)
      assert {:ok, ^canonical} = Minga.Project.Root.canonical_path(output)
    end

    test "supports shell features like pipes", %{tmp_dir: dir} do
      assert {:ok, output} = Shell.execute("echo 'a b c' | tr ' ' '\\n' | wc -l", dir, 5)
      assert String.trim(output) == "3"
    end

    test "disables the pager with the sandbox off", %{tmp_dir: dir} do
      # The suite turns the sandbox on; this is about the path without it.
      {:ok, false} = Minga.Config.Options.set(:agent_sandbox_enabled, false)
      on_exit(fn -> Minga.Config.Options.set(:agent_sandbox_enabled, true) end)
      refute MingaAgent.Tools.SandboxBackend.Resolver.enabled?()

      # git log would normally open a pager, but our env sets PAGER=cat
      assert {:ok, output} = Shell.execute(~S|echo "$PAGER $GIT_PAGER $TERM"|, dir, 5)
      assert String.trim(output) == "cat cat dumb"
    end
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
