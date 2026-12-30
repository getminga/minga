Code.require_file("../../../scripts/drive/load.exs", __DIR__)

defmodule Drive.MCPTest do
  use ExUnit.Case, async: true
  alias Drive.{Actions, MCP, Runtime}
  alias Minga.MCP.Protocol

  @version "2026-07-28"
  @version_key "io.modelcontextprotocol/protocolVersion"
  @caps "io.modelcontextprotocol/clientCapabilities"

  setup do
    {:ok, runtime} = Runtime.start_link()
    on_exit(fn -> if Process.alive?(runtime), do: Runtime.shutdown(runtime, true) end)
    %{runtime: runtime}
  end

  defp exchange(runtime, messages) do
    owner = self()

    lines =
      Enum.map(messages, fn message ->
        if is_binary(message), do: message, else: JSON.encode!(message)
      end)

    MCP.serve(lines, &send(owner, {:reply, &1}), &Runtime.call(%{runtime: runtime}, &1, &2), fn ->
      Runtime.close_launches(runtime)
    end)

    drain(%{})
  end

  defp drain(replies) do
    receive do
      {:reply, reply} -> drain(Map.put(replies, reply["id"], reply))
    after
      0 -> replies
    end
  end

  defp complete(%{"jsonrpc" => "2.0", "result" => result}) do
    assert result["resultType"] == "complete"
    assert result["_meta"]["io.modelcontextprotocol/serverInfo"]["name"] == "minga-drive"
    result
  end

  defp request(id, method, meta),
    do: %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => %{"_meta" => meta}}

  defp call(id, name, args),
    do: Protocol.request(id, "tools/call", %{"name" => name, "arguments" => args})

  test "discovery is optional and each request must independently declare protocol and capabilities",
       %{runtime: runtime} do
    meta = %{@version_key => @version, @caps => %{}}

    replies =
      exchange(runtime, [
        request(1, "tools/list", meta),
        request(2, "server/discover", meta),
        request(3, "tools/list", Map.delete(meta, @caps)),
        request(4, "tools/list", %{meta | @caps => []}),
        request(5, "tools/list", %{meta | @version_key => nil}),
        request(6, "tools/list", %{
          meta
          | @caps => %{"extensions" => %{"example.com/test" => %{}}}
        })
      ])

    list = complete(replies[1])
    discovery = complete(replies[2])
    assert discovery["supportedVersions"] == [@version]
    assert discovery["capabilities"] == %{"tools" => %{}}
    assert is_binary(discovery["instructions"])

    for result <- [list, discovery] do
      assert is_integer(result["ttlMs"]) and result["ttlMs"] >= 0
      assert result["cacheScope"] == "public"
    end

    assert Enum.any?(list["tools"], &(&1["name"] == "list_instances"))
    refute Map.has_key?(list, "nextCursor")
    assert list["tools"] == complete(replies[6])["tools"]
    for id <- 3..5, do: assert(replies[id]["error"]["code"] == -32_602)
  end

  test "old initialization and unsupported versions never negotiate a fallback", %{
    runtime: runtime
  } do
    replies =
      exchange(runtime, [
        request(1, "server/discover", %{@version_key => "2025-11-25", @caps => %{}}),
        %{
          "jsonrpc" => "2.0",
          "id" => 2,
          "method" => "initialize",
          "params" => %{"protocolVersion" => "2025-11-25"}
        },
        %{"jsonrpc" => "2.0", "method" => "notifications/initialized"},
        Protocol.request(3, "ping", %{}),
        Protocol.request(4, "tools/list", %{"cursor" => ""}),
        Protocol.request(5, "initialize", %{}),
        Protocol.request(6, "tools/call", %{"name" => "list_instances"})
      ])

    assert map_size(replies) == 6
    assert replies[1]["error"]["code"] == -32_022

    assert replies[1]["error"]["data"] == %{
             "supported" => [@version],
             "requested" => "2025-11-25"
           }

    assert replies[2]["error"]["message"] =~ @version
    for id <- [2, 4], do: assert(replies[id]["error"]["code"] == -32_602)
    for id <- [3, 5], do: assert(replies[id]["error"]["code"] == -32_601)
    assert complete(replies[6])["structuredContent"]["instances"] == []
  end

  test "malformed messages are RPC errors, schema errors and missing apps are tool results", %{
    runtime: runtime
  } do
    replies =
      exchange(runtime, [
        "not JSON",
        request("method", [], %{}),
        call("name", %{}, %{}),
        call("args", "list_instances", nil),
        call("missing", "list_targets", %{"instance" => "missing"}),
        call("integer", "quit", %{"instance" => 1}),
        call("width", "launch", %{"width" => true, "height" => 100})
      ])

    assert replies[nil]["error"]["code"] == -32_700
    assert replies["method"]["error"]["code"] == -32_600
    for id <- ["name", "args"], do: assert(replies[id]["error"]["code"] == -32_602)

    for {id, message} <- [
          {"missing", "no instance 'missing'"},
          {"integer", "arguments.instance"},
          {"width", "arguments.width"}
        ] do
      result = complete(replies[id])
      assert result["isError"]
      assert hd(result["content"])["text"] =~ message
    end
  end

  test "a blocked reply does not prevent cancellation of another running call" do
    owner = self()

    write = fn reply ->
      send(owner, {:writing, self(), reply["id"]})

      receive do
        :drain -> :ok
      end
    end

    run = fn _, _ ->
      send(owner, {:started, self()})

      receive do
        :release -> Actions.reply(%{"ok" => true})
      end
    end

    input =
      Stream.map(
        [
          call(1, "list_instances", %{}),
          Protocol.request(2, "tools/list", %{}),
          Protocol.cancel(1)
        ],
        fn
          %{"method" => "notifications/cancelled"} = cancel ->
            send(owner, {:reader, self()})

            receive do
              :cancel -> JSON.encode!(cancel)
            end

          request ->
            JSON.encode!(request)
        end
      )

    server =
      Task.async(fn -> MCP.serve(input, write, run, fn -> send(owner, :closed) end) end)

    assert_receive {:started, worker}
    assert_receive {:writing, writer, 2}
    assert_receive {:reader, reader}
    send(reader, :cancel)
    assert_receive :closed
    send(worker, :release)
    send(writer, :drain)
    assert :ok == Task.await(server)
    refute_received {:writing, _, 1}
  end

  test "saturation does not block discovery and cancellation suppresses only the matching typed ID" do
    owner = self()

    lines =
      Stream.resource(
        fn -> send(owner, {:reader, self()}) end,
        fn state ->
          receive do
            :eof -> {:halt, state}
            {:message, message} -> {[JSON.encode!(message)], state}
          end
        end,
        fn _ -> :ok end
      )

    call = fn "list_instances", _args ->
      send(owner, {:waiting, self()})

      receive do
        :release -> Actions.reply(%{"ok" => true, "instances" => []})
      end
    end

    server =
      Task.async(fn -> MCP.serve(lines, &send(owner, {:reply, &1}), call, fn -> :ok end) end)

    assert_receive {:reader, reader}

    workers =
      for id <- ["0" | Enum.to_list(0..14)] do
        send(reader, {:message, call(id, "list_instances", %{})})
        assert_receive {:waiting, worker}
        worker
      end

    send(reader, {:message, call("overflow", "list_instances", %{})})
    send(reader, {:message, Protocol.cancel(0)})
    send(reader, {:message, call("busy", "list_instances", %{})})
    send(reader, {:message, Protocol.request("live", "server/discover", %{})})

    for id <- ["overflow", "busy"] do
      assert_receive {:reply, %{"id" => ^id, "error" => %{"code" => 1}}}
    end

    assert_receive {:reply, %{"id" => "live", "result" => %{"supportedVersions" => [@version]}}}

    Enum.each(workers, &send(&1, :release))

    for id <- ["0" | Enum.to_list(1..14)] do
      assert_receive {:reply,
                      %{"id" => ^id, "result" => %{"structuredContent" => %{"instances" => []}}}}
    end

    send(reader, {:message, call("again", "list_instances", %{})})
    assert_receive {:waiting, last}
    send(last, :release)
    send(reader, :eof)
    assert :ok == Task.await(server)
    assert_received {:reply, %{"id" => "again", "result" => _}}
    refute_received {:reply, %{"id" => 0}}
  end

  @tag :tmp_dir
  test "same-checkout launches rebuild serially without blocking other checkouts", %{
    runtime: runtime,
    tmp_dir: dir
  } do
    owner = self()

    build = fn root ->
      send(owner, {:building, root, self()})

      receive do
        :release ->
          binary =
            Path.join(
              root,
              "macos/DerivedData/Build/Products/Debug/Minga.app/Contents/MacOS/Minga"
            )

          File.mkdir_p!(Path.dirname(binary))
          File.touch!(binary)
      end
    end

    run = fn path -> Task.async(fn -> Runtime.ensure_built!(runtime, path, build) end) end
    first = run.(dir)
    assert_receive {:building, ^dir, pid}
    second = run.(dir)
    other = Path.join(dir, "other")
    concurrent = run.(other)
    assert_receive {:building, ^other, other_pid}
    send(other_pid, :release)
    Task.await(concurrent)
    refute_received {:building, ^dir, _}
    send(pid, :release)
    Task.await(first)
    assert_receive {:building, ^dir, next}
    send(next, :release)
    Task.await(second)
  end
end
