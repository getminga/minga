Code.require_file("../../../scripts/drive/load.exs", __DIR__)

defmodule Drive.InstanceTest do
  # These checks deliberately start real, independently grouped OS processes.
  use ExUnit.Case, async: false

  alias Drive.Instance

  @moduletag timeout: 40_000
  @wait 30_000

  # A test-owned TCP connection is both a readiness signal and proof of process
  # exit: the peer gets EOF when the kernel closes the child's last descriptor.
  # In the other direction, losing the test also ends the child, even if a test
  # fails before the driver's teardown can take effect.
  @app ~S'''
  [watch_port, mode, driver_path, parent_port] = System.argv()
  {:ok, watch} = :gen_tcp.connect({127, 0, 0, 1}, String.to_integer(watch_port), [:binary, active: false, packet: :line])
  if mode != "term_exit" do
    {:ok, _} = System.trap_signal(:sigterm, fn -> :ok end)
  end

  spawn(fn ->
    probe = fn probe ->
      case :gen_tcp.recv(watch, 0) do
        {:ok, line} -> :ok = :gen_tcp.send(watch, line); probe.(probe)
        {:error, :closed} -> System.halt(0)
      end
    end
    probe.(probe)
  end)

  if mode in ["waiting", "term_exit"] do
    :ok = :gen_tcp.send(watch, [System.pid(), "\n"])
    Process.sleep(:infinity)
  end

  {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, packet: :line, ifaddr: {:local, driver_path}])
  :ok = :gen_tcp.send(watch, [System.pid(), "\n"])
  {:ok, driver} = :gen_tcp.accept(listener)

  respond = fn respond ->
    case :gen_tcp.recv(driver, 0) do
      {:ok, line} ->
        request = JSON.decode!(line)

        reply = case request["action"] do
          "quit" ->
            :ok = :gen_tcp.send(watch, "quit\n")
            if parent_port != "0" do
              {:ok, parent} = :gen_tcp.connect({127, 0, 0, 1}, String.to_integer(parent_port), [])
              :gen_tcp.close(parent)
            end
            %{"ok" => true}
          "finish" ->
            # The real assertion waits for the launcher, not the request reply.
            Process.send_after(self(), {:finish, request["status"]}, 30)
            %{"ok" => true}
          "resize" -> %{"ok" => true, "width" => request["width"], "height" => request["height"]}
          "waitFrame" -> %{"ok" => true, "quietMs" => request["quietMs"]}
          "capture" -> %{"ok" => true, "nativePrompt" => %{"message" => "private"}}
          _ -> %{"ok" => false, "error" => "unknown action"}
        end

        :ok = :gen_tcp.send(driver, [JSON.encode!(reply), "\n"])
        if request["action"] == "finish" do
          receive do
            {:finish, status} -> System.halt(status)
          end
        end
        respond.(respond)
      {:error, :closed} -> Process.sleep(:infinity)
    end
  end
  respond.(respond)
  '''

  @detacher ~S'''
  [app, watch_port, mode, keep_env] = System.argv()
  {:ok, listener} = :gen_tcp.listen(0, [active: false, ip: {127, 0, 0, 1}])
  {:ok, parent_port} = :inet.port(listener)
  parent = self()
  spawn_link(fn ->
    {:ok, socket} = :gen_tcp.accept(listener)
    :gen_tcp.close(socket)
    send(parent, :quit)
  end)

  env = if keep_env == "keep", do: [], else: [{~c"MINGA_DRIVER_SOCKET", false}]
  port = Port.open({:spawn_executable, app}, [
    :binary, :exit_status, {:env, env},
    {:args, [watch_port, mode, System.fetch_env!("MINGA_DRIVER_SOCKET"), Integer.to_string(parent_port)]}
  ])

  receive do
    :quit -> System.halt(0)
    {^port, {:exit_status, status}} -> System.halt(status)
  end
  '''

  setup do
    base = Path.join(System.tmp_dir!(), "di#{System.pid()}-#{System.unique_integer([:positive])}")
    File.mkdir!(base)
    on_exit(fn -> File.rm_rf!(base) end)
    {physical_path, 0} = System.cmd("/bin/pwd", ["-P"], cd: base)
    base = String.trim_trailing(physical_path, "\n")

    root = Path.join(base, "selected=checkout")
    launcher = Path.join(root, "bin/lib/minga-mac")
    File.mkdir_p!(Path.dirname(launcher))
    workspace = Path.join(base, "w")
    out = Path.join(base, "out")
    app = Path.join(base, "app")

    write_elixir_script!(app, @app)
    {:ok, watch} = :gen_tcp.listen(0, [:binary, active: false, packet: :line, ip: {127, 0, 0, 1}])
    {:ok, watch_port} = :inet.port(watch)

    {:ok,
     %{
       root: root,
       workspace: workspace,
       out: out,
       launcher: launcher,
       app: app,
       watch: watch,
       watch_port: watch_port
     }}
  end

  test "launch uses the selected checkout's executable and relative copy sources", ctx do
    File.write!(Path.join(ctx.root, "fixture.txt"), "from the selected checkout")
    write_shell!(ctx.launcher, ~S(printf '%s\n' "$0" "$PWD" "$1"; exit 3))
    instance = instance(ctx)

    assert_raise RuntimeError, ~r/exited with status 3/, fn ->
      Instance.start(instance, %{
        "copy" => %{"nested/project.txt" => "fixture.txt"},
        "open" => "nested/project.txt"
      })
    end

    project = Path.join(ctx.workspace, "project")
    opened = Path.join(project, "nested/project.txt")
    assert File.read!(opened) == "from the selected checkout"

    assert String.split(File.read!(Path.join(ctx.out, "minga.log")), "\n", trim: true) == [
             ctx.launcher,
             project,
             opened
           ]

    assert :ok = Instance.stop(instance, true)
    assert :ok = Instance.stop(instance)
    refute File.exists?(ctx.workspace)
  end

  test "launch returns the settled size frame and preserves raw negative replies without logging native prompts",
       ctx do
    direct_launcher!(ctx)
    instance = instance(ctx)

    assert Instance.start(instance, %{"width" => 800, "height" => 600}) == %{
             "ok" => true,
             "quietMs" => 300
           }

    {watch, _pid} = await_app(ctx)

    assert Instance.request(instance, %{"action" => "capture"})["nativePrompt"] == %{
             "message" => "private"
           }

    assert Instance.request(instance, %{"action" => "unknown"}) == %{
             "ok" => false,
             "error" => "unknown action"
           }

    assert :ok = Instance.note(instance, %{"phase" => "done"})
    assert :ok = Instance.stop(instance, true)
    assert {:error, :closed} = :gen_tcp.recv(watch, 0, @wait)

    entries =
      ctx.out |> Path.join("transcript.jsonl") |> File.stream!() |> Enum.map(&JSON.decode!/1)

    assert [first, resize, settled, capture, negative, %{"phase" => "done"}] = entries
    assert first["request"]["quietMs"] == 500
    assert resize["reply"] == %{"ok" => true, "width" => 800, "height" => 600}
    assert settled["request"]["quietMs"] == 300
    assert capture["reply"] == %{"ok" => true}
    assert negative["reply"] == %{"ok" => false, "error" => "unknown action"}
  end

  test "invalid action deadlines leave the session usable and quit still reaps the app", ctx do
    direct_launcher!(ctx)
    instance = instance(ctx)
    assert %{"ok" => true} = Instance.start(instance, %{})
    {watch, _pid} = await_app(ctx)

    for timeout <- [-30_001, 0, 1.5, "1000", nil, 0xFFFF_FFFF, Integer.pow(2, 100)] do
      assert_raise ArgumentError, ~r/timeoutMs/, fn ->
        Instance.request(instance, %{"action" => "waitFrame", "timeoutMs" => timeout})
      end
    end

    assert %{"ok" => true, "quietMs" => 1} =
             Instance.request(instance, %{
               "action" => "waitFrame",
               "timeoutMs" => 1000,
               "quietMs" => 1
             })

    assert :ok = Instance.stop(instance)
    assert {:ok, "quit\n"} = :gen_tcp.recv(watch, 0, @wait)
    assert {:error, :closed} = :gen_tcp.recv(watch, 0, @wait)
    refute File.exists?(ctx.workspace)
  end

  test "graceful teardown finds a detached socket peer after the launcher exits", ctx do
    detached_launcher!(ctx, "driver", "strip")
    instance = instance(ctx)
    assert %{"ok" => true} = Instance.start(instance, %{})
    {watch, _pid} = await_app(ctx)
    log = Path.join(ctx.workspace, "profile/data/minga/editor.log")
    File.mkdir_p!(Path.dirname(log))
    File.write!(log, "the editor's own log")

    assert :ok = Instance.stop(instance)
    assert {:ok, "quit\n"} = :gen_tcp.recv(watch, 0, @wait)
    assert {:error, :closed} = :gen_tcp.recv(watch, 0, @wait)

    assert File.read!(Path.join(ctx.out, "profile-logs/data/minga/editor.log")) ==
             "the editor's own log"

    refute File.exists?(ctx.workspace)
  end

  test "force sweeps the group after a failed leader is reaped without a socket or environment marker",
       ctx do
    write_shell!(ctx.launcher, """
    unset MINGA_DRIVER_SOCKET
    #{quote_arg(ctx.app)} #{ctx.watch_port} waiting unused 0 &
    exit 3
    """)

    instance = instance(ctx)
    assert_raise RuntimeError, ~r/exited with status 3/, fn -> Instance.start(instance, %{}) end
    {watch, _pid} = await_app(ctx)
    refute Instance.running?(instance)

    assert :ok = Instance.stop(instance, true)
    assert {:error, :closed} = :gen_tcp.recv(watch, 0, @wait)
    refute File.exists?(ctx.workspace)
  end

  test "a detached app stopped before connecting is found by its private environment", ctx do
    detached_launcher!(ctx, "waiting", "keep")
    instance = instance(ctx)

    starter =
      Task.async(fn ->
        try do
          Instance.start(instance, %{})
        rescue
          error in RuntimeError -> {:stopped, Exception.message(error)}
        end
      end)

    {watch, _pid} = await_app(ctx)
    assert :ok = Instance.stop(instance, true)
    assert {:stopped, "the instance was stopped while it launched"} = Task.await(starter, @wait)
    assert {:error, :closed} = :gen_tcp.recv(watch, 0, @wait)
    refute File.exists?(ctx.workspace)
  end

  test "concurrent force stops wait for teardown and never send quit", ctx do
    detached_launcher!(ctx, "driver", "strip")
    instance = instance(ctx)
    # A temporary launching task is not the instance's owner.
    assert %{"ok" => true} =
             Task.async(fn -> Instance.start(instance, %{}) end) |> Task.await(@wait)

    {watch, _pid} = await_app(ctx)

    stops = for _ <- 1..3, do: Task.async(fn -> Instance.stop(instance, true) end)
    Enum.each(stops, fn task -> assert :ok = Task.await(task, @wait) end)
    assert :ok = Instance.stop(instance)
    assert {:error, :closed} = :gen_tcp.recv(watch, 0, @wait)
    refute File.exists?(ctx.workspace)
  end

  test "teardown does not signal a live process with a stale peer identity", ctx do
    # Use a real unrelated process, but inject the stale start observation rather
    # than iterating the system's PID space trying to force a reuse.
    unrelated =
      Port.open({:spawn_executable, ctx.app}, [
        :binary,
        :exit_status,
        args: ["#{ctx.watch_port}", "waiting", "unused", "0"]
      ])

    {watch, pid} = await_app(ctx)
    write_shell!(ctx.launcher, "exit 3")
    instance = instance(ctx)
    assert_raise RuntimeError, ~r/exited with status 3/, fn -> Instance.start(instance, %{}) end
    :sys.replace_state(instance, &%{&1 | app: {pid, "a different birth"}})

    assert :ok = Instance.stop(instance, true)
    :ok = :gen_tcp.send(watch, "still mine\n")
    assert {:ok, "still mine\n"} = :gen_tcp.recv(watch, 0, @wait)
    :ok = :gen_tcp.close(watch)
    assert_receive {^unrelated, {:exit_status, 0}}, @wait
  end

  test "exited waits for the launcher to finish cleanly", ctx do
    direct_launcher!(ctx)
    instance = instance(ctx)
    assert Instance.exited(instance) == "the app never started"
    assert %{"ok" => true} = Instance.start(instance, %{})
    assert %{"ok" => true} = Instance.request(instance, %{"action" => "finish", "status" => 0})
    assert Instance.exited(instance) == nil
    refute Instance.running?(instance)
  end

  test "exited reports a launcher that outlasts the timeout", ctx do
    # This fixture serves the first frame but deliberately never exits.
    direct_launcher!(ctx)
    instance = instance(ctx, 2_000)
    assert %{"ok" => true} = Instance.start(instance, %{})
    assert Instance.exited(instance) == "the app is still running 2 s later"
    assert Instance.running?(instance)
  end

  test "exited names the launcher's nonzero exit status", ctx do
    direct_launcher!(ctx)
    instance = instance(ctx)
    assert %{"ok" => true} = Instance.start(instance, %{})
    assert %{"ok" => true} = Instance.request(instance, %{"action" => "finish", "status" => 3})
    assert Instance.exited(instance) == "the app exited with status 3"
  end

  test "the external launcher receives only the supplied environment and retains its log", ctx do
    File.mkdir!(ctx.workspace)
    env = %{"DRIVE_PRIVATE_TEST" => "value with spaces", "PWD" => "intentionally different"}

    assert 0 =
             Instance.run_external!(
               ctx.root,
               ctx.workspace,
               ctx.out,
               env,
               "/usr/bin/env",
               [],
               @wait
             )

    log = Path.join(ctx.out, "launcher.log")

    assert Enum.sort(String.split(File.read!(log), "\n", trim: true)) == [
             "DRIVE_PRIVATE_TEST=value with spaces",
             "PWD=intentionally different"
           ]

    refute File.exists?(ctx.workspace)
  end

  test "external cancellation returns only after teardown", ctx do
    File.mkdir!(ctx.workspace)

    replay =
      Task.async(fn ->
        Instance.run_external!(
          ctx.root,
          ctx.workspace,
          ctx.out,
          %{},
          ctx.app,
          ["#{ctx.watch_port}", "term_exit", "unused", "0"],
          @wait
        )
      end)

    {watch, _pid} = await_app(ctx)
    send(replay.pid, :stop_external)

    assert Task.await(replay, @wait) == 143
    assert {:error, :closed} = :gen_tcp.recv(watch, 0, @wait)
    refute File.exists?(ctx.workspace)
  end

  defp instance(ctx, timeout \\ @wait) do
    pid =
      Instance.new(ctx.root, ctx.workspace, ctx.out, timeout,
        quit_grace_ms: 100,
        term_grace_ms: 400
      )

    on_exit(fn -> Instance.stop(pid, true) end)
    pid
  end

  defp direct_launcher!(ctx) do
    write_shell!(
      ctx.launcher,
      "exec #{quote_arg(ctx.app)} #{ctx.watch_port} driver \"$MINGA_DRIVER_SOCKET\" 0"
    )
  end

  defp detached_launcher!(ctx, mode, keep_env) do
    detacher = Path.join(ctx.root, "detacher")
    write_elixir_script!(detacher, @detacher)

    write_shell!(
      ctx.launcher,
      "exec #{quote_arg(detacher)} #{quote_arg(ctx.app)} #{ctx.watch_port} #{mode} #{keep_env}"
    )
  end

  defp await_app(ctx) do
    assert {:ok, watch} = :gen_tcp.accept(ctx.watch, @wait)
    assert {:ok, pid} = :gen_tcp.recv(watch, 0, @wait)
    {watch, pid |> String.trim() |> String.to_integer()}
  end

  defp write_elixir_script!(path, source) do
    script = path <> ".exs"
    File.write!(script, source)
    elixir = Path.expand("../../bin/elixir", List.to_string(:code.lib_dir(:elixir)))
    erl_bin = Path.join(List.to_string(:code.root_dir()), "bin")

    write_shell!(path, """
    export PATH=#{quote_arg(erl_bin)}:/usr/bin:/bin
    exec #{quote_arg(elixir)} --erl '+S 1:1 +SDcpu 1 +SDio 1' #{quote_arg(script)} "$@"
    """)
  end

  defp write_shell!(path, body) do
    File.write!(path, "#!/bin/sh\n" <> body <> "\n")
    File.chmod!(path, 0o700)
  end

  defp quote_arg(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"
end
