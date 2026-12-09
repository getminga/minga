defmodule MingaAgent.Tools.RetainedShellCaptureTest do
  use ExUnit.Case, async: true

  alias Minga.Test.FakeCommand
  alias Minga.Test.ShellHarness, as: Shell
  alias MingaAgent.ArtifactQuota
  alias MingaAgent.ArtifactStore
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tools.FetchOutput

  # What the shell tool decides about retained output: what it stores, what the model sees, and when it stops the
  # producer. The producer is a fake that delivers output, exit and timeouts only when the test sends them, on a clock
  # the test owns. `RetainedShellProcessTest` covers the real output transport and the real process kill.

  setup do
    clock = :atomics.new(1, signed: true)
    id = make_ref()

    # Built here, in the test process, so the fake reports to the test even when the shell runs in a task.
    %{root: Minga.Test.TempDir.create!(), clock: clock, id: id, backend: FakeCommand.backend(id)}
  end

  test "the full output is retained while the model and the stream see bounded views", ctx do
    store = start_store(ctx.root)
    bytes = String.duplicate("0123456789abcdef retained-output\n", 4096)
    assert byte_size(bytes) == 135_168
    parent = self()
    # The output arrives in chunks no larger than the real reader delivers.
    FakeCommand.script(ctx.id, chunks(bytes, 65_536))
    FakeCommand.script(ctx.id, [{:exit_status, 0}])

    assert {:ok, %Output{} = output} =
             capture(ctx, store, "large-output",
               on_output: fn chunk ->
                 send(parent, {:chunk, chunk})
                 :ok
               end
             )

    assert output.capture == :complete
    assert output.reference.bytes == 135_168

    assert output.reference.sha256 ==
             "eaa4d3845aacc50b2183d297f70a5f917c717ae06961fabff337ace060ac5219"

    # The model reads the first 20 KiB and the last 30 KiB, with a marker where the middle was left out.
    assert output.view ==
             binary_part(bytes, 0, 20_480) <>
               "\n\n[... 83968 bytes of output omitted ...]\n\n" <>
               binary_part(bytes, 135_168 - 30_720, 30_720)

    assert output.presentation == {:truncated, 83_968}
    assert output.selection.kind == :full
    assert output.selection.count == 135_168
    assert output.selection.total == 135_168
    assert streamed() == binary_part(bytes, 0, 51_200) <> "\n\n[stream truncated at 51KB]\n"
    assert fetch_all(store, output.reference) == bytes

    assert {:ok, %{reference: reference, capture: :complete}} =
             ArtifactStore.lookup_delivery(store, delivery_key("large-output"))

    assert reference == output.reference
    # One producer ran, and it was not stopped: it exited.
    assert_received {:fake_command, id, :started, _info}
    refute_received {:fake_command, ^id, :started, _info}
    refute_received {:fake_command, ^id, :stopped}
  end

  test "a nonzero exit keeps the full capture and reports the exit code apart from the bytes",
       ctx do
    store = start_store(ctx.root)
    FakeCommand.script(ctx.id, [{:data, "hello λ\t \r\n\n"}, {:exit_status, 42}])

    assert {:ok, %Output{capture: :complete} = output} = capture(ctx, store, "exit")
    assert output.view =~ "[exit code: 42]"
    assert fetch_all(store, output.reference) == "hello λ\t \r\n\n"
  end

  test "crossing the capture quota stops the producer and exposes only its retained prefix",
       ctx do
    store = start_store(ctx.root, limits: [capture_bytes: 65_536, image_bytes: 65_536])
    bytes = String.duplicate("abcdef \n", 30_000)
    FakeCommand.script(ctx.id, chunks(bytes, 65_536))
    FakeCommand.script(ctx.id, [{:exit_status, 0}])

    assert {:error,
            %Output{capture: {:incomplete, :capture_byte_limit}, selection: selection} = output} =
             capture(ctx, store, "quota")

    assert selection.kind == :captured_prefix
    assert selection.total == :unknown
    assert output.reference.bytes > 0
    assert output.reference.bytes <= 65_536
    # 50 KiB of output, the omission marker and the status line.
    assert byte_size(output.view) <= 51_200 + 256
    assert output.view =~ "capture incomplete: :capture_byte_limit"

    assert fetch_all(store, output.reference, :error) ==
             binary_part(bytes, 0, output.reference.bytes)

    assert_received {:fake_command, _id, :stopped}
  end

  test "at the deadline the producer is stopped and the exact retained prefix is kept, without the notice",
       ctx do
    store = start_store(ctx.root)
    task = Task.async(fn -> capture(ctx, store, "timeout") end)
    pid = await_command(ctx.id)
    FakeCommand.emit(pid, ctx.id, {:data, "before timeout \t\n"})
    assert_receive {:fake_command, _id, :waiting}

    # The deadline passes on the shell's clock, and the producer's next wait ends.
    expire(ctx.clock)
    FakeCommand.emit(pid, ctx.id, :timeout)

    assert {:error, %Output{capture: {:incomplete, :timeout}} = output} =
             Task.await(task, wait_timeout())

    assert output.view == "before timeout \t\n\n[command timed out]"
    assert output.selection.kind == :captured_prefix
    assert fetch_all(store, output.reference, :error) == "before timeout \t\n"
    assert_received {:fake_command, _id, :stopped}
  end

  test "an append crossing the deadline cannot accept a queued successful exit", ctx do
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

    store = start_store(ctx.root, fault_injector: injector)
    task = Task.async(fn -> capture(ctx, store, "slow-append") end)
    pid = await_command(ctx.id)
    FakeCommand.emit(pid, ctx.id, {:data, "slow durable prefix"})
    assert_receive {:append_waiting, ^store}

    # The producer has exited successfully while the collector is still handling its last append.
    FakeCommand.emit(pid, ctx.id, {:exit_status, 0})
    expire(ctx.clock)
    send(store, :release_append)

    assert {:error, %Output{capture: {:incomplete, :timeout}} = output} =
             Task.await(task, wait_timeout())

    assert output.view == "slow durable prefix\n[command timed out]"
    assert output.selection.kind == :captured_prefix
    assert fetch_all(store, output.reference, :error) == "slow durable prefix"
  end

  test "missing or dead retention refuses before the producer runs", ctx do
    dead = spawn(fn -> :ok end)
    monitor = Process.monitor(dead)
    assert_receive {:DOWN, ^monitor, :process, ^dead, _}

    for opts <- [
          [],
          [artifact_store: nil, capture_key: {:delivery, "cp", "nil"}],
          [artifact_store: dead, capture_key: {:delivery, "cp", "dead"}]
        ] do
      assert {:error, :retention_unavailable} =
               Shell.capture("touch producer-ran", ctx.root, 5, [
                 {:command_backend, ctx.backend} | opts
               ])
    end

    refute_received {:fake_command, _id, :started, _info}
  end

  test "quota refusal before startup does not start the producer", ctx do
    store = start_store(ctx.root, limits: [session_artifacts: 1])
    FakeCommand.script(ctx.id, [{:data, "first"}, {:exit_status, 0}])
    assert {:ok, _output} = capture(ctx, store, "first")
    assert_received {:fake_command, _id, :started, _info}

    assert {:error, :session_artifact_limit} = capture(ctx, store, "second")
    refute_received {:fake_command, _id, :started, _info}
  end

  test "disk full returns a fetchable incomplete prefix instead of success", ctx do
    store = start_store(ctx.root, fault_injector: %{before_blob_write: {:error, :enospc}})
    FakeCommand.script(ctx.id, [{:data, "not durable"}, {:exit_status, 0}])

    assert {:error, %Output{capture: {:incomplete, :disk_full}} = output} =
             capture(ctx, store, "disk-full")

    assert output.reference.bytes == 0
    assert output.view =~ "capture incomplete: :disk_full"
    assert fetch_all(store, output.reference, :error) == ""
    assert_received {:fake_command, _id, :stopped}
  end

  test "storage failure after producer startup is not a successful retained output", ctx do
    store = start_store(ctx.root, fault_injector: %{before_blob_write: {:error, :eio}})
    FakeCommand.script(ctx.id, [{:data, "bytes"}, {:exit_status, 0}])

    assert {:error, %Output{capture: {:incomplete, :capture_failed}} = output} =
             capture(ctx, store, "io-failure")

    assert output.reference.bytes == 0
    assert fetch_all(store, output.reference, :error) == ""
    assert_received {:fake_command, _id, :stopped}
  end

  test "a transport failure keeps the exact durable prefix and reports an incomplete capture",
       ctx do
    store = start_store(ctx.root)
    FakeCommand.script(ctx.id, [{:data, "retained prefix λ\n"}, {:error, :reader_died}])

    assert {:error, %Output{capture: {:incomplete, :capture_failed}} = output} =
             capture(ctx, store, "reader-death")

    assert output.view =~ "output transport failed"
    assert fetch_all(store, output.reference, :error) == "retained prefix λ\n"
    assert_received {:fake_command, _id, :stopped}
  end

  test "small output is streamed one debounce window after it arrives, before the command exits",
       ctx do
    store = start_store(ctx.root)
    parent = self()

    task =
      Task.async(fn ->
        capture(ctx, store, "incremental",
          on_output: fn chunk ->
            send(parent, {:chunk, chunk})
            :ok
          end
        )
      end)

    pid = await_command(ctx.id)
    FakeCommand.emit(pid, ctx.id, {:data, "early\n"})
    assert_receive {:fake_command, _id, :waiting}
    refute_received {:chunk, _chunk}

    # One debounce window passes on the shell's clock while the producer is quiet.
    :atomics.put(ctx.clock, 1, 200)
    FakeCommand.emit(pid, ctx.id, :timeout)
    assert_receive {:chunk, "early\n"}
    assert_receive {:fake_command, _id, :waiting}

    FakeCommand.emit(pid, ctx.id, {:data, "late\n"})
    FakeCommand.emit(pid, ctx.id, {:exit_status, 0})
    assert {:ok, output} = Task.await(task, wait_timeout())
    assert output.view == "early\nlate\n"
    assert fetch_all(store, output.reference) == "early\nlate\n"
  end

  defp capture(ctx, store, key, opts \\ []) do
    opts =
      [
        artifact_store: store,
        capture_key: delivery_key(key),
        command_backend: ctx.backend,
        monotonic_ms: fn -> :atomics.get(ctx.clock, 1) end
      ] ++ opts

    Shell.capture("producer", ctx.root, 30, opts)
  end

  defp expire(clock), do: :atomics.put(clock, 1, 30_000)

  defp delivery_key(key), do: {:delivery, "checkpoint", key}

  defp await_command(id) do
    assert_receive {:fake_command, ^id, :started, %{pid: pid}}
    assert_receive {:fake_command, ^id, :waiting}
    pid
  end

  defp chunks(<<>>, _size), do: []

  defp chunks(bytes, size) when byte_size(bytes) <= size, do: [{:data, bytes}]

  defp chunks(bytes, size) do
    <<chunk::binary-size(^size), rest::binary>> = bytes
    [{:data, chunk} | chunks(rest, size)]
  end

  defp start_store(root, opts \\ []) do
    limits = Keyword.get(opts, :limits, [])

    quota =
      start_supervised!(
        Supervisor.child_spec({ArtifactQuota, root: root, limits: limits},
          id: {:quota, make_ref()},
          restart: :temporary
        )
      )

    start_supervised!(
      Supervisor.child_spec(
        {ArtifactStore, [root: root, quota: quota, session_id: "retained-shell"] ++ opts},
        id: {:store, make_ref()},
        restart: :temporary
      )
    )
  end

  defp fetch_all(store, reference, tag \\ :ok) do
    ctx = Context.new(project_root: "/", artifact_store: store)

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

  defp streamed(acc \\ []) do
    receive do
      {:chunk, chunk} -> streamed([chunk | acc])
    after
      0 -> acc |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
