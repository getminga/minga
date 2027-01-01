defmodule MingaAgent.ModelGateway.ChatCompletionsTest do
  use ExUnit.Case, async: true

  import Plug.Conn

  alias MingaAgent.InferenceRoute.{ConversationRef, Message, Model, Options, Request}
  alias MingaAgent.InferenceRoute.{ToolCall, ToolDeclaration, Usage}
  alias MingaAgent.ModelGateway.ChatCompletions

  @token "dummy-gateway-token"
  @model "team/MiXeD:model@current"

  test "discovers exact, unique IDs and ignores unusable entries" do
    base_url =
      gateway(fn %Plug.Conn{method: "GET", request_path: "/tenant/v1/models"} = conn ->
        assert get_req_header(conn, "authorization") == ["Bearer " <> @token]

        Req.Test.json(conn, %{
          "data" => [
            %{"id" => @model},
            %{"id" => " model with spaces "},
            %{"id" => @model},
            %{"id" => " "},
            %{"id" => 10},
            %{"name" => "no id"},
            nil
          ]
        })
      end)

    assert ChatCompletions.list_models(base_url <> "/tenant/v1", @token) ==
             {:ok, [@model, " model with spaces "]}
  end

  test "discovery keeps the first 512 usable IDs and measures the limit in UTF-8 bytes" do
    edge = String.duplicate("é", 127) <> "x"
    oversized = edge <> "x"
    ids = [edge | Enum.map(1..511, &"discovered-#{&1}")]

    base_url =
      gateway(fn conn ->
        records =
          Enum.concat([[oversized, "with\ncontrol", "echo-#{@token}", edge], ids, ["past-limit"]])

        Req.Test.json(conn, %{"data" => Enum.map(records, &%{"id" => &1})})
      end)

    assert ChatCompletions.list_models(base_url, @token) == {:ok, ids}
  end

  test "accepts an empty catalog but rejects malformed JSON and envelopes" do
    base_url =
      gateway(fn conn ->
        case conn.request_path do
          "/empty/models" -> Req.Test.json(conn, %{"data" => []})
          "/wrong-envelope/models" -> Req.Test.json(conn, %{"data" => %{"id" => @model}})
          "/malformed-json/models" -> send_resp(conn, 200, ~s({"data":[))
        end
      end)

    assert ChatCompletions.list_models(base_url <> "/empty", @token) == {:ok, []}

    for path <- ["/wrong-envelope", "/malformed-json"] do
      assert ChatCompletions.list_models(base_url <> path, @token) == {:error, :invalid_catalog}
    end
  end

  test "accepts a two MiB catalog but rejects more bytes before the response ends" do
    caller = self()
    catalog = JSON.encode!(%{"data" => [%{"id" => @model}]})
    padding = :binary.copy(" ", 2 * 1024 * 1024 - byte_size(catalog))

    base_url =
      gateway(fn conn ->
        case conn.request_path do
          "/bounded/models" ->
            send_resp(conn, 200, [catalog, padding])

          "/oversized/models" ->
            conn = conn |> send_chunked(200) |> write_chunk([catalog, padding, " "])
            hold_open(conn, caller)
        end
      end)

    assert ChatCompletions.list_models(base_url <> "/bounded", @token) == {:ok, [@model]}

    assert ChatCompletions.list_models(base_url <> "/oversized", @token) ==
             {:error, :invalid_catalog}

    assert_receive {:gateway_waiting, server}
    send(server, :close)
  end

  test "a catalog deadline cannot be extended by continued body data" do
    test = self()

    base_url =
      gateway(fn conn ->
        conn = conn |> send_chunked(200) |> write_chunk(~s({"data":[]})) |> write_chunk(" ")
        send(test, {:catalog_streaming, self()})
        continue_catalog(conn)
      end)

    schedule_deadline = fn watcher, message, _deadline ->
      send(test, {:deadline_armed, fn -> send(watcher, message) end})
    end

    request =
      Task.async(fn ->
        ChatCompletions.list_models(base_url, @token, schedule_deadline: schedule_deadline)
      end)

    assert_receive {:deadline_armed, expire}
    assert_receive {:catalog_streaming, server}
    refute Task.yield(request, 0)

    expire.()
    assert Task.await(request, timeout()) == {:error, :unavailable}
    send(server, :close)
  end

  defp continue_catalog(conn) do
    receive do
      :close -> conn
    after
      25 ->
        case chunk(conn, " ") do
          {:ok, conn} -> continue_catalog(conn)
          {:error, _reason} -> conn
        end
    end
  end

  test "streams text and reassembles interleaved tool calls, then sends their results" do
    caller = self()

    base_url =
      gateway(fn %Plug.Conn{method: "POST", request_path: "/tenant/v1/chat/completions"} = conn ->
        assert get_req_header(conn, "authorization") == ["Bearer " <> @token]
        assert get_req_header(conn, "accept") == ["text/event-stream"]
        assert get_req_header(conn, "content-type") == ["application/json"]
        {:ok, body, conn} = read_body(conn)
        payload = JSON.decode!(body)
        send(caller, {:completion_request, payload})

        if Enum.any?(payload["messages"], &(&1["role"] == "tool")) do
          sse(conn, [choice(%{"content" => "Done."}), choice(%{}, "stop"), "data: [DONE]\n\n"])
        else
          tool_stream(conn)
        end
      end)

    base_url = base_url <> "/tenant/v1"
    original = request([%Message{role: :user, content: [{:text, "Inspect both files"}]}])

    assert {:ok, response} = ChatCompletions.stream(base_url, @token, original)

    assert [
             {:text, "Inspecting "},
             {:text, "files."},
             {:usage, %Usage{input_tokens: 9, cache_read_tokens: 3, output_tokens: 7}},
             {:tool_call,
              %ToolCall{id: "call_0", name: "read", arguments: %{"path" => "a.ex"}} = a},
             {:tool_call,
              %ToolCall{id: "call_1", name: "read", arguments: %{"path" => "b.ex"}} = b},
             {:finish, :tool_calls}
           ] = Enum.to_list(response.events)

    assert_receive {:completion_request, payload}

    assert %{
             "model" => @model,
             "max_completion_tokens" => 123,
             "stream" => true,
             "messages" => [
               %{"role" => "system", "content" => "Use your tools."},
               %{"role" => "user", "content" => "Inspect both files"}
             ],
             "tools" => [
               %{
                 "type" => "function",
                 "function" => %{
                   "name" => "read",
                   "description" => "Read a file",
                   "parameters" => %{"type" => "object", "required" => ["path"]}
                 }
               }
             ]
           } = payload

    refute Map.has_key?(payload, "max_tokens")

    continuation = %{
      original
      | messages:
          original.messages ++
            [
              %Message{
                role: :assistant,
                content: [{:text, ""}, {:tool_call, a}, {:tool_call, b}]
              },
              %Message{
                role: :tool,
                content: [
                  {:tool_result, a.id, [{:text, "file a"}], false},
                  {:tool_result, b.id, [{:text, "file b is missing"}], true}
                ]
              }
            ]
    }

    assert {:ok, response} = ChatCompletions.stream(base_url, @token, continuation)
    assert Enum.to_list(response.events) == [{:text, "Done."}, {:finish, :stop}]
    assert_receive {:completion_request, %{"model" => @model, "messages" => messages}}

    assert [
             %{"role" => "system"},
             %{"role" => "user"},
             %{"role" => "assistant", "content" => nil, "tool_calls" => calls},
             %{"role" => "tool", "tool_call_id" => "call_0", "content" => "file a"},
             %{"role" => "tool", "tool_call_id" => "call_1", "content" => "file b is missing"}
           ] = messages

    assert Enum.map(calls, fn %{"id" => id, "type" => "function", "function" => function} ->
             {id, function["name"], JSON.decode!(function["arguments"])}
           end) == [{a.id, a.name, a.arguments}, {b.id, b.name, b.arguments}]
  end

  test "forwards selectable reasoning levels and omits off, default, and nil" do
    caller = self()

    base_url =
      gateway(fn conn ->
        {:ok, body, conn} = read_body(conn)
        send(caller, {:completion_request, JSON.decode!(body)})
        sse(conn, [choice(%{"content" => "ok"}), choice(%{}, "stop"), "data: [DONE]\n\n"])
      end)

    original = request([])

    for {effort, expected} <- [
          {nil, nil},
          {"off", nil},
          {"default", nil},
          {"none", "none"},
          {"high", "high"}
        ] do
      attempt = %{original | options: %{original.options | reasoning: effort}}
      assert {:ok, response} = ChatCompletions.stream(base_url, @token, attempt)
      assert Enum.to_list(response.events) == [{:text, "ok"}, {:finish, :stop}]
      assert_receive {:completion_request, payload}

      if expected do
        assert payload["reasoning_effort"] == expected
      else
        refute Map.has_key?(payload, "reasoning_effort")
      end
    end
  end

  test "returns only safe atoms for HTTP errors and neither follows nor retries requests" do
    caller = self()

    base_url =
      gateway(fn conn ->
        send(caller, {:gateway_request, conn.method, conn.request_path})
        [status | _endpoint] = String.split(conn.request_path, "/", trim: true)

        case status do
          "307" ->
            conn
            |> put_resp_header("location", "/200/redirected")
            |> send_resp(307, "do not forward")

          "401" ->
            conn
            |> send_chunked(401)
            |> write_chunk("sensitive provider error body")
            |> hold_open(caller)

          status ->
            send_resp(conn, String.to_integer(status), "sensitive provider error body")
        end
      end)

    for {status, error} <- [
          {401, :unauthorized},
          {403, :unauthorized},
          {307, :unavailable},
          {503, :unavailable}
        ] do
      url = base_url <> "/#{status}"
      catalog_path = "/#{status}/models"
      completion_path = "/#{status}/chat/completions"

      assert ChatCompletions.list_models(url, @token) == {:error, error}
      assert ChatCompletions.stream(url, @token, request([])) == {:error, error}
      assert_receive {:gateway_request, "GET", ^catalog_path}
      assert_receive {:gateway_request, "POST", ^completion_path}
      refute_received {:gateway_request, _method, _path}

      if status == 401 do
        assert_receive {:gateway_waiting, catalog_server}
        assert_receive {:gateway_waiting, completion_server}
        send(catalog_server, :close)
        send(completion_server, :close)
      end
    end
  end

  test "reports in-stream provider errors and truncated responses without exposing their bodies" do
    base_url =
      gateway(fn conn ->
        case conn.request_path do
          "/provider-error/chat/completions" ->
            sse(conn, [choice(%{"content" => "partial"}), frame(%{"error" => "private body"})])

          "/truncated/chat/completions" ->
            sse(conn, [choice(%{"content" => "partial"})])

          "/invalid-call/chat/completions" ->
            sse(conn, [
              choice(%{"tool_calls" => [fragment(0, "call_0", "read", "not JSON")]}),
              choice(%{}, "tool_calls"),
              "data: [DONE]\n\n"
            ])

          "/length/chat/completions" ->
            sse(conn, [
              choice(%{"tool_calls" => [fragment(0, "call_0", "read", "{")]}),
              choice(%{}, "length")
            ])
        end
      end)

    for {path, expected} <- [
          {"provider-error", [{:text, "partial"}, {:finish, {:error, :unavailable}}]},
          {"truncated", [{:text, "partial"}, {:finish, {:error, :invalid_stream}}]},
          {"invalid-call", [{:finish, {:error, :invalid_stream}}]},
          {"length", [{:finish, :length}]}
        ] do
      assert {:ok, response} =
               ChatCompletions.stream(base_url <> "/" <> path, @token, request([]))

      assert Enum.to_list(response.events) == expected
    end
  end

  test "rejects an oversized completion without waiting for an unfinished SSE frame or EOF" do
    caller = self()

    base_url =
      gateway(fn conn ->
        conn =
          sse(conn, [
            choice(%{"content" => "partial"}),
            ["data: ", :binary.copy(" ", 8 * 1024 * 1024)]
          ])

        hold_open(conn, caller)
      end)

    assert {:ok, response} = ChatCompletions.stream(base_url, @token, request([]))

    assert Enum.to_list(response.events) == [
             {:text, "partial"},
             {:finish, {:error, :invalid_stream}}
           ]

    assert_receive {:gateway_waiting, server}
    send(server, :close)
  end

  test "returns a safe terminal error when the completion echoes its bearer token" do
    base_url = gateway(fn conn -> sse(conn, [choice(%{"content" => @token})]) end)

    assert {:ok, response} = ChatCompletions.stream(base_url, @token, request([]))
    assert Enum.to_list(response.events) == [{:finish, {:error, :secret_echo}}]
  end

  test "delivers text before the gateway closes and can be cancelled by another process" do
    caller = self()

    base_url =
      gateway(fn conn -> conn |> sse([choice(%{"content" => "first"})]) |> hold_open(caller) end)

    assert {:ok, response} = ChatCompletions.stream(base_url, @token, request([]))
    assert_receive {:gateway_waiting, server}

    reader =
      Task.async(fn ->
        Enum.map(response.events, fn event ->
          send(caller, {:gateway_event, event})
          event
        end)
      end)

    assert_receive {:gateway_event, {:text, "first"}}
    assert :ok = response.cancel.()
    assert :ok = response.cancel.()
    assert Task.await(reader, timeout()) == [{:text, "first"}, {:finish, {:error, :cancelled}}]
    send(server, :close)
  end

  test "preserves :timeout when a gateway stream times out after opening and emitting text" do
    caller = self()

    base_url =
      gateway(fn conn -> conn |> sse([choice(%{"content" => "first"})]) |> hold_open(caller) end)

    assert {:ok, response} =
             ChatCompletions.stream(
               base_url,
               @token,
               request([]),
               # The same timeout covers the first SSE response on busy CI runners.
               receive_timeout: 5_000
             )

    assert Enum.to_list(response.events) == [{:text, "first"}, {:finish, {:error, :timeout}}]

    assert {:timeout, message} = MingaAgent.ModelGateway.Route.classify_error(:timeout)
    assert message =~ "timed out"
    refute message =~ "network connection"

    assert_receive {:gateway_waiting, server}
    send(server, :close)
  end

  test "preserves :timeout when the overall stream deadline fires after emitting text" do
    caller = self()

    base_url =
      gateway(fn conn -> conn |> sse([choice(%{"content" => "first"})]) |> hold_open(caller) end)

    schedule_deadline = fn watcher, message, _deadline ->
      send(caller, {:deadline_armed, fn -> send(watcher, message) end})
    end

    assert {:ok, response} =
             ChatCompletions.stream(
               base_url,
               @token,
               request([]),
               schedule_deadline: schedule_deadline
             )

    assert_receive {:deadline_armed, expire}
    assert_receive {:gateway_waiting, server}

    reader =
      Task.async(fn ->
        Enum.map(response.events, fn event ->
          send(caller, {:gateway_event, event})
          event
        end)
      end)

    assert_receive {:gateway_event, {:text, "first"}}
    expire.()
    assert Task.await(reader, timeout()) == [{:text, "first"}, {:finish, {:error, :timeout}}]
    send(server, :close)
  end

  defp gateway(plug) do
    {:ok, pid} =
      start_supervised(
        {Bandit,
         plug: fn conn, _opts -> plug.(conn) end,
         port: 0,
         ip: {127, 0, 0, 1},
         startup_log: false,
         thousand_island_options: [num_acceptors: 1]}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    "http://127.0.0.1:#{port}"
  end

  defp hold_open(conn, caller) do
    send(caller, {:gateway_waiting, self()})

    receive do
      :close -> conn
    after
      timeout() -> conn
    end
  end

  defp timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)

  defp request(messages) do
    {:ok, model} =
      Model.new(
        id: @model,
        display_name: @model,
        context_window: 8_192,
        max_output: 512,
        reasoning_levels: ["off"],
        tools?: true,
        images_in?: false,
        tool_result_images?: false,
        compaction: :native,
        usage: :tokens,
        cost: :metered
      )

    {:ok, conversation} =
      ConversationRef.new(
        session_id: nil,
        owner: self(),
        epoch_id: "epoch",
        conversation_revision: 0,
        request_id: make_ref(),
        purpose: :turn
      )

    %Request{
      model: model,
      system: "Use your tools.",
      messages: messages,
      tools: [
        %ToolDeclaration{
          name: "read",
          description: "Read a file",
          input_schema: %{
            "type" => "object",
            "properties" => %{"path" => %{"type" => "string"}},
            "required" => ["path"]
          }
        }
      ],
      conversation: conversation,
      options: %Options{max_output_tokens: 123}
    }
  end

  defp tool_stream(conn) do
    first =
      choice(%{
        "content" => "Inspecting ",
        "tool_calls" => [
          fragment(1, "call_1", "read", ~s({"path":"b)),
          fragment(0, "call_0", "re", ~s({"path":"a))
        ]
      })

    <<head::binary-size(17), tail::binary>> = first

    sse(conn, [
      head,
      tail,
      choice(%{
        "content" => "files.",
        "tool_calls" => [fragment(0, nil, "ad", ~s(.ex"})), fragment(1, nil, nil, ~s(.ex"}))]
      }),
      choice(%{}, "tool_calls"),
      frame(%{
        "choices" => [],
        "usage" => %{
          "prompt_tokens" => 12,
          "prompt_tokens_details" => %{"cached_tokens" => 3},
          "completion_tokens" => 7
        }
      }),
      "data: [DONE]\n\n"
    ])
  end

  defp sse(conn, chunks) do
    conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)

    Enum.reduce(chunks, conn, fn bytes, conn -> write_chunk(conn, bytes) end)
  end

  defp write_chunk(conn, bytes) do
    {:ok, conn} = chunk(conn, bytes)
    conn
  end

  defp frame(data), do: "data: #{JSON.encode!(data)}\n\n"

  defp choice(delta, finish \\ nil) do
    frame(%{"choices" => [%{"index" => 0, "delta" => delta, "finish_reason" => finish}]})
  end

  defp fragment(index, id, name, arguments) do
    %{"index" => index, "id" => id, "function" => %{"name" => name, "arguments" => arguments}}
  end
end
