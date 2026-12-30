defmodule MingaAgent.MCP.StdioTransportTest do
  # Spawns real /bin/sh children to verify process-boundary env isolation and MCP framing.
  # OS process tests must not run concurrently because of BEAM child setup races.
  use ExUnit.Case, async: false

  alias Minga.Test.ProcessTreeSignal
  alias MingaAgent.MCP.Client
  alias MingaAgent.MCP.LineDecoder
  alias MingaAgent.MCP.ServerConfig
  alias MingaAgent.MCP.StdioTransport

  @moduletag timeout: 60_000

  test "port_env preserves explicit env, allows startup vars, and unsets disallowed inheritance" do
    config = %ServerConfig{
      name: "Alpha",
      command: "node",
      env: %{
        "EXTRA" => "override",
        "HOME" => "/custom/home",
        "MINGA_COOKIE" => "intentional-cookie"
      }
    }

    inherited_env = %{
      "ANTHROPIC_API_KEY" => "secret-anthropic",
      "MINGA_GATEWAY_TOKEN" => "secret-gateway",
      "MINGA_COOKIE" => "secret-cookie",
      "HOME" => "/should-not-win",
      "PATH" => "/usr/bin",
      "CUSTOM" => "value"
    }

    assert StdioTransport.port_env(config, inherited_env) ==
             [
               {~c"ANTHROPIC_API_KEY", false},
               {~c"CUSTOM", false},
               {~c"EXTRA", ~c"override"},
               {~c"HOME", ~c"/custom/home"},
               {~c"MINGA_COOKIE", ~c"intentional-cookie"},
               {~c"MINGA_GATEWAY_TOKEN", false},
               {~c"PATH", ~c"/usr/bin"}
             ]
  end

  test "a spawned child cannot see inherited secrets once the sanitized env is applied" do
    config = %ServerConfig{
      name: "Alpha",
      command: "/bin/sh",
      args: [
        "-c",
        "if [ \"${MCP_SECRET-}\" = \"top-secret\" ]; then printf 'leaked\\n'; else printf 'masked\\n'; fi"
      ],
      env: %{}
    }

    env = StdioTransport.port_env(config, %{"MCP_SECRET" => "top-secret", "PATH" => "/usr/bin"})

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        :use_stdio,
        {:line, 65_536},
        {:args, config.args},
        {:env, env}
      ])

    assert_receive {^port, {:data, {:eol, "masked"}}}
    assert_receive {^port, {:exit_status, 0}}
  end

  describe "multi-chunk line reassembly" do
    test "reassembles noeol chunks into a complete JSON-RPC response" do
      # Build a JSON-RPC response whose encoded form exceeds the port's line
      # buffer (set to 64 bytes here), forcing the port driver to split the
      # line into multiple {noeol, chunk} messages followed by one {eol, tail}.
      id = "reassemble-1"

      payload = %{
        "jsonrpc" => "2.0",
        "id" => id,
        "result" => %{"value" => String.duplicate("x", 200)}
      }

      json_line = JSON.encode!(payload)

      line_buffer = 64

      config = %ServerConfig{
        name: "echo",
        command: "/bin/sh",
        args: ["-c", "IFS= read -r request || exit 1; printf '%s\\n' '#{json_line}'"],
        env: %{}
      }

      port =
        Port.open({:spawn_executable, "/bin/sh"}, [
          :binary,
          :exit_status,
          :use_stdio,
          {:line, line_buffer},
          {:args, config.args},
          {:env, StdioTransport.port_env(config, %{"PATH" => System.get_env("PATH")})}
        ])

      transport = StdioTransport.new(port, StdioTransport.max_line_bytes())

      message = %{"jsonrpc" => "2.0", "id" => id, "method" => "test", "params" => %{}}

      assert {:ok, %{"value" => value}, _transport} =
               StdioTransport.request(transport, message, 5_000)

      assert String.length(value) == 200
      assert byte_size(json_line) > line_buffer

      close_port(port)
    end

    test "line_too_long error when accumulated noeol chunks exceed the limit" do
      # Emit 200 bytes without a newline. The port driver delivers them as noeol pieces (line buffer = 32).
      # The request fails once the frame passes 100 bytes.
      data = String.duplicate("A", 200)

      port =
        Port.open({:spawn_executable, "/bin/sh"}, [
          :binary,
          :exit_status,
          :use_stdio,
          {:line, 32},
          {:args, ["-c", "IFS= read -r request || exit 1; printf '%s' '#{data}'"]},
          {:env, [{~c"PATH", String.to_charlist(System.get_env("PATH"))}]}
        ])

      transport = StdioTransport.new(port, 100)
      message = %{"jsonrpc" => "2.0", "id" => "limit-1", "method" => "test", "params" => %{}}

      assert {:error, {:line_too_long, exceeded}, _transport} =
               StdioTransport.request(transport, message, 5_000)

      assert exceeded > 100

      close_port(port)
    end
  end

  describe "start/3" do
    test "takes the frame limit from the transport options, or from the default when none is given" do
      config = %ServerConfig{name: "drain", command: "/bin/sh", args: ["-c", "cat >/dev/null"]}

      for {opts, expected} <- [
            {[], StdioTransport.max_line_bytes()},
            {[max_line_bytes: 100], 100}
          ] do
        assert {:ok, %StdioTransport{decoder: %LineDecoder{max_bytes: ^expected}} = transport} =
                 StdioTransport.start(config, self(), opts)

        assert StdioTransport.stop(transport) == :ok
      end
    end
  end

  describe "client over a real server" do
    # The first tool result crosses the port's 64 KiB line buffer. Deadline handling is covered below.
    test "a tool response spanning multiple port messages leaves the next call correctly framed" do
      script =
        tool_server_startup() <>
          """
          IFS= read -r request || exit 1
          printf '%s' '{"jsonrpc":"2.0","id":3,"result":{"resultType":"complete","content":[{"type":"text","text":"'
          head -c 70000 /dev/zero | tr '\\0' x
          printf '%s\\n' '"}]}}'
          IFS= read -r request || exit 1
          printf '%s\\n' '{"jsonrpc":"2.0","id":4,"result":{"resultType":"complete","content":[]}}'
          while IFS= read -r line; do :; done
          """

      config = shell_config("Large response", script)

      client =
        start_supervised!(
          {Client, server_config: config, notify_pid: self(), request_timeout: wait_timeout()}
        )

      assert {:ok, %{"content" => [%{"text" => text}]}} = Client.call_tool(client, "large", %{})
      assert text == String.duplicate("x", 70_000)
      assert {:ok, %{"content" => []}} = Client.call_tool(client, "next", %{})
      refute_received {:mcp_client_down, ^client, _name, _reason}
    end

    @tag :tmp_dir
    test "rejects an initialize-only server without sending a handshake and closes stdin", %{
      tmp_dir: dir
    } do
      signal = ProcessTreeSignal.open!(dir)

      script =
        ProcessTreeSignal.shell_open(signal) <>
          "\n" <>
          """
          IFS= read -r request || exit 1
          printf '%s\\n' "$request" >&9
          printf '%s\\n' '{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"Method not found"}}'
          while IFS= read -r request; do printf '%s\\n' "$request" >&9; done
          """

      config = shell_config("Legacy", script)

      assert {:error, reason} =
               Client.start(server_config: config, request_timeout: wait_timeout())

      assert reason =~ "requires 2026-07-28"
      assert reason =~ "Method not found"

      assert [request] =
               signal |> ProcessTreeSignal.await_closed() |> String.split("\n", trim: true)

      assert %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "method" => "server/discover",
               "params" => %{
                 "_meta" => %{"io.modelcontextprotocol/protocolVersion" => "2026-07-28"}
               }
             } = JSON.decode!(request)
    end

    @tag :tmp_dir
    test "a wire error without an ID fails the transport without sending a cancellation", %{
      tmp_dir: dir
    } do
      signal = ProcessTreeSignal.open!(dir)

      script =
        ProcessTreeSignal.shell_open(signal) <>
          "\n" <>
          tool_server_startup() <>
          """
          IFS= read -r request || exit 1
          printf '%s\\n' '{"jsonrpc":"2.0","error":{"code":-32600,"message":"Message too large"}}'
          while IFS= read -r request; do printf '%s\\n' "$request" >&9; done
          """

      config = shell_config("Uncorrelated", script)
      client = start_supervised!({Client, server_config: config, notify_pid: self()})

      reason = {:uncorrelated_rpc_error, %{"code" => -32_600, "message" => "Message too large"}}
      assert {:error, ^reason} = Client.call_tool(client, "large", %{})
      assert_receive {:mcp_client_down, ^client, "Uncorrelated", ^reason}
      assert "" == ProcessTreeSignal.await_closed(signal)
    end

    @tag :tmp_dir
    test "a server-originated request closes the transport without sending a response", %{
      tmp_dir: dir
    } do
      signal = ProcessTreeSignal.open!(dir)

      script =
        ProcessTreeSignal.shell_open(signal) <>
          "\n" <>
          tool_server_startup() <>
          """
          IFS= read -r request || exit 1
          printf '%s\\n' '{"jsonrpc":"2.0","id":3,"method":"roots/list"}'
          while IFS= read -r request; do printf '%s\\n' "$request" >&9; done
          """

      config = shell_config("Malformed", script)

      client =
        start_supervised!(
          {Client, server_config: config, notify_pid: self(), request_timeout: wait_timeout()}
        )

      assert {:error, :invalid_mcp_message} = Client.call_tool(client, "unexpected", %{})
      assert_receive {:mcp_client_down, ^client, "Malformed", :invalid_mcp_message}
      assert "" = ProcessTreeSignal.await_closed(signal)
      assert {:error, "MCP server Malformed is unavailable"} = Client.list_tools(client)
    end

    test "timeout sends one cancellation for the outstanding request and skips its late reply" do
      config =
        shell_config("Cancellation", """
        IFS= read -r request || exit 1
        IFS= read -r cancellation || exit 1
        case "$cancellation" in *'"notifications/cancelled"'*) ;; *) exit 1 ;; esac
        printf '%s\\n' '{"jsonrpc":"2.0","id":"timed-out","result":{"resultType":"complete","content":[]}}'
        IFS= read -r request || exit 1
        case "$request" in *'"id":8,'*|*'"id":8}'*) ;; *) exit 1 ;; esac
        printf '%s\\n' '{"jsonrpc":"2.0","id":8,"result":{"resultType":"complete","cancellation":'"$cancellation"'}}'
        """)

      assert {:ok, transport} = StdioTransport.start(config, self(), [])

      try do
        assert {:error, :timeout, transport} =
                 StdioTransport.request(transport, request("timed-out"), 0)

        assert {:ok, %{"cancellation" => cancellation}, _transport} =
                 StdioTransport.request(transport, request(8), wait_timeout())

        assert %{
                 "jsonrpc" => "2.0",
                 "method" => "notifications/cancelled",
                 "params" => %{"requestId" => "timed-out"}
               } = cancellation

        refute Map.has_key?(cancellation, "id")
      after
        StdioTransport.stop(transport)
      end
    end
  end

  # These tests deliver port messages to the test process directly, because request/3 receives in its caller.
  # The child only drains stdin, so the port stays open until the transport or the test closes it.
  describe "framing against a live port" do
    setup do
      port = open_draining_port()
      on_exit(fn -> close_port(port) end)
      {:ok, port: port}
    end

    test "rejects malformed JSON-RPC responses rather than treating them as tool results", %{
      port: port
    } do
      transport = StdioTransport.new(port, 1_000)

      for line <- [
            ~s({"jsonrpc":"1.0","id":7,"result":{}}),
            ~s({"jsonrpc":"2.0","id":7,"result":null}),
            ~s({"jsonrpc":"2.0","id":7,"result":{},"error":{"code":-32603,"message":"failed"}}),
            ~s({"jsonrpc":"2.0","id":7,"error":{"code":"-32603","message":"failed"}})
          ] do
        send(self(), {port, {:data, {:eol, line}}})

        assert {:error, :invalid_mcp_message, _transport} =
                 StdioTransport.request(transport, request(7), wait_timeout())
      end

      send(self(), {port, {:data, {:eol, "not json"}}})

      assert {:error, {:invalid_json, _reason}, _transport} =
               StdioTransport.request(transport, request(7), wait_timeout())
    end

    test "a timeout in the middle of a frame does not misframe the next call", %{port: port} do
      transport = StdioTransport.new(port, 1_000)
      send(self(), {port, {:data, {:noeol, ~s({"jsonrpc":"2.0","id":7,"result":{"text":"aaaa)}}})

      assert {:error, :timeout, transport} = StdioTransport.request(transport, request(7), 0)

      send(self(), {port, {:data, {:eol, ~s(bbb"}})}}})
      send(self(), {port, {:data, {:eol, ~s({"jsonrpc":"2.0","id":8,"result":{"ok":true}})}}})

      assert {:ok, %{"ok" => true}, _transport} =
               StdioTransport.request(transport, request(8), 1_000)
    end

    test "a late response that arrives between requests is framed and skipped", %{port: port} do
      transport = StdioTransport.new(port, 1_000)
      send(self(), {port, {:data, {:noeol, ~s({"jsonrpc":"2.0","id":7,"result":{"text":"aaaa)}}})

      assert {:error, :timeout, transport} = StdioTransport.request(transport, request(7), 0)

      assert {:ok, transport} =
               StdioTransport.handle_transport_info({port, {:data, {:noeol, "bbbb"}}}, transport)

      assert LineDecoder.buffered_bytes(transport.decoder) > 0

      assert {:ok, transport} =
               StdioTransport.handle_transport_info(
                 {port, {:data, {:eol, ~s(cccc"}})}}},
                 transport
               )

      assert LineDecoder.buffered_bytes(transport.decoder) == 0

      send(self(), {port, {:data, {:eol, ~s({"jsonrpc":"2.0","id":8,"result":{"ok":true}})}}})

      assert {:ok, %{"ok" => true}, _transport} =
               StdioTransport.request(transport, request(8), 1_000)
    end

    test "a frame that grows past the limit between requests closes the port", %{port: port} do
      transport = StdioTransport.new(port, 100)
      send(self(), {port, {:data, {:noeol, String.duplicate("A", 64)}}})

      assert {:error, :timeout, transport} = StdioTransport.request(transport, request(7), 0)
      assert LineDecoder.buffered_bytes(transport.decoder) == 64

      piece = {port, {:data, {:noeol, String.duplicate("A", 64)}}}

      assert StdioTransport.handle_transport_info(piece, transport) ==
               {:down, {:line_too_long, 128}}

      assert Port.info(port) == nil
    end

    test "an oversized frame closes the port so the rest of the line is never parsed as the next frame",
         %{port: port} do
      transport = StdioTransport.new(port, 100)
      for _piece <- 1..2, do: send(self(), {port, {:data, {:noeol, String.duplicate("A", 64)}}})

      assert {:error, {:line_too_long, 128}, transport} =
               StdioTransport.request(transport, request(7), 1_000)

      assert LineDecoder.buffered_bytes(transport.decoder) == 0

      assert Port.info(port) == nil
    end

    test "the last piece of a frame counts toward the frame limit", %{port: port} do
      transport = StdioTransport.new(port, 100)
      send(self(), {port, {:data, {:noeol, String.duplicate("A", 64)}}})
      send(self(), {port, {:data, {:eol, String.duplicate("A", 37)}}})

      assert {:error, {:line_too_long, 101}, _transport} =
               StdioTransport.request(transport, request(7), 1_000)

      assert Port.info(port) == nil
    end

    test "a multi-piece frame for another request is skipped and the matching response is returned",
         %{port: port} do
      transport = StdioTransport.new(port, 1_000)

      other =
        JSON.encode!(%{
          "jsonrpc" => "2.0",
          "id" => 6,
          "result" => %{"text" => String.duplicate("x", 150)}
        })

      for piece <- chunk_every(other, 64) |> Enum.drop(-1),
          do: send(self(), {port, {:data, {:noeol, piece}}})

      send(self(), {port, {:data, {:eol, other |> chunk_every(64) |> List.last()}}})

      send(
        self(),
        {port,
         {:data, {:eol, ~s({"jsonrpc":"2.0","id":6,"error":{"code":-32603,"message":"late"}})}}}
      )

      send(
        self(),
        {port, {:data, {:eol, ~s({"jsonrpc":"2.0","method":"notifications/progress"})}}}
      )

      send(self(), {port, {:data, {:eol, ~s({"jsonrpc":"2.0","id":7,"result":{"ok":true}})}}})

      assert {:ok, %{"ok" => true}, _transport} =
               StdioTransport.request(transport, request(7), 1_000)

      assert Port.info(port) != nil
    end

    test "the request deadline fires while pieces of an unfinished frame keep arriving", %{
      port: port
    } do
      transport = StdioTransport.new(port, 1_000_000_000)
      test_pid = self()
      feeder = spawn_link(fn -> feed_pieces(test_pid, port) end)

      assert {:error, :timeout, _transport} = StdioTransport.request(transport, request(7), 100)

      unlink_and_stop(feeder)
      assert Port.info(port) != nil
    end
  end

  defp tool_server_startup do
    """
    IFS= read -r discover || exit 1
    printf '%s\\n' '{"jsonrpc":"2.0","id":1,"result":{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{}},"ttlMs":0,"cacheScope":"public"}}'
    IFS= read -r list || exit 1
    printf '%s\\n' '{"jsonrpc":"2.0","id":2,"result":{"resultType":"complete","tools":[],"ttlMs":9007199254740991,"cacheScope":"public"}}'
    """
  end

  defp shell_config(name, script),
    do: %ServerConfig{name: name, command: "/bin/sh", args: ["-c", script]}

  defp request(id) do
    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => "tools/call",
      "params" => %{
        "name" => "echo",
        "arguments" => %{},
        "_meta" => %{
          "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
          "io.modelcontextprotocol/clientCapabilities" => %{}
        }
      }
    }
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)

  defp chunk_every(binary, size) when byte_size(binary) <= size, do: [binary]

  defp chunk_every(binary, size) do
    <<piece::binary-size(^size), rest::binary>> = binary
    [piece | chunk_every(rest, size)]
  end

  defp open_draining_port do
    Port.open({:spawn_executable, "/bin/sh"}, [
      :binary,
      :exit_status,
      :use_stdio,
      {:line, 64},
      {:args, ["-c", "cat >/dev/null"]},
      {:env, [{~c"PATH", String.to_charlist(System.get_env("PATH"))}]}
    ])
  end

  # Sends one unfinished-frame piece every few milliseconds until stopped.
  defp feed_pieces(test_pid, port) do
    send(test_pid, {port, {:data, {:noeol, String.duplicate("A", 64)}}})

    receive do
      :stop -> :ok
    after
      5 -> feed_pieces(test_pid, port)
    end
  end

  defp unlink_and_stop(pid) do
    Process.unlink(pid)
    ref = Process.monitor(pid)
    send(pid, :stop)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
  end

  # The shell exits as soon as it has printed, so the port may already be closed when the test is done with it.
  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end
end
