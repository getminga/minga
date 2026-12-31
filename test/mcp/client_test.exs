defmodule Minga.MCP.ClientTest do
  use ExUnit.Case, async: true

  alias Minga.MCP.Client
  alias Minga.MCP.Endpoint
  alias Minga.MCP.FakeTransport
  alias Minga.MCP.GenerationTransport

  @static_ttl_ms 9_007_199_254_740_991

  defp endpoint do
    %Endpoint{name: "Local Tools", command: "ignored"}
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

  test "returns an error instead of raising when the endpoint is missing" do
    assert {:error, reason} = Client.start([])
    assert reason =~ "endpoint is required"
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
    assert first.input_schema == tool_def()["inputSchema"]
    assert second.name == "echo_text"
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

  test "rejects invalid calls locally and sends corrected arguments unchanged" do
    tool = put_in(tool_def(), ["inputSchema", "additionalProperties"], %{"type" => "string"})

    closed =
      put_in(%{tool_def() | "name" => "closed"}, ["inputSchema", "additionalProperties"], false)

    client = start_client(tools: [tool, closed], test_pid: self())

    assert_request(1, "server/discover", %{})
    assert_request(2, "tools/list", %{})

    assert {:error, missing} = Client.call_tool(client, "echo-text", %{})
    assert missing =~ "missing required fields text"

    assert {:error, wrong_type} =
             Client.call_tool(client, "echo-text", %{"text" => "hi", "private-key" => 42_706})

    assert wrong_type =~ "expected a value of type string"
    refute wrong_type =~ "42706"
    refute wrong_type =~ "private-key"

    assert {:error, extra_field} =
             Client.call_tool(client, "closed", %{
               "text" => "hi",
               "private-key" => "private-value"
             })

    assert extra_field =~ "additional fields are not allowed"
    refute extra_field =~ "private-key"
    refute extra_field =~ "private-value"
    refute_received {:mcp_request, %{"method" => "tools/call"}}

    args = %{"text" => "  café  "}
    assert {:ok, _result} = Client.call_tool(client, "echo-text", args)
    assert_request(3, "tools/call", %{"name" => "echo-text", "arguments" => args})
    refute_received {:mcp_request, %{"method" => "tools/call"}}
  end

  test "bounds enum diagnostics by both choice count and encoded size" do
    oversized = String.duplicate("x", 128)
    escape_heavy = String.duplicate("\u0001", 32)
    choices = [oversized, escape_heavy, "brief", nil, 42, "later-choice"]
    schema = %{"enum" => choices}
    tool = put_in(tool_def(), ["inputSchema", "properties", "text"], schema)
    client = start_client(tools: [tool], test_pid: self())

    assert {:error, message} =
             Client.call_tool(client, "echo-text", %{"text" => "rejected-value"})

    assert message =~ ~s("text": expected one of: "brief", null, 42)
    assert message =~ "more choices omitted"
    refute message =~ "later-choice"
    refute message =~ oversized
    refute message =~ "\\u0001"
    refute message =~ "rejected-value"
    refute_received {:mcp_request, %{"method" => "tools/call"}}
  end

  test "reports a required const without echoing the rejected value or oversized literals" do
    oversized = String.duplicate("x", 128)
    tool = put_in(tool_def(), ["inputSchema", "properties", "text"], %{"const" => "summary"})

    long =
      put_in(%{tool_def() | "name" => "long"}, ["inputSchema", "properties", "text"], %{
        "const" => oversized
      })

    client = start_client(tools: [tool, long], test_pid: self())
    args = %{"text" => "rejected-value"}

    assert {:error, message} = Client.call_tool(client, "echo-text", args)
    assert message =~ ~s("text": expected one of: "summary")
    refute message =~ "rejected-value"

    assert {:error, message} = Client.call_tool(client, "long", args)
    assert message =~ "too large to show"
    refute message =~ oversized
    refute message =~ "rejected-value"
    refute_received {:mcp_request, %{"method" => "tools/call"}}
  end

  test "does not describe an open disjunction as a closed list of choices" do
    schema = %{"anyOf" => [%{"const" => "summary"}, %{"type" => "number"}]}
    tool = put_in(tool_def(), ["inputSchema", "properties", "text"], schema)
    client = start_client(tools: [tool], test_pid: self())

    assert {:error, message} = Client.call_tool(client, "echo-text", %{"text" => "invalid"})
    assert message =~ "did not satisfy anyOf"
    refute message =~ "expected one of"
    refute_received {:mcp_request, %{"method" => "tools/call"}}
  end

  test "explains numeric schema failures without changing valid numbers on the wire" do
    properties = %{
      "text" => %{"type" => "string"},
      "limit" => %{"type" => "integer", "minimum" => 1},
      "ids" => %{"type" => "array", "items" => %{"type" => "number"}, "uniqueItems" => true}
    }

    tool = put_in(tool_def(), ["inputSchema", "properties"], properties)
    client = start_client(tools: [tool], test_pid: self())

    assert_request(1, "server/discover", %{})
    assert_request(2, "tools/list", %{})

    assert {:error, range} =
             Client.call_tool(client, "echo-text", %{"text" => "hi", "limit" => 0})

    assert range =~ ~s("limit": expected a value of at least 1)

    assert {:error, duplicates} =
             Client.call_tool(client, "echo-text", %{"text" => "hi", "ids" => [1, 1.0]})

    assert duplicates =~ "uniqueItems"
    refute_received {:mcp_request, %{"method" => "tools/call"}}

    args = %{"text" => "hi", "ids" => [1.0, 2]}
    assert {:ok, _result} = Client.call_tool(client, "echo-text", args)
    assert_request(3, "tools/call", %{"name" => "echo-text", "arguments" => args})
  end

  test "rejects oversized argument trees without calling the server" do
    client = start_client(tools: [tool_def()], test_pid: self())

    assert_request(1, "server/discover", %{})
    assert_request(2, "tools/list", %{})

    deeply_nested = Enum.reduce(1..33, nil, fn _, inner -> [inner] end)

    for value <- [deeply_nested, List.duplicate(nil, 8_192)] do
      assert {:error, message} =
               Client.call_tool(client, "echo-text", %{"text" => "hi", "data" => value})

      assert message =~ "arguments exceed the size or nesting limit"
    end

    refute_received {:mcp_request, %{"method" => "tools/call"}}
  end

  test "a direct call uses refreshed input and output schemas" do
    first = Map.put(tool_def(), "outputSchema", %{"type" => "integer"})

    input_schema = %{
      "$schema" => "http://json-schema.org/draft-07/schema#",
      "type" => "object",
      "required" => ["text"],
      "properties" => %{"text" => %{"type" => "integer"}}
    }

    replacement = %{
      first
      | "inputSchema" => input_schema,
        "outputSchema" => %{"type" => "string"}
    }

    result = %{"resultType" => "complete", "content" => [], "structuredContent" => "updated"}

    client =
      start_client(
        test_pid: self(),
        list_results: %{nil => page([first], nil, 0)},
        call_results: %{"echo-text" => result}
      )

    assert_receive {:mcp_transport_started, transport}
    FakeTransport.replace_list_results(transport, %{nil => page([replacement])})

    assert {:error, message} = Client.call_tool(client, "echo-text", %{"text" => "old schema"})
    assert message =~ "expected a value of type integer"
    assert_request(1, "server/discover", %{})
    assert_request(2, "tools/list", %{})
    assert_request(3, "tools/list", %{})
    refute_received {:mcp_request, %{"method" => "tools/call"}}

    args = %{"text" => 42}
    assert {:ok, ^result} = Client.call_tool(client, "echo-text", args)
    assert_request(4, "tools/call", %{"name" => "echo-text", "arguments" => args})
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
    assert {:ok, [%{name: "new-tool"}]} = Client.list_tools(client)
    assert_request(4, "tools/list", %{})
  end

  test "a server without the tools capability is usable but receives no tool requests" do
    client =
      start_client(
        test_pid: self(),
        discover_result: discover_result(%{"capabilities" => %{"resources" => %{}}})
      )

    assert {:ok, []} = Client.list_tools(client)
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

  test "a connection does not disclose its launch arguments or environment when inspected" do
    endpoint = %Endpoint{
      name: "files",
      command: "serve",
      args: ["private-arg"],
      env: %{"TOKEN" => "private-env"}
    }

    refute inspect(endpoint) =~ "private-arg"
    refute inspect(endpoint) =~ "private-env"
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
    args = %{"text" => "hi"}

    assert {:error, message} = Client.call_tool(client, "echo-text", args)
    assert message =~ "does not match outputSchema"

    for {name, value} <- [
          {"echo_text", "42"},
          {"integer", 42},
          {"array", [1, nil]},
          {"nullable", nil}
        ] do
      assert {:ok, %{"structuredContent" => ^value}} = Client.call_tool(client, name, args)
    end

    assert {:error, message} = Client.call_tool(client, "missing", args)
    assert message =~ "must include structuredContent"
    assert {:error, %{"isError" => true}} = Client.call_tool(client, "tool-error", args)
  end

  test "a tool with an oversized schema does not block other tools on the server" do
    nested = Enum.reduce(1..33, %{}, fn _, inner -> %{"type" => "array", "items" => inner} end)
    many = Map.new(1..8_192, fn index -> {Integer.to_string(index), %{}} end)

    deep =
      put_in(%{tool_def() | "name" => "deep"}, ["inputSchema", "properties"], %{"n" => nested})

    wide = put_in(%{tool_def() | "name" => "wide"}, ["inputSchema", "properties"], many)
    client = start_client(tools: [deep, wide, tool_def()], test_pid: self())

    assert_request(1, "server/discover", %{})
    assert_request(2, "tools/list", %{})

    for name <- ["deep", "wide"] do
      assert {:error, reason} = Client.call_tool(client, name, %{"text" => "hi"})
      assert reason =~ "inputSchema exceeds the size or nesting limit"
    end

    refute_received {:mcp_request, %{"method" => "tools/call"}}
    args = %{"text" => "hi"}
    assert {:ok, _result} = Client.call_tool(client, "echo-text", args)
    assert_request(3, "tools/call", %{"name" => "echo-text", "arguments" => args})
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
         endpoint: %Endpoint{name: "Other Tools", command: "ignored"},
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
         endpoint: endpoint(), transport: GenerationTransport, transport_opts: [test_pid: self()]}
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
        endpoint: endpoint(),
        transport: FakeTransport,
        transport_opts: transport_opts,
        notify_pid: self()
      ] ++ client_opts

    start_supervised!({Client, opts})
  end

  defp reject_start(transport_opts, client_opts \\ []) do
    Client.start(
      [
        endpoint: endpoint(),
        transport: FakeTransport,
        transport_opts: Keyword.put(transport_opts, :test_pid, self())
      ] ++ client_opts
    )
  end

  defp assert_request(id, method, params) do
    expected =
      Map.put(params, "_meta", %{
        "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
        "io.modelcontextprotocol/clientCapabilities" => %{}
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
