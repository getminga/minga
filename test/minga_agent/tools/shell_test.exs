defmodule MingaAgent.Tools.ShellTest do
  # Spawns shell OS processes, which must not run async.
  use ExUnit.Case, async: false

  alias Minga.Test.ShellHarness, as: Shell

  @collector_debounce_ms 200
  # Real OS commands with wall-clock timeouts make these inherently slow (~500-1000ms).
  # Excluded from test.llm; runs in test.heavy and full suite.
  @moduletag :heavy

  setup do: %{tmp_dir: Minga.Test.TempDir.create!()}

  @external_command_timeout_seconds 15

  test "ordinary output includes a background writer after the shell exits", %{tmp_dir: dir} do
    command = ~S"""
    printf head
    parent=$$
    (
      # The helper keeps the shell leader waitable until output drains.
      while :; do
        case "$(ps -p "$parent" -o stat=)" in
          *Z*|'') break ;;
        esac
        sleep 0.01
      done
      printf tail
    ) &
    exit 0
    """

    assert {:ok, "headtail"} = Shell.execute(command, dir, @external_command_timeout_seconds)
  end

  test "an ordinary shell cannot queue unbounded output while its consumer stalls", %{
    tmp_dir: dir
  } do
    parent = self()

    command = """
    trap '' TERM
    printf 'ready\\n'
    while [ ! -f flood ]; do sleep 0.01; done
    printf 'flooding' > flood-ready
    exec yes flood
    """

    {clock, monotonic_ms} = collector_clock(@collector_debounce_ms)

    task =
      Task.async(fn ->
        Shell.execute(command, dir, @external_command_timeout_seconds,
          monotonic_ms: monotonic_ms,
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
    File.write!(Path.join(dir, "flood"), "")
    assert poll_file(Path.join(dir, "flood-ready"))
    # The producer is at the flood step; give it time to fill the stopped reader's pipe.
    Process.sleep(100)
    assert {:message_queue_len, queued} = Process.info(task.pid, :message_queue_len)
    assert queued <= 2
    expire_collector(clock)
    send(task.pid, :resume_output)
    assert {:error, {:incomplete, :timeout, "ready"}} = Task.await(task, wait_timeout())
  end

  test "a TERM-resistant background child cannot write after shell timeout", %{tmp_dir: dir} do
    command = """
    sh -c 'trap "" TERM; echo $$ > child-pid; printf ready > child-ready; sleep 2; printf late > late-effect' &
    wait
    """

    {clock, monotonic_ms} = collector_clock()

    task =
      Task.async(fn ->
        Shell.execute(command, dir, @external_command_timeout_seconds, monotonic_ms: monotonic_ms)
      end)

    assert poll_file(Path.join(dir, "child-ready"))
    assert File.read!(Path.join(dir, "child-ready")) == "ready"
    expire_collector(clock)
    assert {:error, {:incomplete, :timeout, ""}} = Task.await(task, wait_timeout())

    assert_child_exited(dir)
    refute File.exists?(Path.join(dir, "late-effect"))
  end

  test "a shell worker exit closes the operation before its child can write", %{tmp_dir: dir} do
    parent = self()

    command = """
    sh -c 'trap "" TERM; echo $$ > child-pid; printf "armed\\n"; sleep 2; printf late > owner-exit-effect' &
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

    # A delayed cancellation against the old Port must not affect its replacement.
    replacement_command =
      "while [ ! -f release-replacement ]; do sleep 0.05; done; printf replacement"

    assert {:ok, replacement} =
             MingaAgent.Tools.Shell.Operation.open([replacement_command], dir, [])

    assert :ok = MingaAgent.Tools.Shell.Operation.cancel(old_port)
    assert :ok = MingaAgent.Tools.Shell.Operation.cancel(old_port)
    File.write!(Path.join(dir, "release-replacement"), "")
    assert_receive {^replacement, {:data, "replacement"}}
    assert_receive {^replacement, {:exit_status, 0}}

    assert_child_exited(dir)
    refute File.exists?(Path.join(dir, "owner-exit-effect"))
  end

  test "orphaned children that close stdout are terminated when the shell exits normally", %{
    tmp_dir: dir
  } do
    # The background child redirects stdout so the FIFO drains immediately.
    # Without process-group cleanup on the normal-exit path, it would survive
    # indefinitely and write the sentinel file.
    command = """
    sh -c 'trap "" TERM; exec >/dev/null 2>&1; echo $$ > child-pid; printf ready > orphan-ready; sleep 2; printf late > orphan-effect' &
    while [ ! -f orphan-ready ]; do sleep 0.01; done
    exit 0
    """

    assert {:ok, _output} = Shell.execute(command, dir, @external_command_timeout_seconds)
    assert File.exists?(Path.join(dir, "orphan-ready"))

    assert_child_exited(dir)
    refute File.exists?(Path.join(dir, "orphan-effect"))
  end

  test "aborting a shell task kills its descendant tree", %{tmp_dir: dir} do
    ready_path = Path.join(dir, "abort-ready")
    effect_path = Path.join(dir, "abort-effect")

    command = """
    sh -c 'trap "" TERM; echo $$ > child-pid; printf ready > abort-ready; sleep 2; printf late > abort-effect' &
    wait
    """

    task =
      Task.async(fn ->
        Shell.execute(command, dir, @external_command_timeout_seconds)
      end)

    # Wait for the background child to signal readiness.
    assert poll_file(ready_path), "background child did not start"

    # Abort the task (simulates session cancellation / worker death).
    Task.shutdown(task, :brutal_kill)

    assert_child_exited(dir)
    refute File.exists?(effect_path)
  end

  defp assert_child_exited(dir) do
    pid = dir |> Path.join("child-pid") |> File.read!() |> String.trim()
    assert {number, ""} = Integer.parse(pid)
    assert number > 0
    deadline = System.monotonic_time(:millisecond) + wait_timeout()
    assert child_exited?(pid, deadline), "shell child #{pid} survived cleanup"
  end

  defp child_exited?(pid, deadline) do
    case System.cmd("ps", ["-p", pid, "-o", "stat="], stderr_to_stdout: true) do
      {"", 1} ->
        true

      {status, 0} ->
        cond do
          String.starts_with?(String.trim_leading(status), "Z") ->
            true

          System.monotonic_time(:millisecond) >= deadline ->
            false

          true ->
            Process.sleep(25)
            child_exited?(pid, deadline)
        end

      {output, exit_status} ->
        flunk("could not check shell child #{pid}: ps exited #{exit_status}: #{output}")
    end
  end

  defp poll_file(path) do
    deadline = System.monotonic_time(:millisecond) + wait_timeout()
    poll_file_loop(path, deadline)
  end

  defp poll_file_loop(path, deadline) do
    case File.read(path) do
      {:ok, <<_first, _rest::binary>>} ->
        true

      _not_ready ->
        if System.monotonic_time(:millisecond) >= deadline do
          false
        else
          Process.sleep(10)
          poll_file_loop(path, deadline)
        end
    end
  end

  defp collector_clock(initial_offset \\ 0) do
    offset = :atomics.new(1, signed: false)
    :atomics.put(offset, 1, initial_offset)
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
