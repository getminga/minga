defmodule MingaAgent.Providers.Native.ReqLLMAdapterTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Config, as: AgentConfig
  alias MingaAgent.ModelSelection.Credential.ApiKey
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.Providers.Native.ReqLLMAdapter
  alias ReqLLM.StreamResponse.MetadataHandle

  defp build_stream_response(chunks, usage \\ %{}, response_metadata \\ %{}) do
    metadata = Map.merge(%{usage: usage, finish_reason: :stop}, response_metadata)
    {:ok, handle} = MetadataHandle.start_link(fn -> metadata end)

    %ReqLLM.StreamResponse{
      stream: chunks,
      metadata_handle: handle,
      cancel: fn -> :ok end,
      model: ModelSelectionFixture.selection().request_model,
      context: ReqLLM.Context.new()
    }
  end

  test "a provider's own client is asked for Apple's system model, so no test reaches the host's helper" do
    owner = self()
    apple = %LLMDB.Model{provider: :apple, id: "system"}

    client = fn model, messages, opts ->
      send(owner, {:asked, model, messages, opts})
      {:error, :held_by_the_test}
    end

    assert {:error, :held_by_the_test} = ReqLLMAdapter.stream(client, apple, [], max_tokens: 1)
    assert_received {:asked, ^apple, [], [max_tokens: 1]}

    # Any other Apple model is no route at all, whichever client is asked.
    other = %LLMDB.Model{provider: :apple, id: "another"}
    assert {:error, :invalid_apple_route} = ReqLLMAdapter.stream(client, other, [], [])
    refute_received {:asked, ^other, _messages, _opts}
  end

  test "host outcome metadata never reaches a provider and opaque provider metadata survives" do
    for output <- [nil, %{"opaque" => "provider-owned"}] do
      metadata = %{
        output: output,
        is_error: true,
        tool_outcome: :error,
        tool_outcome_reason: :approval_timeout,
        provider_payload: %{"opaque" => [1, 2]}
      }

      message = ReqLLM.Context.tool_result_message("shell", "tool", "expired", metadata)
      projected = ReqLLMAdapter.request_message(message)
      refute Map.has_key?(projected.metadata, :tool_outcome)
      refute Map.has_key?(projected.metadata, :tool_outcome_reason)
      assert projected.metadata.is_error
      assert projected.metadata.provider_payload == metadata.provider_payload
      assert message.metadata == metadata
      if is_map(output), do: assert(projected.metadata.output == output)
    end
  end

  test "builds request-local credential, cache, token, and reasoning options" do
    config = %AgentConfig{prompt_cache: true}
    selection = selection()

    assert {:ok, opts} =
             ReqLLMAdapter.stream_opts(
               selection,
               [],
               config,
               auth_mode: :api_key,
               api_key: "request-secret"
             )

    assert opts[:tools] == []
    assert opts[:max_tokens] == 4_096
    refute Keyword.has_key?(opts, :base_url)
    assert opts[:auth_mode] == :api_key
    assert opts[:api_key] == "request-secret"
    assert opts[:provider_options][:anthropic_prompt_cache] == true
    assert opts[:provider_options][:anthropic_cache_messages] == true
    assert opts[:reasoning_effort] == :high
    refute Keyword.has_key?(opts, :stream_idle_timeout)
    refute Keyword.has_key?(opts, :receive_timeout)

    budgeted = ReqLLMAdapter.put_idle_budget([receive_timeout: 30], 150)
    assert budgeted[:stream_idle_timeout] == :infinity
    assert budgeted[:receive_timeout] == 5_150

    unlimited = ReqLLMAdapter.put_idle_budget([], :infinity)
    assert unlimited[:stream_idle_timeout] == :infinity
    assert unlimited[:receive_timeout] == :infinity
  end

  test "server_compaction_client retains ReqLLM receive_timeout deadline on SSE keepalive comments" do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    test_pid = self()

    server_task =
      Task.async(fn ->
        case :gen_tcp.accept(listener, 5_000) do
          {:ok, socket} ->
            {:ok, _req} = :gen_tcp.recv(socket, 0, 5_000)

            :ok =
              :gen_tcp.send(
                socket,
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\n\r\n: keepalive\n\n"
              )

            send(test_pid, :sse_headers_sent)

            receive do
              :close_sse -> :gen_tcp.close(socket)
            after
              5_000 -> :gen_tcp.close(socket)
            end

          {:error, _reason} ->
            :ok
        end
      end)

    on_exit(fn ->
      if Process.alive?(server_task.pid), do: send(server_task.pid, :close_sse)
    end)

    selection =
      ModelSelectionFixture.selection(
        request_provider: :openai,
        model_provider: "openai",
        model_id: "gpt-5.4",
        family: "openai_responses_compatible",
        wire_protocol: "openai_responses",
        path: "/responses",
        base_url: "http://127.0.0.1:#{port}/v1"
      )

    compact =
      ReqLLMAdapter.server_compaction_client(
        &ReqLLM.stream_text/3,
        selection,
        %AgentConfig{stream_idle_timeout_ms: 300_000},
        fn -> {:ok, [api_key: "sk-test"]} end,
        [],
        fn -> [receive_timeout: 200] end
      )

    assert {:error, reason} = compact.([ReqLLM.Context.user("hi")])
    assert_receive :sse_headers_sent
    assert reason == :timeout or match?(%ReqLLM.Error.API.Stream{cause: :timeout}, reason)

    send(server_task.pid, :close_sse)
    Task.await(server_task)
  end

  test "reasoning levels become semantic request options across provider protocols" do
    for {provider, model, level, effort} <- [
          {:anthropic, "claude-sonnet-4-20250514", "high", :high},
          {:openai, "o4-mini", "medium", :medium},
          {:deepseek, "deepseek-reasoner", "low", :low},
          {:openai, "o3-mini", "off", nil},
          {:openai_codex, "gpt-5.5", "high", :high}
        ] do
      selection = ModelSelectionFixture.selection(request_provider: provider, model_id: model)
      assert {:ok, selection} = MingaAgent.ModelSelection.with_reasoning(selection, level)
      assert {:ok, opts} = ReqLLMAdapter.stream_opts(selection, [], %AgentConfig{}, [])

      if effort do
        assert Keyword.fetch!(opts, :reasoning_effort) == effort
      else
        refute Keyword.has_key?(opts, :reasoning_effort)
      end

      provider_options = Keyword.get(opts, :provider_options, [])
      refute Keyword.has_key?(provider_options, :additional_model_request_fields)
    end
  end

  test "cache options follow the executing protocol rather than the model source owner" do
    for {request_provider, owner, expected_cache?} <- [
          {:anthropic, "openai", true},
          {:openai, "anthropic", false}
        ] do
      selection =
        ModelSelectionFixture.selection(request_provider: request_provider, model_provider: owner)

      assert {:ok, opts} =
               ReqLLMAdapter.stream_opts(selection, [], %AgentConfig{prompt_cache: true},
                 auth_mode: :api_key,
                 api_key: "fixture-key"
               )

      assert get_in(opts, [:provider_options, :anthropic_prompt_cache]) == true == expected_cache?
    end
  end

  test "compaction cannot exceed the active model output budget" do
    parent = self()

    selection =
      ModelSelectionFixture.selection(
        limits: %{context: 2_000, input: nil, output: 100, request_output: 80}
      )

    client = fn _model, _messages, opts ->
      send(parent, {:summary_budget, opts[:max_tokens]})
      {:ok, build_stream_response([ReqLLM.StreamChunk.text("summary")])}
    end

    summary =
      ReqLLMAdapter.summary_client(client, selection, %AgentConfig{}, fn ->
        {:ok, [auth_mode: :api_key, api_key: "fixture-openai-key"]}
      end)

    assert {:ok, "summary", _usage} = summary.([], max_tokens: 4_096)
    assert_receive {:summary_budget, 80}
    assert {:ok, "summary", _usage} = summary.([], max_tokens: 40)
    assert_receive {:summary_budget, 40}
  end

  test "processes streaming text, thinking, tool calls, and usage into neutral turn data" do
    parent = self()

    stream_response =
      build_stream_response(
        [
          ReqLLM.StreamChunk.text("hello"),
          ReqLLM.StreamChunk.thinking("thinking"),
          ReqLLM.StreamChunk.tool_call("grep", %{"pattern" => "needle"}, %{id: "tc_1"}),
          ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
        ],
        %{input_tokens: 10, output_tokens: 5}
      )

    assert {:ok, result} =
             ReqLLMAdapter.process_stream(stream_response,
               on_text: fn text -> send(parent, {:text, text}) end,
               on_thinking: fn text -> send(parent, {:thinking, text}) end,
               on_tool_call: fn chunk -> send(parent, {:tool, chunk}) end
             )

    assert_received {:text, "hello"}
    assert_received {:thinking, "thinking"}

    assert_received {:tool,
                     %ReqLLMAdapter.ToolCall{
                       id: "tc_1",
                       name: "grep",
                       arguments: %{"pattern" => "needle"}
                     }}

    assert %ReqLLMAdapter.TurnResult{tool_calls: tool_calls, usage: usage} = result

    assert [
             %ReqLLMAdapter.ToolCall{
               id: "tc_1",
               name: "grep",
               arguments: %{"pattern" => "needle"}
             }
           ] = tool_calls

    assert usage.input_tokens == 10
    assert usage.output_tokens == 5
  end

  test "the next encoded Anthropic request preserves supported continuation blocks and tool groups" do
    opaque = %{
      "type" => "server_tool_use",
      "id" => "server_1",
      "name" => "web_search",
      "input" => %{"query" => "synthetic fixture"}
    }

    calls = [
      ReqLLM.StreamChunk.tool_call("grep", %{"pattern" => "one"}, %{id: "tc_1", index: 0}),
      ReqLLM.StreamChunk.tool_call("grep", %{"pattern" => "two"}, %{id: "tc_2", index: 1})
    ]

    encoded_calls = [
      %{"type" => "tool_use", "id" => "tc_1", "name" => "grep", "input" => %{"pattern" => "one"}},
      %{"type" => "tool_use", "id" => "tc_2", "name" => "grep", "input" => %{"pattern" => "two"}}
    ]

    for {chunks, expected_content, tool_ids} <- [
          {[ReqLLM.StreamChunk.text("only text")], "only text", []},
          {
            [
              ReqLLM.StreamChunk.text("before", %{cache_control: %{type: "ephemeral"}}),
              ReqLLM.StreamChunk.thinking("stream-only thinking preview", %{stream_only?: true}),
              ReqLLM.StreamChunk.thinking("signed reasoning", %{signature: "opaque-signature"}),
              ReqLLM.StreamChunk.text("after")
            ] ++ calls,
            [
              %{
                "type" => "text",
                "text" => "before",
                "cache_control" => %{"type" => "ephemeral"}
              },
              %{
                "type" => "thinking",
                "thinking" => "signed reasoning",
                "signature" => "opaque-signature"
              },
              %{"type" => "text", "text" => "after"}
            ] ++ encoded_calls,
            ["tc_1", "tc_2"]
          },
          {
            [
              ReqLLM.StreamChunk.text("before"),
              ReqLLM.StreamChunk.content_part(
                ReqLLM.Message.ContentPart.provider_block(
                  :anthropic,
                  Map.put(opaque, "id", "stream-only-preview")
                ),
                %{stream_only?: true}
              ),
              ReqLLM.StreamChunk.content_part(
                ReqLLM.Message.ContentPart.provider_block(:anthropic, opaque)
              ),
              ReqLLM.StreamChunk.text("after")
            ] ++ calls,
            [
              %{"type" => "text", "text" => "before"},
              opaque,
              %{"type" => "text", "text" => "after"}
            ] ++
              encoded_calls,
            ["tc_1", "tc_2"]
          },
          {calls, encoded_calls, ["tc_1", "tc_2"]}
        ] do
      stream_response = build_stream_response(chunks)
      assert {:ok, result} = ReqLLMAdapter.process_stream(stream_response)

      results =
        Enum.map(tool_ids, fn id ->
          ReqLLM.Context.tool_result_message("grep", id, "result " <> id, %{
            tool_outcome: :complete,
            is_error: false
          })
        end)

      request =
        ReqLLM.Providers.Anthropic.encode_body(%Req.Request{
          options: [
            context:
              ReqLLM.Context.new([ReqLLM.Context.user("fixture"), result.message] ++ results),
            model: "exact-anthropic",
            stream: false
          ]
        })

      encoded =
        request
        |> Req.Steps.encode_body()
        |> Map.fetch!(:body)
        |> IO.iodata_to_binary()
        |> JSON.decode!()

      assert Enum.at(encoded["messages"], 1) == %{
               "role" => "assistant",
               "content" => expected_content
             }

      if tool_ids != [] do
        assert List.last(encoded["messages"]) == %{
                 "role" => "user",
                 "content" =>
                   Enum.map(tool_ids, fn id ->
                     %{"type" => "tool_result", "tool_use_id" => id, "content" => "result " <> id}
                   end)
               }
      end
    end
  end

  test "rejects cancelled, missing, malformed, and incomplete completion reasons" do
    for finish_reason <- [:incomplete, :cancelled, :length, :unknown, nil] do
      stream_response =
        build_stream_response(
          [
            ReqLLM.StreamChunk.text("partial response"),
            ReqLLM.StreamChunk.meta(%{finish_reason: finish_reason})
          ],
          %{},
          %{finish_reason: finish_reason}
        )

      assert {:error, {:incomplete_response, ^finish_reason}, "partial response"} =
               ReqLLMAdapter.process_stream(stream_response)
    end
  end

  test "a truncated response is not a usable summary" do
    client = fn _model, _messages, _opts ->
      {:ok,
       build_stream_response([ReqLLM.StreamChunk.text("## Goal\nShip")], %{}, %{
         finish_reason: :length
       })}
    end

    summarize =
      ReqLLMAdapter.summary_client(client, selection(), %AgentConfig{}, fn -> {:ok, []} end)

    assert {:error, :summary_truncated} =
             summarize.([ReqLLM.Context.user("Summarize")], max_tokens: 16)
  end

  test "a server compaction response without a compaction item is rejected" do
    client = fn _model, _messages, _opts ->
      {:ok, build_stream_response([ReqLLM.StreamChunk.text("no compaction here")])}
    end

    selection = ModelSelectionFixture.selection(request_provider: :openai_codex)

    compact =
      ReqLLMAdapter.server_compaction_client(
        client,
        selection,
        %AgentConfig{},
        fn -> {:ok, []} end,
        [],
        fn -> [] end
      )

    assert {:error, {:server_compaction, {:compaction_items, 0}}} =
             compact.([ReqLLM.Context.user("hello")])
  end

  test "compaction preserves JSON-looking text instead of returning an empty summary" do
    json = ~s({ "summary": "keep these facts" })

    client = fn _model, _messages, _opts ->
      {:ok,
       build_stream_response([
         ReqLLM.StreamChunk.thinking("Summarize the facts"),
         ReqLLM.StreamChunk.text(json),
         ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
       ])}
    end

    summary =
      ReqLLMAdapter.summary_client(client, selection(), %AgentConfig{}, fn ->
        {:ok, [auth_mode: :api_key, api_key: "fixture-anthropic-key"]}
      end)

    assert {:ok, ^json, _usage} = summary.([], max_tokens: 100)
  end

  test "returns only consumed raw text and stops the accumulator when a callback raises" do
    parent = self()

    stream_response =
      build_stream_response([
        ReqLLM.StreamChunk.text("a"),
        ReqLLM.StreamChunk.text("b"),
        ReqLLM.StreamChunk.thinking("thinking"),
        ReqLLM.StreamChunk.content_part(ReqLLM.Message.ContentPart.text("provider text")),
        ReqLLM.StreamChunk.text("preview", %{stream_only?: true}),
        ReqLLM.StreamChunk.text("c"),
        ReqLLM.StreamChunk.text("unread"),
        ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
      ])

    {:links, links_before} = Process.info(self(), :links)

    assert {:error, %RuntimeError{message: "callback failed"}, "abc"} =
             ReqLLMAdapter.process_stream(stream_response,
               on_text: fn text ->
                 send(parent, {:callback, {:text, text}})

                 if text == "c" do
                   {:links, links_during} = Process.info(self(), :links)
                   send(parent, {:new_links, links_during -- links_before})
                   raise "callback failed"
                 end
               end,
               on_thinking: fn text -> send(parent, {:callback, {:thinking, text}}) end
             )

    for expected <- [text: "a", text: "b", thinking: "thinking", text: "preview", text: "c"] do
      assert_received {:callback, actual}
      assert actual == expected
    end

    refute_received {:callback, _event}

    assert_received {:new_links, [accumulator]}
    ref = Process.monitor(accumulator)
    assert_receive {:DOWN, ^ref, :process, ^accumulator, _reason}
  end

  test "summary client uses the resolved request model and exact route" do
    parent = self()

    client = fn model, messages, opts ->
      send(parent, {:summary_request, model, messages, opts})
      {:ok, build_stream_response([ReqLLM.StreamChunk.text("compacted")])}
    end

    selection = ModelSelectionFixture.selection()

    summary_client =
      ReqLLMAdapter.summary_client(client, selection, %AgentConfig{}, fn ->
        {:ok, [auth_mode: :api_key, api_key: "fixture-openai-key"]}
      end)

    assert {:ok, "compacted", _usage} =
             summary_client.([:message], max_tokens: 500)

    assert_received {:summary_request, %LLMDB.Model{} = model, [:message], opts}
    assert model == selection.request_model
    assert opts[:max_tokens] == 500
    refute Keyword.has_key?(opts, :base_url)
    assert opts[:auth_mode] == :api_key
    assert opts[:api_key] == "fixture-openai-key"
  end

  test "assistant_tool_call keeps ReqLLM message compatibility" do
    tool_call = ReqLLMAdapter.assistant_tool_call("tc_1", "grep", %{"pattern" => "needle"})

    assert ReqLLM.ToolCall.to_map(tool_call) == %{
             id: "tc_1",
             name: "grep",
             arguments: %{"pattern" => "needle"}
           }
  end

  describe "idle stream timeout" do
    defp advance_stream_clock(consumer, clock, now) do
      :atomics.put(clock, 1, now)
      ack = make_ref()
      send(consumer, {:advance_stream_clock, self(), now, ack})
      assert_receive {^ack, :stream_clock_advanced, next}
      next
    end

    test "a stream that produces nothing within idle_timeout_ms times out and cancels once" do
      test_pid = self()
      clock = :atomics.new(1, [])
      cancel_count = :counters.new(1, [:atomics])

      consumer =
        Task.async(fn ->
          owner = self()

          blocking_stream =
            Stream.resource(
              fn -> :blocking end,
              fn :blocking ->
                send(test_pid, {:stream_blocked, self()})

                receive do
                  :cancel_stream -> {:halt, :blocking}
                end
              end,
              fn _state -> :ok end
            )

          {:ok, handle} = MetadataHandle.start_link(fn -> %{usage: %{}, finish_reason: :stop} end)

          stream_response = %ReqLLM.StreamResponse{
            stream: blocking_stream,
            metadata_handle: handle,
            cancel: fn ->
              :counters.add(cancel_count, 1, 1)
              send(owner, :cancel_stream)
              send(test_pid, :stream_cancelled)
              :ok
            end,
            model: ModelSelectionFixture.selection().request_model,
            context: ReqLLM.Context.new()
          }

          ReqLLMAdapter.process_stream(stream_response,
            idle_timeout_ms: 1_000,
            idle_clock: {test_pid, clock}
          )
        end)

      consumer_pid = consumer.pid
      assert_receive {^clock, :stream_clock_ready, watchdog_pid}
      assert_receive {:stream_blocked, ^consumer_pid}

      assert advance_stream_clock(watchdog_pid, clock, 999) == 1
      assert advance_stream_clock(watchdog_pid, clock, 1_000) == :expired

      assert {:error, {:stream_idle_timeout, 1_000}, ""} = Task.await(consumer)
      assert_receive :stream_cancelled
      assert :counters.get(cancel_count, 1) == 1
    end

    test "a stream that stalls after partial output preserves partial text and cancels" do
      test_pid = self()
      clock = :atomics.new(1, [])

      consumer =
        Task.async(fn ->
          owner = self()

          blocking_stream =
            Stream.resource(
              fn -> :emit end,
              fn
                :emit ->
                  {[ReqLLM.StreamChunk.text("Partial ")], :block}

                :block ->
                  send(test_pid, {:stream_blocked, self()})

                  receive do
                    :cancel_stream -> {:halt, :block}
                  end
              end,
              fn _state -> :ok end
            )

          {:ok, handle} = MetadataHandle.start_link(fn -> %{usage: %{}, finish_reason: :stop} end)

          stream_response = %ReqLLM.StreamResponse{
            stream: blocking_stream,
            metadata_handle: handle,
            cancel: fn ->
              send(owner, :cancel_stream)
              send(test_pid, :stream_cancelled)
              :ok
            end,
            model: ModelSelectionFixture.selection().request_model,
            context: ReqLLM.Context.new()
          }

          ReqLLMAdapter.process_stream(stream_response,
            idle_timeout_ms: 1_000,
            idle_clock: {test_pid, clock}
          )
        end)

      consumer_pid = consumer.pid
      assert_receive {^clock, :stream_clock_ready, watchdog_pid}
      assert_receive {:stream_blocked, ^consumer_pid}

      assert advance_stream_clock(watchdog_pid, clock, 1_000) == :expired

      assert {:error, {:stream_idle_timeout, 1_000}, "Partial "} = Task.await(consumer)
      assert_receive :stream_cancelled
    end

    test "slow-but-live chunks reset the idle window even when total elapsed time exceeds idle_timeout_ms" do
      test_pid = self()
      clock = :atomics.new(1, [])

      gated_stream =
        Stream.resource(
          fn -> 0 end,
          fn step ->
            send(test_pid, {:awaiting_step, step, self()})

            receive do
              {:emit_step, ^step, chunk} -> {[chunk], step + 1}
              {:finish_step, ^step} -> {:halt, :done}
            end
          end,
          fn _state -> :ok end
        )

      stream_response = build_stream_response(gated_stream)

      consumer =
        Task.async(fn ->
          ReqLLMAdapter.process_stream(stream_response,
            idle_timeout_ms: 1_000,
            idle_clock: {test_pid, clock}
          )
        end)

      consumer_pid = consumer.pid
      assert_receive {^clock, :stream_clock_ready, watchdog_pid}

      assert_receive {:awaiting_step, 0, ^consumer_pid}
      assert advance_stream_clock(watchdog_pid, clock, 800) == 200
      send(consumer_pid, {:emit_step, 0, ReqLLM.StreamChunk.thinking("thinking")})

      # Wait for the enumerator's next pull so we advance after the chunk reset the deadline.
      assert_receive {:awaiting_step, 1, ^consumer_pid}
      assert advance_stream_clock(watchdog_pid, clock, 1_600) == 200
      send(consumer_pid, {:emit_step, 1, ReqLLM.StreamChunk.meta(%{stream_only?: true})})

      assert_receive {:awaiting_step, 2, ^consumer_pid}
      assert advance_stream_clock(watchdog_pid, clock, 2_400) == 200
      send(consumer_pid, {:emit_step, 2, ReqLLM.StreamChunk.text("Slow but alive.")})

      assert_receive {:awaiting_step, 3, ^consumer_pid}
      # Ensure total elapsed time exceeds idle_timeout_ms (2800 > 1000) before finishing.
      assert advance_stream_clock(watchdog_pid, clock, 2_800) == 600
      send(consumer_pid, {:finish_step, 3})

      assert {:ok, result} = Task.await(consumer)

      assert [
               %ReqLLM.Message.ContentPart{type: :thinking, text: "thinking"},
               %ReqLLM.Message.ContentPart{type: :text, text: "Slow but alive."}
             ] =
               result.message.content
    end

    test "enumerates in the caller process so streams delivering events to caller mailbox succeed with watchdog enabled" do
      test_pid = self()
      clock = :atomics.new(1, [])

      consumer =
        Task.async(fn ->
          subscriber = self()

          mailbox_stream =
            Stream.resource(
              fn -> :ready end,
              fn :ready ->
                send(test_pid, {:waiting_in_mailbox, self(), subscriber})

                receive do
                  {:bridge_chunk, ^subscriber, chunk} -> {[chunk], :ready}
                  {:bridge_done, ^subscriber} -> {:halt, :done}
                end
              end,
              fn _state -> :ok end
            )

          stream_response = build_stream_response(mailbox_stream)

          # Pre-deliver one chunk to the caller's mailbox before process_stream starts, matching eager route bursts.
          send(subscriber, {:bridge_chunk, subscriber, ReqLLM.StreamChunk.text("Hello ")})

          ReqLLMAdapter.process_stream(stream_response,
            idle_timeout_ms: 1_000,
            idle_clock: {test_pid, clock}
          )
        end)

      consumer_pid = consumer.pid
      assert_receive {^clock, :stream_clock_ready, watchdog_pid}
      assert_receive {:waiting_in_mailbox, ^consumer_pid, ^consumer_pid}
      assert_receive {:waiting_in_mailbox, ^consumer_pid, ^consumer_pid}

      assert advance_stream_clock(watchdog_pid, clock, 900) == 100
      send(consumer_pid, {:bridge_chunk, consumer_pid, ReqLLM.StreamChunk.text("world.")})

      assert_receive {:waiting_in_mailbox, ^consumer_pid, ^consumer_pid}
      send(consumer_pid, {:bridge_done, consumer_pid})

      assert {:ok, result} = Task.await(consumer)

      assert [%ReqLLM.Message.ContentPart{type: :text, text: "Hello world."}] =
               result.message.content
    end

    test "Anthropic keepalive pings (keepalive?: true) do not extend the idle window" do
      test_pid = self()
      clock = :atomics.new(1, [])

      consumer =
        Task.async(fn ->
          owner = self()

          ping_stream =
            Stream.resource(
              fn -> 0 end,
              fn
                2 ->
                  send(test_pid, {:ping_stream_blocked, self()})

                  receive do
                    :cancel_stream -> {:halt, :done}
                  end

                step ->
                  send(test_pid, {:ping_sent, step, self()})

                  receive do
                    {:next_ping, ^step} ->
                      {[ReqLLM.StreamChunk.meta(%{keepalive?: true, provider_event: :ping})],
                       step + 1}

                    :cancel_stream ->
                      {:halt, :done}
                  end
              end,
              fn _ -> :ok end
            )

          {:ok, handle} = MetadataHandle.start_link(fn -> %{usage: %{}, finish_reason: :stop} end)

          stream_response = %ReqLLM.StreamResponse{
            stream: ping_stream,
            metadata_handle: handle,
            cancel: fn ->
              send(owner, :cancel_stream)
              :ok
            end,
            model: ModelSelectionFixture.selection().request_model,
            context: ReqLLM.Context.new()
          }

          ReqLLMAdapter.process_stream(stream_response,
            idle_timeout_ms: 1_000,
            idle_clock: {test_pid, clock}
          )
        end)

      consumer_pid = consumer.pid
      assert_receive {^clock, :stream_clock_ready, watchdog_pid}

      assert_receive {:ping_sent, 0, ^consumer_pid}
      assert advance_stream_clock(watchdog_pid, clock, 400) == 600
      send(consumer_pid, {:next_ping, 0})

      assert_receive {:ping_sent, 1, ^consumer_pid}
      assert advance_stream_clock(watchdog_pid, clock, 800) == 200
      send(consumer_pid, {:next_ping, 1})

      assert_receive {:ping_stream_blocked, ^consumer_pid}

      # If the pings at t=400 and t=800 had extended the deadline, remaining would be 600/800; it must expire at t=1000.
      assert advance_stream_clock(watchdog_pid, clock, 1_000) == :expired

      assert {:error, {:stream_idle_timeout, 1_000}, ""} = Task.await(consumer)
    end
  end

  defp selection do
    ModelSelectionFixture.selection(
      request_provider: :anthropic,
      model_provider: "anthropic",
      model_id: "claude",
      display_name: "Claude",
      origin: {:catalog, "anthropic", "claude"},
      credential: %ApiKey{provider: "anthropic", source: :env},
      reasoning: %{effort: "high", options: ["off", "high"]},
      limits: %{
        context: 100_000,
        input: 90_000,
        output: 4_096,
        request_output: 4_096
      }
    )
  end
end
