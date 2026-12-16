defmodule MingaAgent.Tools.RetainedShellProcessTest do
  # Runs real shell producers through the native output reader and hook runner, which must not run async.
  use ExUnit.Case, async: false

  @moduletag :heavy

  alias Minga.Test.FifoGate
  alias Minga.Test.ProcessTreeSignal
  alias Minga.Test.ShellHarness, as: Shell
  alias MingaAgent.ArtifactQuota
  alias MingaAgent.ArtifactStore
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tools.FetchOutput
  alias MingaAgent.Tools.OutputLimit
  alias MingaAgent.Tools.ProcessBackend.System, as: SystemBackend
  alias MingaAgent.Tool.Output

  # The real output transport and process teardown. What the shell decides from the output (previews, quotas,
  # deadlines, storage failures) is covered against a fake producer in `RetainedShellCaptureTest`.

  setup do: %{tmp_dir: Minga.Test.TempDir.create!()}

  # Gated producers cannot exit until the test releases them, so the only other end is this deadline.
  @gated_producer_secs 30

  # Let ExUnit detect a transport hang before the shell deadline. This test checks byte identity, not speed.
  @tag timeout: 60_000
  test "retained raw stdout and stderr preserve whitespace, Unicode and binary identity", %{
    tmp_dir: root
  } do
    store = start_store(root)

    for {id, bytes} <- [
          {"whitespace", "hello λ\t \r\n\n"},
          {"binary", <<0, 255, "💾"::binary, 254, 9, 32, 10>>}
        ] do
      File.write!(Path.join(root, id), bytes)
      ctx = context(root, store, id)
      parent = self()

      assert {:ok, output} =
               SystemBackend.shell("cat #{id}; printf 'stderr \\t\\n' >&2; exit 42", root, 120,
                 artifact_store: store,
                 capture_key: ctx.capture_key,
                 on_output: fn chunk ->
                   send(parent, {:chunk, chunk})
                   :ok
                 end
               )

      expected = bytes <> "stderr \t\n"
      assert output.capture == :complete
      assert output.reference.bytes == byte_size(expected)
      assert String.valid?(output.view)
      assert output.view =~ "[exit code: 42]"
      assert byte_size(output.view) <= OutputLimit.default_max_bytes()
      assert fetch_all(ctx, output.reference) == expected
      assert chunks() =~ "[exit code: 42]"
    end
  end

  test "retained output includes a background writer after the shell exits", %{tmp_dir: root} do
    store = start_store(root)
    ctx = context(root, store, "background")
    gate = FifoGate.open!(root)
    # Only the shell holds the signal open, so it closes when the shell has exited.
    signal = ProcessTreeSignal.open!(root)

    command =
      "#{ProcessTreeSignal.shell_open(signal)}; printf head; " <>
        "(exec 9>&-; #{FifoGate.shell_wait(gate)}; printf tail) & exit 0"

    task =
      Task.async(fn -> Shell.capture(command, root, @gated_producer_secs, capture_opts(ctx)) end)

    # The shell has exited, and its background writer has not written yet.
    assert ProcessTreeSignal.await_closed(signal) == ""
    FifoGate.release(gate)

    assert {:ok, %Output{capture: :complete} = output} = Task.await(task, wait_timeout())
    assert fetch_all(ctx, output.reference, :ok) == "headtail"
  end

  test "at the deadline the whole producer group is killed, even a child that ignores TERM", %{
    tmp_dir: root
  } do
    store = start_store(root)
    ctx = context(root, store, "timeout")
    signal = ProcessTreeSignal.open!(root)
    {clock, clock_opts} = capture_clock()

    # The child holds the signal open and ignores TERM, so the signal closes only when KILL reaches it.
    command = """
    #{ProcessTreeSignal.shell_open(signal)}
    sh -c 'trap "" TERM; printf "before timeout \\t\\n"; exec sleep 60' &
    wait
    """

    assert {:error, %Output{capture: {:incomplete, :timeout}} = output} =
             Shell.capture(
               command,
               root,
               @gated_producer_secs,
               Keyword.put(capture_opts(ctx) ++ clock_opts, :on_output, fn _ ->
                 :atomics.put(clock, 1, @gated_producer_secs * 1_000)
               end)
             )

    assert output.view == "before timeout \t\n\n[command timed out]"
    assert fetch_all(ctx, output.reference, :error) == "before timeout \t\n"
    assert ProcessTreeSignal.await_closed(signal) == ""
  end

  test "bootstrap failure reports an incomplete empty capture without invented stdout", %{
    tmp_dir: root
  } do
    store = start_store(root)
    ctx = context(root, store, "bad-cwd")

    assert {:error, %Output{capture: {:incomplete, :capture_failed}} = output} =
             Shell.capture(
               "printf should-not-run",
               Path.join(root, "missing"),
               5,
               capture_opts(ctx)
             )

    assert output.view =~ "output_bootstrap"
    assert output.reference.bytes == 0
    assert fetch_all(ctx, output.reference, :error) == ""
  end

  test "a blocked store backpressures a fast producer instead of filling the worker mailbox", %{
    tmp_dir: root
  } do
    parent = self()

    injector = fn
      :before_blob_write ->
        unless Process.get(:blocked_first_append, false) do
          Process.put(:blocked_first_append, true)
          send(parent, {:append_waiting, self()})

          receive do
            :release_append -> :ok
          end
        end

        :ok

      _point ->
        :ok
    end

    store =
      start_store(root,
        limits: [capture_bytes: 65_536, image_bytes: 65_536],
        fault_injector: injector
      )

    bytes = :binary.copy("fast producer output\n", 400_000)
    File.write!(Path.join(root, "fast-output"), bytes)
    ctx = context(root, store, "backpressure")
    supervisor = start_supervised!(Task.Supervisor)

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Shell.capture(
          "cat fast-output; printf done > producer-finished",
          root,
          5,
          capture_opts(ctx)
        )
      end)

    assert_receive {:append_waiting, ^store}

    # The store latch stays closed while the real producer has a scheduling turn. Backpressure is the absence of
    # progress, so this one check waits a fixed turn rather than for an event.
    Process.send_after(self(), :sample_blocked_mailbox, 100)
    assert_receive :sample_blocked_mailbox
    assert {:messages, messages} = Process.info(task.pid, :messages)

    queued_bytes =
      Enum.reduce(messages, 0, fn
        {_port, {:data, data}}, count when is_binary(data) -> count + byte_size(data)
        _message, count -> count
      end)

    assert queued_bytes <= 65_537
    assert Enum.count_until(messages, 5) <= 4
    refute File.exists?(Path.join(root, "producer-finished"))
    send(store, :release_append)

    assert {:error, %Output{capture: {:incomplete, :capture_byte_limit}} = output} =
             Task.await(task, wait_timeout())

    assert output.reference.bytes > 0

    assert fetch_all(ctx, output.reference, :error) ==
             binary_part(bytes, 0, output.reference.bytes)
  end

  test "small output reaches the stream before the command exits rather than waiting for a full reader chunk",
       %{tmp_dir: root} do
    store = start_store(root)
    ctx = context(root, store, "incremental")
    gate = FifoGate.open!(root)
    parent = self()

    task =
      Task.async(fn ->
        Shell.capture(
          "printf 'early\\n'; #{FifoGate.shell_wait(gate)}; printf 'late\\n'",
          root,
          @gated_producer_secs,
          Keyword.merge(capture_opts(ctx),
            on_output: fn chunk ->
              send(parent, {:chunk, chunk})
              :ok
            end
          )
        )
      end)

    # The producer is held at the gate, so this output arrived while it was still running.
    assert_receive {:chunk, "early\n"}
    FifoGate.release(gate)
    assert {:ok, output} = Task.await(task, wait_timeout())
    assert output.view == "early\nlate\n"
    assert fetch_all(ctx, output.reference) == "early\nlate\n"
  end

  test "reader EOF alone cannot complete a producer that is still running", %{tmp_dir: root} do
    store = start_store(root)
    ctx = context(root, store, "eof-first")
    gate = FifoGate.open!(root)
    parent = self()

    task =
      Task.async(fn ->
        Shell.capture(
          "printf 'before eof\\n'; exec 1>&- 2>&-; #{FifoGate.shell_wait(gate)}; exit 42",
          root,
          @gated_producer_secs,
          Keyword.merge(capture_opts(ctx),
            on_output: fn chunk ->
              send(parent, {:chunk, chunk})
              :ok
            end
          )
        )
      end)

    assert_receive {:chunk, "before eof\n"}
    # The producer closed its output and is held at the gate, so the capture cannot have ended.
    assert Task.yield(task, 0) == nil
    FifoGate.release(gate)
    assert {:ok, output} = Task.await(task, wait_timeout())
    assert output.view == "before eof\n\n[exit code: 42]"
    assert fetch_all(ctx, output.reference) == "before eof\n"
  end

  test "missing or non-speaking companion refuses before the producer starts", %{tmp_dir: root} do
    store = start_store(root)

    for {id, helper} <- [
          {"missing-helper", Path.join(root, "missing-helper")},
          {"dead-helper", "/bin/true"}
        ] do
      ctx = context(root, store, id)

      assert {:error, %Output{capture: {:incomplete, :capture_failed}} = output} =
               Shell.capture(
                 "touch producer-ran",
                 root,
                 5,
                 Keyword.put(capture_opts(ctx), :helper_path, helper)
               )

      assert output.reference.bytes == 0
      assert output.view =~ "output_reader"
      refute File.exists?(Path.join(root, "producer-ran"))
      assert fetch_all(ctx, output.reference, :error) == ""
    end
  end

  test "reader death after an admitted append preserves the exact durable prefix", %{
    tmp_dir: root
  } do
    parent = self()

    injector = fn
      :before_blob_write ->
        send(parent, {:append_waiting, self()})

        receive do
          :release_append -> :ok
        end

      _point ->
        :ok
    end

    store = start_store(root, fault_injector: injector)
    bytes = :binary.copy("retained prefix λ\n", 10_000)
    File.write!(Path.join(root, "reader-death-output"), bytes)
    ctx = context(root, store, "reader-death")
    supervisor = start_supervised!(Task.Supervisor)

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Shell.capture("cat reader-death-output", root, 5, capture_opts(ctx))
      end)

    assert_receive {:append_waiting, ^store}
    assert {:links, links} = Process.info(task.pid, :links)

    helper =
      Enum.find(links, fn
        port when is_port(port) ->
          case Port.info(port, :name) do
            {:name, name} ->
              List.to_string(name) |> String.ends_with?("minga-shell-output-reader")

            nil ->
              false
          end

        _link ->
          false
      end)

    assert is_port(helper)
    assert Port.close(helper)
    send(store, :release_append)

    assert {:error, %Output{capture: {:incomplete, :capture_failed}} = output} =
             Task.await(task, wait_timeout())

    assert output.reference.bytes > 0
    assert output.view =~ "output_reader"

    assert fetch_all(ctx, output.reference, :error) ==
             binary_part(bytes, 0, output.reference.bytes)
  end

  defp start_store(root, opts \\ []) do
    limits = Keyword.get(opts, :limits, [])
    synchronous = Keyword.get(opts, :synchronous, :off)

    quota =
      start_supervised!(
        Supervisor.child_spec(
          {ArtifactQuota, root: root, limits: limits, synchronous: synchronous},
          id: {:quota, make_ref()},
          restart: :temporary
        )
      )

    start_supervised!(
      Supervisor.child_spec(
        {ArtifactStore,
         [root: root, quota: quota, session_id: "retained-shell", synchronous: synchronous] ++
           opts},
        id: {:store, make_ref()},
        restart: :temporary
      )
    )
  end

  defp context(root, store, id) do
    Context.new(
      project_root: root,
      artifact_store: store,
      capture_key: {:delivery, "checkpoint", id}
    )
  end

  defp capture_opts(ctx), do: [artifact_store: ctx.artifact_store, capture_key: ctx.capture_key]

  defp capture_clock do
    offset = :atomics.new(1, signed: false)

    {offset,
     [monotonic_ms: fn -> System.monotonic_time(:millisecond) + :atomics.get(offset, 1) end]}
  end

  defp fetch_all(ctx, reference, tag \\ :ok) do
    starts =
      if reference.bytes == 0, do: [0], else: Enum.to_list(0..(reference.bytes - 1)//51_200)

    Enum.map_join(starts, fn start ->
      assert {^tag, output} =
               FetchOutput.execute(ctx, %{
                 "reference" =>
                   Map.new(Map.from_struct(reference), fn {key, value} ->
                     {Atom.to_string(key), value}
                   end),
                 "unit" => "bytes",
                 "start" => start,
                 "count" => min(51_200, reference.bytes - start)
               })

      case output.view do
        "[base64; bytes=" <> _ ->
          output.view |> String.split("\n", parts: 2) |> List.last() |> Base.decode64!()

        text ->
          text
      end
    end)
  end

  defp chunks(acc \\ []) do
    receive do
      {:chunk, chunk} -> chunks([chunk | acc])
    after
      0 -> acc |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
