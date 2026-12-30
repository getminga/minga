defmodule MingaAgent.MCP.ClientTest do
  use ExUnit.Case, async: true

  alias MingaAgent.MCP.Client
  alias MingaAgent.MCP.FakeTransport
  alias MingaAgent.MCP.GenerationTransport
  alias MingaAgent.MCP.ServerConfig

  @static_ttl_ms 9_007_199_254_740_991

  defp server_config do
    %ServerConfig{name: "Local Tools", command: "ignored"}
  end

  defp tool_def do
    %{
      "name" => "echo-text",
      "description" => "Echo text",
      "inputSchema" => %{
        "type" => "object",
        "properties" => %{"text" => %{"type" => "string"}},
        "required" => ["text"]
      }
    }
  end

  test "returns an error instead of raising when server config is missing" do
    assert {:error, reason} = Client.start([])
    assert reason =~ "config is required"
  end

  test "discovers first and follows opaque cursors, including an empty cursor" do
    client =
      start_client(
        test_pid: self(),
        discover_result:
          discover_result(%{"capabilities" => %{"tools" => %{"listChanged" => true}}}),
        list_results: %{
          nil => page([tool_def()], ""),
          "" => page([%{tool_def() | "name" => "echo_text"}], "page + 3 / ?"),
          "page + 3 / ?" => page([%{tool_def() | "name" => "last"}])
        }
      )

    assert_request(1, "server/discover", %{})
    assert_request(2, "tools/list", %{})
    assert_request(3, "tools/list", %{"cursor" => ""})
    assert_request(4, "tools/list", %{"cursor" => "page + 3 / ?"})
    refute_received {:mcp_request, _other}

    assert {:ok, [first, second, third]} = Client.list_tools(client)
    assert first.name == "echo-text"
    assert first.safe_name == "mcp_local_tools__echo_text"
    assert second.name == "echo_text"
    assert second.safe_name != first.safe_name
    assert third.name == "last"

    args = %{"text" => "hi"}

    assert {:ok, %{"resultType" => "complete", "content" => [%{"text" => "called echo_text"}]}} =
             Client.call_tool(client, second.name, args)

    assert_request(5, "tools/call", %{"name" => "echo_text", "arguments" => args})
  end

  test "successive listings refresh an immediately stale catalog on the same connection" do
    client =
      start_client(
        test_pid: self(),
        list_results: %{nil => page([tool_def()], nil, 0)}
      )

    assert_receive {:mcp_transport_started, transport}
    assert {:ok, [%{name: "echo-text"}]} = Client.list_tools(client)

    replacement = %{tool_def() | "name" => "new-tool"}
    FakeTransport.replace_list_results(transport, %{nil => page([replacement], nil, 0)})

    assert {:ok, [%{name: "new-tool"}]} = Client.list_tools(client)
    refute_received {:mcp_transport_started, _other_transport}
  end

  test "a direct call refreshes an expired output schema before executing once" do
    first = Map.put(tool_def(), "outputSchema", %{"type" => "integer"})
    replacement = Map.put(first, "outputSchema", %{"type" => "string"})
    result = %{"resultType" => "complete", "content" => [], "structuredContent" => "updated"}

    client =
      start_client(
        test_pid: self(),
        list_results: %{nil => page([first], nil, 0)},
        call_results: %{"echo-text" => result}
      )

    assert_receive {:mcp_transport_started, transport}
    FakeTransport.replace_list_results(transport, %{nil => page([replacement])})
    assert {:ok, ^result} = Client.call_tool(client, "echo-text", %{})
    assert_request(1, "server/discover", %{})
    assert_request(2, "tools/list", %{})
    assert_request(3, "tools/list", %{})
    assert_request(4, "tools/call", %{"name" => "echo-text", "arguments" => %{}})
    refute_received {:mcp_request, _other}
  end

  test "the catalog expires at the earliest page expiry relative to when each page arrived" do
    clock = :atomics.new(1, [])
    next = %{tool_def() | "name" => "last"}

    client =
      start_client(
        [
          test_pid: self(),
          list_results: %{
            nil => page([tool_def()], "next", 50),
            "next" => after_ms(clock, 40, page([next], nil, 20))
          }
        ],
        monotonic_ms: fn -> :atomics.get(clock, 1) end
      )

    assert_request(1, "server/discover", %{})
    assert_request(2, "tools/list", %{})
    assert_request(3, "tools/list", %{"cursor" => "next"})
    assert_receive {:mcp_transport_started, transport}

    replacement = %{tool_def() | "name" => "new-tool"}
    FakeTransport.replace_list_results(transport, %{nil => page([replacement])})

    :atomics.put(clock, 1, 49)
    assert {:ok, [%{name: "echo-text"}, %{name: "last"}]} = Client.list_tools(client)
    refute_received {:mcp_request, _refresh}

    :atomics.put(clock, 1, 50)
    assert {:ok, [%{name: "mcp_local_tools__new_tool"}]} = Client.reqllm_tools(client)
    assert_request(4, "tools/list", %{})
  end

  test "a server without the tools capability is usable but receives no tool requests" do
    client =
      start_client(
        test_pid: self(),
        discover_result: discover_result(%{"capabilities" => %{"resources" => %{}}})
      )

    assert {:ok, []} = Client.list_tools(client)
    assert {:ok, []} = Client.reqllm_tools(client)
    assert {:error, message} = Client.call_tool(client, "echo-text", %{})
    assert message =~ "does not advertise tools"

    assert_request(1, "server/discover", %{})
    refute_received {:mcp_request, _other}
  end

  test "refuses an unsupported modern version without trying another request" do
    error = %{
      "code" => -32_022,
      "message" => "Unsupported protocol version",
      "data" => %{"requested" => "2026-07-28", "supported" => ["2027-01-01"]}
    }

    assert {:error, reason} = reject_start(request_errors: %{"server/discover" => error})
    assert reason =~ "requires 2026-07-28"
    assert reason =~ "Unsupported protocol version"
    assert_request(1, "server/discover", %{})
    refute_received {:mcp_request, _other}
    assert_transport_stopped()
  end

  test "requires a valid discovery result advertising this version before listing" do
    for {patch, field} <- [
          {%{"resultType" => nil}, "resultType"},
          {%{"supportedVersions" => [26]}, "supportedVersions"},
          {%{"supportedVersions" => ["2027-01-01"]}, "required protocol version 2026-07-28"},
          {%{"capabilities" => nil}, "capabilities"},
          {%{"capabilities" => %{"tools" => true}}, "tools capability"},
          {%{"capabilities" => %{"tools" => %{"listChanged" => "true"}}}, "tools.listChanged"},
          {%{"ttlMs" => nil}, "ttlMs"}
        ] do
      assert {:error, reason} = reject_start(discover_result: discover_result(patch))
      assert reason =~ field
      assert_request(1, "server/discover", %{})
      refute_received {:mcp_request, _other}
      assert_transport_stopped()
    end
  end

  test "ReqLLM tool preserves prefix and schema" do
    client = start_client(tools: [tool_def()])

    assert {:ok, [tool]} = Client.reqllm_tools(client)
    assert tool.name == "mcp_local_tools__echo_text"
    assert tool.parameter_schema == tool_def()["inputSchema"]
  end

  test "call_tool returns MCP tool-level errors as errors" do
    client =
      start_client(
        tools: [tool_def()],
        call_results: %{
          "echo-text" => %{
            "resultType" => "complete",
            "isError" => true,
            "content" => [%{"type" => "text", "text" => "tool failed"}]
          }
        }
      )

    assert {:error, %{"isError" => true, "content" => [%{"text" => "tool failed"}]}} =
             Client.call_tool(client, "echo-text", %{"text" => "hi"})
  end

  test "call_tool rejects incomplete or malformed results and accepts modern structured values" do
    complete = %{"resultType" => "complete", "content" => []}

    client =
      start_client(
        call_results: %{
          "legacy" => Map.delete(complete, "resultType"),
          "unknown_type" => %{complete | "resultType" => "other"},
          "input_required" => %{"resultType" => "input_required", "inputRequests" => %{}},
          "no_content" => Map.delete(complete, "content"),
          "malformed_block" => %{complete | "content" => [%{"type" => "text", "text" => 12}]},
          "malformed_error" => Map.put(complete, "isError", "false"),
          "structured" => Map.put(complete, "structuredContent", [1, nil, "two"])
        }
      )

    for {name, message} <- [
          {"legacy", "resultType"},
          {"unknown_type", "resultType"},
          {"input_required", "requires additional input"},
          {"no_content", "content list"},
          {"malformed_block", "content block"},
          {"malformed_error", "isError"}
        ] do
      assert {:error, reason} = Client.call_tool(client, name, %{})
      assert reason =~ message
    end

    assert {:ok, %{"structuredContent" => [1, nil, "two"]}} =
             Client.call_tool(client, "structured", %{})
  end

  test "validates successful structured results against the original tool's schema without casts" do
    complete = %{"resultType" => "complete", "content" => []}
    int = %{"type" => "integer"}

    tools_and_results = [
      {"echo-text", int, Map.put(complete, "structuredContent", "42")},
      {"echo_text", %{"type" => "string"}, Map.put(complete, "structuredContent", "42")},
      {"integer", %{"$schema" => "http://json-schema.org/draft-07/schema#", "type" => "integer"},
       Map.put(complete, "structuredContent", 42)},
      {"array", %{"$defs" => %{"array" => %{"type" => "array"}}, "$ref" => "#/$defs/array"},
       Map.put(complete, "structuredContent", [1, nil])},
      {"nullable", %{"type" => "null"}, Map.put(complete, "structuredContent", nil)},
      {"missing", %{"type" => "null"}, complete},
      {"tool-error", int, Map.put(complete, "isError", true)}
    ]

    tools =
      for {name, schema, _response} <- tools_and_results do
        tool_def() |> Map.put("name", name) |> Map.put("outputSchema", schema)
      end

    results = Map.new(tools_and_results, fn {name, _schema, response} -> {name, response} end)
    client = start_client(tools: tools, call_results: results)

    assert {:error, message} = Client.call_tool(client, "echo-text", %{})
    assert message =~ "does not match outputSchema"

    for {name, value} <- [
          {"echo_text", "42"},
          {"integer", 42},
          {"array", [1, nil]},
          {"nullable", nil}
        ] do
      assert {:ok, %{"structuredContent" => ^value}} = Client.call_tool(client, name, %{})
    end

    assert {:error, message} = Client.call_tool(client, "missing", %{})
    assert message =~ "must include structuredContent"
    assert {:error, %{"isError" => true}} = Client.call_tool(client, "tool-error", %{})
  end

  test "rejects invalid schemas and unsupported schema dialects during discovery" do
    for {field, schema} <- [
          {"inputSchema", %{"type" => "object", "$schema" => "https://example.invalid/schema"}},
          {"inputSchema", %{"type" => "object", "$schema" => 42}},
          {"inputSchema", %{"type" => "object", "required" => ["duplicate", "duplicate"]}},
          {"outputSchema", %{"$schema" => "https://example.invalid/schema", "type" => "number"}},
          {"outputSchema", %{"$ref" => "https://example.invalid/remote-schema"}},
          {"outputSchema", nil}
        ] do
      assert {:error, reason} = reject_start(tools: [Map.put(tool_def(), field, schema)])
      assert reason =~ field
      assert_transport_stopped()
    end
  end

  test "rejects malformed list pages and stops the transport instead of exposing partial tools" do
    for {last_page, field} <- [
          {Map.delete(page([]), "tools"), "tools list"},
          {Map.delete(page([]), "resultType"), "resultType"},
          {page([Map.delete(tool_def(), "inputSchema")]), "tool definition"},
          {page([nil]), "tool definition"},
          {page([], false), "nextCursor"},
          {Map.put(page([]), "nextCursor", nil), "nextCursor"},
          {Map.put(page([]), "ttlMs", 1.5), "ttlMs"},
          {Map.put(page([]), "cacheScope", "shared"), "cacheScope"}
        ] do
      assert {:error, reason} =
               reject_start(
                 list_results: %{nil => page([tool_def()], "next"), "next" => last_page}
               )

      assert reason =~ field
      assert_transport_stopped()
    end
  end

  test "stops on a pagination cycle, even when a page is empty" do
    assert {:error, reason} =
             reject_start(list_results: %{nil => page([tool_def()], ""), "" => page([], "")})

    assert reason =~ "repeated nextCursor"
    assert_request(1, "server/discover", %{})
    assert_request(2, "tools/list", %{})
    assert_request(3, "tools/list", %{"cursor" => ""})
    refute_received {:mcp_request, _other}
    assert_transport_stopped()
  end

  test "stops discovery when a server keeps issuing fresh cursors without a final page" do
    pages =
      for n <- 1..256,
          into: %{nil => page([], "1")},
          do: {to_string(n), page([], to_string(n + 1))}

    assert {:error, reason} = reject_start(list_results: pages)
    assert reason =~ "exceeded 256 pages"
    assert_transport_stopped()
  end

  test "discover and all list pages share one startup deadline" do
    clock = :atomics.new(1, [])

    assert {:error, :timeout} =
             reject_start(
               [
                 discover_result: after_ms(clock, 2, discover_result(%{})),
                 list_results: %{
                   nil => after_ms(clock, 4, page([], "next")),
                   "next" => after_ms(clock, 5, page([tool_def()]))
                 }
               ],
               request_timeout: 10,
               monotonic_ms: fn -> :atomics.get(clock, 1) end
             )

    assert_request(1, "server/discover", %{})
    assert_request(2, "tools/list", %{})
    assert_request(3, "tools/list", %{"cursor" => "next"})
    assert :atomics.get(clock, 1) == 10
    assert_transport_stopped()
  end

  test "stops the transport when listing fails with a request error" do
    assert {:error, :list_failed} = reject_start(request_errors: %{"tools/list" => :list_failed})
    assert_transport_stopped()
  end

  test "request exit error notifies owner and makes future calls fail" do
    client =
      start_client(
        tools: [tool_def()],
        request_errors: %{"echo-text" => {:exit_status, 1}},
        test_pid: self()
      )

    assert {:error, {:exit_status, 1}} = Client.call_tool(client, "echo-text", %{"text" => "hi"})
    assert_transport_stopped()
    assert_receive {:mcp_client_down, ^client, "Local Tools", {:exit_status, 1}}

    assert {:error, message} = Client.call_tool(client, "echo-text", %{"text" => "hi"})
    assert message =~ "unavailable"
    assert Client.list_tools(client) == {:error, message}
  end

  test "an oversized response marks down only the client whose transport sent it" do
    offending =
      start_client(
        tools: [tool_def()],
        request_errors: %{"echo-text" => {:line_too_long, 10_485_761}}
      )

    healthy =
      start_supervised!(
        {Client,
         server_config: %ServerConfig{name: "Other Tools", command: "ignored"},
         transport: FakeTransport,
         transport_opts: [tools: [tool_def()]],
         notify_pid: self()},
        id: :healthy
      )

    assert {:error, {:line_too_long, 10_485_761}} =
             Client.call_tool(offending, "echo-text", %{"text" => "hi"})

    assert_receive {:mcp_client_down, ^offending, "Local Tools", {:line_too_long, 10_485_761}}

    assert {:error, message} = Client.call_tool(offending, "echo-text", %{"text" => "hi"})
    assert message =~ "Local Tools is unavailable"

    assert {:ok, _result} = Client.call_tool(healthy, "echo-text", %{"text" => "hi"})
    refute_received {:mcp_client_down, ^healthy, _name, _reason}
  end

  test "the client passes each call the transport value that the previous call returned" do
    client =
      start_supervised!(
        {Client,
         server_config: server_config(),
         transport: GenerationTransport,
         transport_opts: [test_pid: self()]}
      )

    assert_received {:generation_transport_request, "server/discover", 0}
    assert_received {:generation_transport_request, "tools/list", 1}

    send(client, :generation_transport_data)
    assert {:error, :timeout} = Client.call_tool(client, "echo-text", %{})
    assert_received {:generation_transport_request, "tools/call", 3}

    assert {:error, :timeout} = Client.call_tool(client, "echo-text", %{})
    assert_received {:generation_transport_request, "tools/call", 4}

    stop_supervised!(Client)
    assert_receive {:generation_transport_stopped, 5}
  end

  test "call_tool returns an error when the client process is gone" do
    client = start_client(tools: [tool_def()])
    stop_supervised!(Client)

    assert {:error, {:mcp_client_unavailable, _reason}} =
             Client.call_tool(client, "echo-text", %{"text" => "hi"})
  end

  test "transport crash notifies owner and makes future calls fail" do
    client = start_client(tools: [tool_def()], test_pid: self())

    assert_receive {:mcp_transport_started, transport}
    FakeTransport.crash(transport)
    assert_receive {:mcp_client_down, ^client, "Local Tools", :boom}

    assert {:error, message} = Client.call_tool(client, "echo-text", %{"text" => "hi"})
    assert message =~ "unavailable"
  end

  defp start_client(transport_opts, client_opts \\ []) do
    opts =
      [
        server_config: server_config(),
        transport: FakeTransport,
        transport_opts: transport_opts,
        notify_pid: self()
      ] ++ client_opts

    start_supervised!({Client, opts})
  end

  defp reject_start(transport_opts, client_opts \\ []) do
    Client.start(
      [
        server_config: server_config(),
        transport: FakeTransport,
        transport_opts: Keyword.put(transport_opts, :test_pid, self())
      ] ++ client_opts
    )
  end

  defp assert_request(id, method, params) do
    expected =
      Map.put(params, "_meta", %{
        "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities" => %{},
        "io.modelcontextprotocol/clientInfo" => %{"name" => "minga", "version" => Minga.version()}
      })

    assert_receive {:mcp_request,
                    %{"jsonrpc" => "2.0", "id" => ^id, "method" => ^method, "params" => ^expected}}
  end

  defp assert_transport_stopped do
    assert_receive {:mcp_transport_started, transport}
    ref = Process.monitor(transport)
    assert_receive {:mcp_transport_stopped, ^transport}
    assert_receive {:DOWN, ^ref, :process, ^transport, _reason}
  end

  defp discover_result(patch) do
    Map.merge(
      %{
        "resultType" => "complete",
        "supportedVersions" => ["2026-07-28"],
        "capabilities" => %{"tools" => %{}},
        "ttlMs" => 0,
        "cacheScope" => "public"
      },
      patch
    )
  end

  defp page(tools, cursor \\ nil, ttl \\ @static_ttl_ms) do
    result = %{
      "resultType" => "complete",
      "tools" => tools,
      "ttlMs" => ttl,
      "cacheScope" => "public"
    }

    if is_nil(cursor), do: result, else: Map.put(result, "nextCursor", cursor)
  end

  defp after_ms(clock, duration, result) do
    fn timeout ->
      if duration > timeout do
        :atomics.add(clock, 1, timeout)
        {:error, :timeout}
      else
        :atomics.add(clock, 1, duration)
        {:ok, result}
      end
    end
  end
end
