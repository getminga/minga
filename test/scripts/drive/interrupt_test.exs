unless Code.ensure_loaded?(Minga.MCP.Protocol) do
  Code.require_file("../../../lib/mcp/protocol.ex", __DIR__)
end

defmodule Drive.InterruptTest do
  # The foreground process group and signal handling are the behavior under test.
  use ExUnit.Case, async: false

  alias Minga.MCP.Protocol

  @moduletag timeout: 40_000
  @wait 30_000
  @repo Path.expand("../../..", __DIR__)

  @app ~S'''
  [watch_port | _] = System.argv()
  {:ok, watch} = :gen_tcp.connect({127, 0, 0, 1}, String.to_integer(watch_port), [:binary, active: false, packet: :line])
  # If the driver fails to clean up, the child exits when the test closes its connection.
  spawn(fn ->
    {:error, :closed} = :gen_tcp.recv(watch, 0)
    System.halt(0)
  end)

  data = System.fetch_env!("XDG_DATA_HOME")
  File.write!(Path.join(data, "app.log"), "the app started\n")
  driver_path = System.fetch_env!("MINGA_DRIVER_SOCKET")
  {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, packet: :line, ifaddr: {:local, driver_path}])
  {:ok, driver} = :gen_tcp.accept(listener)
  {:ok, _frame_request} = :gen_tcp.recv(driver, 0)
  :ok = :gen_tcp.send(driver, ~S({"ok":true,"frameSeq":1}) <> "\n")
  :ok = :gen_tcp.send(watch, [Path.dirname(driver_path), "\n"])
  Process.sleep(:infinity)
  '''

  setup do
    # Keep this component short enough for Darwin's sockaddr_un limit.
    base =
      Path.join(
        System.tmp_dir!(),
        Base.url_encode64(:crypto.strong_rand_bytes(4), padding: false)
      )

    File.mkdir!(base)
    on_exit(fn -> File.rm_rf!(base) end)

    root = Path.join(base, "different checkout")
    scripts = Path.join(root, "scripts")
    protocol = Path.join(root, "lib/mcp")
    File.mkdir_p!(scripts)
    File.mkdir_p!(protocol)
    File.cp_r!(Path.join(@repo, "scripts/drive"), Path.join(scripts, "drive"))
    launcher = Path.join(scripts, "minga-drive")
    File.cp!(Path.join(@repo, "scripts/minga-drive"), launcher)
    File.chmod!(launcher, 0o700)

    for file <- ["protocol.ex", "bridge.json"] do
      File.cp!(Path.join([@repo, "lib/mcp", file]), Path.join(protocol, file))
    end

    app = Path.join(root, "macos/DerivedData/Build/Products/Debug/Minga.app/Contents/MacOS/Minga")
    File.mkdir_p!(Path.dirname(app))
    File.touch!(app)

    {:ok, watch} = :gen_tcp.listen(0, [:binary, active: false, packet: :line, ip: {127, 0, 0, 1}])
    {:ok, watch_port} = :inet.port(watch)
    app_fixture = Path.join(base, "app.exs")
    File.write!(app_fixture, @app)
    write_launcher!(root, "exec elixir #{quote_arg(app_fixture)} #{watch_port} \"$@\"")

    File.write!(
      Path.join(base, "run.jsonl"),
      ~s({"action":"launch"}\n{"action":"assert","that":"exited"}\n)
    )

    elixir_bin = Path.expand("../../bin", List.to_string(:code.lib_dir(:elixir)))
    erl_bin = Path.join(List.to_string(:code.root_dir()), "bin")

    env = [
      {"TMPDIR", base},
      {"PATH", "#{base}:#{elixir_bin}:#{erl_bin}:/usr/bin:/bin"},
      {"ERL_FLAGS", "+S 2:2 +SDcpu 1 +SDio 1"}
    ]

    port_env = for {name, value} <- env, do: {String.to_charlist(name), String.to_charlist(value)}
    {:ok, %{base: base, launcher: launcher, watch: watch, watch_port: watch_port, env: port_env}}
  end

  for mode <- ["run", "mcp"] do
    @mode mode
    test "terminal SIGINT waits for the active #{@mode} build to exit", ctx do
      fixture = Path.join(ctx.base, "build.exs")

      File.write!(fixture, """
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, #{ctx.watch_port}, [:binary, active: false])
      :ok = :gen_tcp.send(socket, [System.argv(), "\\n"])
      {:error, :closed} = :gen_tcp.recv(socket, 0)
      """)

      mix = Path.join(ctx.base, "mix")
      File.write!(mix, "#!/bin/sh\nexec elixir #{quote_arg(fixture)} \"$@\"\n")
      File.chmod!(mix, 0o700)
      args = if @mode == "run", do: ["run", "run.jsonl"], else: ["mcp"]
      port = open_driver(ctx, args ++ ["--out", "build-out"])
      if @mode == "mcp", do: send_request(port, "tools/call", %{"name" => "launch"})
      {build, "protocol.gen"} = await_app(ctx)

      signal!(port, "INT", :group)
      assert_stopped(port, 130)
      assert {:error, :closed} = :gen_tcp.recv(build, 0, 1_000)
      assert Path.wildcard(Path.join(ctx.base, "md-build-*")) == []
    end
  end

  test "terminal SIGINT waits for the run app and driver to tear down", ctx do
    port = open_driver(ctx, ["run", "run.jsonl", "--no-build", "--out", "run-out"])
    {app, workspace} = await_app(ctx)

    signal!(port, "INT", :group)
    assert_stopped(port, 130)
    assert {:error, :closed} = :gen_tcp.recv(app, 0, @wait)
    refute File.exists?(workspace)

    assert File.read!(Path.join(ctx.base, "run-out/run/instance-1/profile-logs/data/app.log")) ==
             "the app started\n"
  end

  test "terminal SIGINT closes the MCP app without entering the break menu", ctx do
    port = open_driver(ctx, ["mcp", "--no-build", "--out", "mcp-out"])
    send_request(port, "tools/call", %{"name" => "launch"})
    assert %{"result" => %{"structuredContent" => %{"ok" => true, "output" => out}}} = reply(port)
    {app, workspace} = await_app(ctx)

    signal!(port, "INT", :group)
    assert_stopped(port, 130)
    assert {:error, :closed} = :gen_tcp.recv(app, 0, @wait)
    refute File.exists?(Path.dirname(workspace))
    assert File.read!(Path.join(out, "profile-logs/data/app.log")) == "the app started\n"
    refute_received {^port, {:data, _}}
  end

  test "addressed TERM and HUP still preserve their exit statuses", ctx do
    for {signal, expected} <- [{"TERM", 143}, {"HUP", 129}] do
      port = open_driver(ctx, ["mcp", "--no-build", "--out", "signals-out"])
      send_request(port, "server/discover", %{})
      assert %{"result" => %{"supportedVersions" => [_]}} = reply(port)

      signal!(port, signal, :leader)
      assert_stopped(port, expected)
      assert Path.wildcard(Path.join(ctx.base, "md-*")) == []
    end
  end

  test "MCP reads the inherited input and exits normally on EOF", ctx do
    input = Path.join(ctx.base, "request.jsonl")
    request = Protocol.request(1, "server/discover", %{})
    File.write!(input, [JSON.encode_to_iodata!(request), "\n"])

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        :eof,
        {:line, 65_536},
        {:cd, ctx.base},
        {:env, ctx.env},
        {:args,
         [
           "-c",
           ~S(input=$1; shift; exec "$@" <"$input"),
           "test",
           input,
           ctx.launcher,
           "mcp",
           "--no-build",
           "--out",
           "eof-out"
         ]}
      ])

    assert %{"id" => 1, "result" => %{"supportedVersions" => [_]}} = reply(port)
    assert_stopped(port, 0)
    assert Path.wildcard(Path.join(ctx.base, "md-*")) == []
  end

  defp open_driver(ctx, args) do
    Port.open({:spawn_executable, ctx.launcher}, [
      :binary,
      :exit_status,
      :eof,
      {:line, 65_536},
      {:cd, ctx.base},
      {:env, ctx.env},
      {:args, args ++ ["--timeout", "10"]}
    ])
  end

  defp assert_stopped(port, status) do
    assert_receive {^port, {:exit_status, ^status}}, @wait
    # The VM inherits stdout, so the pipe stays open if only the launcher exits.
    assert_receive {^port, :eof}, @wait
    Port.close(port)
  end

  defp signal!(port, signal, target) do
    assert {:os_pid, pid} = Port.info(port, :os_pid)
    destination = if target == :group, do: -pid, else: pid

    assert {"", 0} =
             System.cmd("/bin/kill", ["-s", signal, "--", Integer.to_string(destination)],
               stderr_to_stdout: true
             )
  end

  defp send_request(port, method, params) do
    assert Port.command(port, [JSON.encode_to_iodata!(Protocol.request(1, method, params)), "\n"])
  end

  defp reply(port) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        JSON.decode!(line)

      {^port, {:exit_status, status}} ->
        flunk("driver exited before replying with status #{status}")
    after
      @wait -> flunk("driver never replied")
    end
  end

  defp await_app(ctx) do
    assert {:ok, connection} = :gen_tcp.accept(ctx.watch, @wait)
    assert {:ok, line} = :gen_tcp.recv(connection, 0, @wait)
    {connection, String.trim_trailing(line, "\n")}
  end

  defp write_launcher!(root, command) do
    path = Path.join(root, "bin/lib/minga-mac")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n#{command}\n")
    File.chmod!(path, 0o700)
  end

  defp quote_arg(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"
end
