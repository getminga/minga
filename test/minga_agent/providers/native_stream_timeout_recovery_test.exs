defmodule MingaAgent.Providers.NativeStreamTimeoutRecoveryTest do
  use Minga.Test.SessionCase, async: true

  alias MingaAgent.Test.NativeProviderFixture

  import MingaAgent.Test.NativeProviderFixture,
    except: [build_stream_response: 1, build_stream_response: 2, build_stream_response: 3]

  alias Minga.RenderModel.UI.AgentChat.SendErrorRecovery
  alias Minga.Test.SessionContinuationProvider
  alias MingaAgent.Event
  alias MingaAgent.Providers.Native
  alias MingaAgent.Session
  alias MingaAgent.Session.Outcome
  alias MingaAgent.Test.ModelSelectionFixture
  alias ReqLLM.Context
  alias ReqLLM.StreamChunk

  @moduletag :heavy
  @moduletag share_session_artifacts: true

  setup do
    %{tmp_dir: Minga.Test.TempDir.create!()}
  end

  defp timeout_stream_error do
    %ReqLLM.Error.API.Stream{
      reason: "Stream failed: :timeout",
      cause: :timeout
    }
  end

  defp tool_call_chunk(id, name, args) do
    StreamChunk.tool_call(name, args, %{id: id, index: 0})
  end

  defp read_check_tool(counter) do
    ReqLLM.Tool.new!(
      name: "read_check",
      description: "Reads a fixture marker once",
      parameter_schema: [],
      callback: fn _args ->
        :counters.add(counter, 1, 1)
        {:ok, "marker=ok"}
      end
    )
  end

  defp await_request do
    assert_receive {:continuation_request, request}
    request
  end

  defp emit_event(session, request_id, event) do
    send(session, {:agent_provider_event, request_id, event})
  end

  defp start_timeout_session do
    selection = ModelSelectionFixture.selection(model_provider: "test")

    session =
      start_test_session(
        provider: SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        model_selection: selection
      )

    Minga.Test.Call.replace_state(session, &%{&1 | model_selection: selection})
    Session.subscribe(session)
    session
  end

  defp admit_checkpoint(session, request, tool_call_id, name) do
    :ok = admit_stub_dispatch!(session, request.request_id)
    emit_event(session, request.request_id, %Event.AgentStart{})

    args = %{}
    calls = [%{tool_call_id: tool_call_id, name: name, arguments: args}]

    assistant =
      Context.assistant("",
        tool_calls: [ReqLLM.ToolCall.new(tool_call_id, name, JSON.encode!(args))]
      )

    messages = Enum.concat(request.messages, [assistant])

    assert {:ok, checkpoint_id} =
             GenServer.call(
               session,
               {:checkpoint_tool_group, request.request_id, messages, calls}
             )

    {checkpoint_id, messages}
  end

  defp checkpoint_completed_tool(session, request, tool_call_id, name, result_text) do
    {checkpoint_id, messages} = admit_checkpoint(session, request, tool_call_id, name)

    assert {:ok, _store} =
             GenServer.call(
               session,
               {:admit_tool_effect, request.request_id, checkpoint_id, tool_call_id, name, %{}}
             )

    emit_event(session, request.request_id, %Event.ToolStart{
      tool_call_id: tool_call_id,
      name: name,
      invocation_key: {request.request_id, checkpoint_id, tool_call_id},
      args: %{},
      execution: :waiting
    })

    result_msg =
      Context.tool_result_message(name, tool_call_id, result_text, %{
        is_error: false,
        tool_outcome: :complete
      })

    assert :ok =
             GenServer.call(
               session,
               {:complete_tool_effect, request.request_id, checkpoint_id, tool_call_id,
                result_msg, nil, nil}
             )

    emit_event(session, request.request_id, %Event.ToolEnd{
      tool_call_id: tool_call_id,
      name: name,
      outcome: :complete,
      result: result_text,
      is_error: false
    })

    {checkpoint_id, Enum.concat(messages, [result_msg])}
  end

  defp checkpoint_admitted_tool(session, request, tool_call_id, name) do
    {checkpoint_id, _messages} = admit_checkpoint(session, request, tool_call_id, name)

    assert {:ok, _store} =
             GenServer.call(
               session,
               {:admit_tool_effect, request.request_id, checkpoint_id, tool_call_id, name, %{}}
             )

    checkpoint_id
  end

  defp checkpoint_pending_tool(session, request, tool_call_id, name) do
    {checkpoint_id, _messages} = admit_checkpoint(session, request, tool_call_id, name)
    checkpoint_id
  end

  defp count_user_messages(session) do
    session
    |> Session.messages()
    |> Enum.count(&(match?({:user, _}, &1) or match?({:user, _, _}, &1)))
  end

  defp message_for_id(session, message_id) do
    session
    |> Session.messages_with_ids()
    |> Enum.find_value(fn {id, msg} -> if id == message_id, do: msg end)
  end

  describe "Native stream timeout round recovery" do
    test "retries after stream opens and times out before the first answer delta", %{
      tmp_dir: dir
    } do
      calls = :counters.new(1, [:atomics])
      test_pid = self()

      client = fn model, messages, opts ->
        attempt = :counters.get(calls, 1) + 1
        :counters.add(calls, 1, 1)
        send(test_pid, {:llm_call, attempt, model, messages, opts})

        if attempt == 1 do
          timeout = ReqLLM.Error.API.Timeout.exception(kind: :stream_idle, timeout: 30_000)

          NativeProviderFixture.build_stream_response(
            Stream.map([:open], fn _ -> raise timeout end)
          )
        else
          NativeProviderFixture.build_stream_response([StreamChunk.text("Recovered answer.")])
        end
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          llm_client: client,
          max_retries: 2,
          retry_base_delay_ms: 1
        )

      assert :ok = send_prompt(pid, "Hello")
      events = collect_run_events()

      assert :counters.get(calls, 1) == 2
      assert_receive {:llm_call, 1, model1, messages1, _opts1}
      assert_receive {:llm_call, 2, model2, messages2, _opts2}
      assert model1 == model2
      assert messages1 == messages2

      assert [
               %Event.RetryScheduled{attempt: 1, reason: "Response stream timed out"}
             ] = Enum.filter(events, &match?(%Event.RetryScheduled{}, &1))

      refute Enum.any?(events, &match?(%Event.Error{}, &1))
      assert for(%Event.TextDelta{delta: delta} <- events, do: delta) == ["Recovered answer."]
      assert %Event.AgentEnd{outcome: %Outcome{} = outcome} = hd(Enum.reverse(events))

      assert ReqLLM.Context.assistant("Recovered answer.").content ==
               hd(Enum.reverse(outcome.messages)).content
    end

    test "retries only the post-tool model round without rerunning completed tools or duplicating the user turn",
         %{tmp_dir: dir} do
      llm_calls = :counters.new(1, [:atomics])
      tool_calls = :counters.new(1, [:atomics])
      test_pid = self()

      client = fn model, messages, _opts ->
        call_num = :counters.get(llm_calls, 1) + 1
        :counters.add(llm_calls, 1, 1)
        send(test_pid, {:llm_round, call_num, model, messages})

        case call_num do
          1 ->
            NativeProviderFixture.build_stream_response(
              [tool_call_chunk("tc_1", "read_check", %{})],
              %{total_cost: 0.001},
              %{finish_reason: :tool_calls}
            )

          2 ->
            NativeProviderFixture.build_stream_response(
              Stream.map([:open], fn _ -> raise timeout_stream_error() end)
            )

          3 ->
            NativeProviderFixture.build_stream_response([
              StreamChunk.text("Finished after tool.")
            ])
        end
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          retain_artifacts?: true,
          llm_client: client,
          tools: [read_check_tool(tool_calls)],
          max_retries: 2,
          retry_base_delay_ms: 1
        )

      assert :ok = send_prompt(pid, "Check marker")
      events = collect_run_events()

      assert :counters.get(tool_calls, 1) == 1
      assert :counters.get(llm_calls, 1) == 3

      assert_receive {:llm_round, 1, model1, round1_messages}
      assert_receive {:llm_round, 2, model2, round2_attempt1}
      assert_receive {:llm_round, 3, model3, round2_attempt2}

      assert model1 == model2
      assert model2 == model3
      assert round2_attempt1 == round2_attempt2
      assert Enum.count(round2_attempt2, &(&1.role == :user)) == 1
      assert Enum.count(round2_attempt2, &(&1.role == :tool)) == 1
      assert length(round2_attempt2) > length(round1_messages)

      assert [%Event.RetryScheduled{attempt: 1, reason: "Response stream timed out"}] =
               Enum.filter(events, &match?(%Event.RetryScheduled{}, &1))

      refute Enum.any?(events, &match?(%Event.Error{}, &1))
      assert Enum.any?(events, &match?(%Event.TextDelta{delta: "Finished after tool."}, &1))
    end

    test "Stop during retry backoff prevents any subsequent attempt", %{tmp_dir: dir} do
      calls = :counters.new(1, [:atomics])

      client = fn _model, _messages, _opts ->
        :counters.add(calls, 1, 1)

        NativeProviderFixture.build_stream_response(
          Stream.map([:open], fn _ -> raise timeout_stream_error() end)
        )
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          llm_client: client,
          max_retries: 3,
          retry_base_delay_ms: 5_000
        )

      assert :ok = send_prompt(pid, "Hello")
      request = Process.get({MingaAgent.Test.NativeProviderFixture, pid, :active_request})

      assert_receive {:agent_provider_event, %Event.RetryScheduled{attempt: 1}}
      assert :ok = Native.abort(pid, request.request_id)
      assert :counters.get(calls, 1) == 1
      refute_receive {:agent_provider_event, %Event.RetryScheduled{attempt: 2}}, 100
      assert :counters.get(calls, 1) == 1
    end

    test "does not auto-retry after visible partial output even when shorter than 10 chars", %{
      tmp_dir: dir
    } do
      calls = :counters.new(1, [:atomics])

      client = fn _model, _messages, _opts ->
        :counters.add(calls, 1, 1)

        NativeProviderFixture.build_stream_response(
          Stream.resource(
            fn -> :emit end,
            fn
              :emit -> {[StreamChunk.text("Hi")], :fail}
              :fail -> raise ReqLLM.Error.API.Timeout, kind: :receive, timeout: 30_000
            end,
            fn _ -> :ok end
          )
        )
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          llm_client: client,
          max_retries: 3,
          retry_base_delay_ms: 1
        )

      assert :ok = send_prompt(pid, "Say hi")
      events = collect_run_events()

      assert :counters.get(calls, 1) == 1
      refute Enum.any?(events, &match?(%Event.RetryScheduled{}, &1))
      assert Enum.any?(events, &match?(%Event.TextDelta{delta: "Hi"}, &1))

      refute Enum.any?(
               events,
               &match?(%Event.TextDelta{delta: "\n\n⚠️ Stream interrupted" <> _}, &1)
             )

      assert %Event.Error{kind: :timeout, recovery: :continue, message: msg} =
               Enum.find(events, &match?(%Event.Error{}, &1))

      assert msg =~ "timed out"
      refute msg =~ "network connection"
    end

    test "exhausted stream timeout retries emit :timeout error instead of network-down copy", %{
      tmp_dir: dir
    } do
      calls = :counters.new(1, [:atomics])

      client = fn _model, _messages, _opts ->
        :counters.add(calls, 1, 1)

        NativeProviderFixture.build_stream_response(
          Stream.map([:open], fn _ -> raise timeout_stream_error() end)
        )
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          llm_client: client,
          max_retries: 2,
          retry_base_delay_ms: 1
        )

      assert :ok = send_prompt(pid, "Hello")
      events = collect_run_events()

      assert :counters.get(calls, 1) == 3

      assert [
               %Event.RetryScheduled{attempt: 1},
               %Event.RetryScheduled{attempt: 2}
             ] = Enum.filter(events, &match?(%Event.RetryScheduled{}, &1))

      assert %Event.Error{kind: :timeout, recovery: nil, message: msg} =
               Enum.find(events, &match?(%Event.Error{}, &1))

      assert msg =~ "timed out"
      refute msg =~ "network connection"
    end

    test "auth errors and hard usage limits wrapped in stream errors are never auto-retried", %{
      tmp_dir: dir
    } do
      auth_error = %ReqLLM.Error.API.Stream{
        reason: "Stream failed: 401 unauthorized timeout",
        cause: %{status: 401}
      }

      usage_limit = %ReqLLM.Error.API.Stream{
        reason: "Stream failed: timeout",
        cause: %{status: 429, provider_code: "usage_limit_reached"}
      }

      auth_text_error = %ReqLLM.Error.API.Stream{
        reason: "Stream failed: 401 unauthorized timeout",
        cause: nil
      }

      for error <- [auth_error, auth_text_error, usage_limit] do
        calls = :counters.new(1, [:atomics])

        client = fn _model, _messages, _opts ->
          :counters.add(calls, 1, 1)

          NativeProviderFixture.build_stream_response(
            Stream.map([:open], fn _ -> raise error end)
          )
        end

        {:ok, pid} =
          start_provider(
            tmp_dir: dir,
            llm_client: client,
            max_retries: 3,
            retry_base_delay_ms: 1
          )

        assert :ok = send_prompt(pid, "Hello")
        events = collect_run_events()

        assert :counters.get(calls, 1) == 1
        refute Enum.any?(events, &match?(%Event.RetryScheduled{}, &1))
        assert Enum.any?(events, &match?(%Event.Error{}, &1))
      end
    end

    test "an idle stream timeout is not auto-retried and reports :timeout with :continue when partial text arrived",
         %{tmp_dir: dir} do
      test_pid = self()
      calls = :counters.new(1, [:atomics])
      clock = :atomics.new(1, [])

      client = fn _model, _messages, _opts ->
        :counters.add(calls, 1, 1)

        owner = self()

        stream =
          Stream.resource(
            fn -> :emit end,
            fn
              :emit ->
                {[StreamChunk.text("Partial text")], :block}

              :block ->
                send(test_pid, {:stream_blocked, self()})

                receive do
                  :cancel_stream -> {:halt, :block}
                end
            end,
            fn _ -> :ok end
          )

        {:ok, response} = NativeProviderFixture.build_stream_response(stream)

        {:ok,
         %{
           response
           | cancel: fn ->
               send(owner, :cancel_stream)
               :ok
             end
         }}
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          llm_client: client,
          max_retries: 3,
          retry_base_delay_ms: 1,
          stream_idle_timeout_ms: 1_000,
          stream_idle_clock: {test_pid, clock}
        )

      assert :ok = send_prompt(pid, "Hello")
      assert_receive {^clock, :stream_clock_ready, turn}
      assert_receive {:stream_blocked, _pump}

      :atomics.put(clock, 1, 1_000)
      ack = make_ref()
      send(turn, {:advance_stream_clock, self(), 1_000, ack})
      assert_receive {^ack, :stream_clock_advanced, :expired}

      events = collect_run_events()
      assert :counters.get(calls, 1) == 1
      refute Enum.any?(events, &match?(%Event.RetryScheduled{}, &1))

      assert %Event.Error{kind: :timeout, recovery: :continue, message: msg} =
               Enum.find(events, &match?(%Event.Error{}, &1))

      assert msg =~ "stalled"
    end

    test "a stream that sends only Anthropic keepalive pings expires on the host idle timeout without retrying",
         %{tmp_dir: dir} do
      test_pid = self()
      calls = :counters.new(1, [:atomics])
      clock = :atomics.new(1, [])

      client = fn _model, _messages, _opts ->
        :counters.add(calls, 1, 1)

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
                send(test_pid, {:ping_ready, step, self()})

                receive do
                  {:emit_ping, ^step} ->
                    {[StreamChunk.meta(%{keepalive?: true, provider_event: :ping})], step + 1}

                  :cancel_stream ->
                    {:halt, :done}
                end
            end,
            fn _ -> :ok end
          )

        {:ok, response} = NativeProviderFixture.build_stream_response(ping_stream)

        {:ok,
         %{
           response
           | cancel: fn ->
               send(owner, :cancel_stream)
               :ok
             end
         }}
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          llm_client: client,
          max_retries: 3,
          retry_base_delay_ms: 1,
          stream_idle_timeout_ms: 1_000,
          stream_idle_clock: {test_pid, clock}
        )

      assert :ok = send_prompt(pid, "Hello pings")
      assert_receive {^clock, :stream_clock_ready, turn}

      assert_receive {:ping_ready, 0, worker}
      assert advance_native_clock(turn, clock, 400) == 600
      send(worker, {:emit_ping, 0})

      assert_receive {:ping_ready, 1, ^worker}
      assert advance_native_clock(turn, clock, 800) == 200
      send(worker, {:emit_ping, 1})

      assert_receive {:ping_stream_blocked, ^worker}
      assert advance_native_clock(turn, clock, 1_000) == :expired

      events = collect_run_events()
      assert :counters.get(calls, 1) == 1
      refute Enum.any?(events, &match?(%Event.RetryScheduled{}, &1))

      assert %Event.Error{kind: :timeout, message: msg} =
               Enum.find(events, &match?(%Event.Error{}, &1))

      assert msg == "The model stream stalled without progress for 1s."
    end

    test "real ReqLLM hosted transport honors stream_idle_timeout budget without premature retry on stalled SSE",
         %{tmp_dir: dir} do
      test_pid = self()

      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)
      on_exit(fn -> :gen_tcp.close(listener) end)

      accepts = :counters.new(1, [:atomics])

      server_task =
        Task.async(fn ->
          {:ok, socket} = :gen_tcp.accept(listener)
          :counters.add(accepts, 1, 1)
          {:ok, _req} = :gen_tcp.recv(socket, 0, 5_000)

          :ok =
            :gen_tcp.send(
              socket,
              "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\n\r\n"
            )

          send(test_pid, :sse_headers_sent)

          receive do
            :close_sse -> :gen_tcp.close(socket)
          end
        end)

      on_exit(fn ->
        if Process.alive?(server_task.pid), do: send(server_task.pid, :close_sse)
      end)

      selection =
        ModelSelectionFixture.selection(
          request_provider: :openai,
          model_provider: "openai",
          model_id: "gpt-6.1-sol",
          base_url: "http://127.0.0.1:#{port}/v1"
        )

      client = fn model, messages, opts ->
        send(test_pid, {:hosted_opts, opts})
        ReqLLM.stream_text(model, messages, Keyword.put(opts, :api_key, "sk-test"))
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          model_selection: selection,
          llm_client: client,
          max_retries: 3,
          retry_base_delay_ms: 1,
          stream_idle_timeout_ms: 150
        )

      assert :ok = send_prompt(pid, "Stalled SSE")
      assert_receive {:hosted_opts, opts}
      assert opts[:stream_idle_timeout] == :infinity
      assert opts[:receive_timeout] == 5_150
      assert_receive :sse_headers_sent

      events = collect_run_events()
      send(server_task.pid, :close_sse)
      Task.await(server_task)

      assert :counters.get(accepts, 1) == 1
      refute Enum.any?(events, &match?(%Event.RetryScheduled{}, &1))

      assert %Event.Error{kind: :timeout, message: msg} =
               Enum.find(events, &match?(%Event.Error{}, &1))

      assert msg == "The model stream stalled without progress for 150ms."
    end

    test "an Apple Intelligence idle stream timeout reports :timeout with stalled duration and Retry recovery instead of generic provider error",
         %{tmp_dir: dir} do
      test_pid = self()
      calls = :counters.new(1, [:atomics])
      clock = :atomics.new(1, [])

      apple_counter = fn _texts, candidates, _tools, _reserve ->
        {:ok, %{counts: Enum.map(candidates, fn _ -> 200 end), context: 4_096}}
      end

      client = fn _model, _messages, _opts ->
        attempt = :counters.get(calls, 1)
        :counters.add(calls, 1, 1)

        if attempt == 0 do
          owner = self()

          stream =
            Stream.resource(
              fn -> :block end,
              fn :block ->
                send(test_pid, {:apple_stream_blocked, self()})

                receive do
                  :cancel_stream -> {:halt, :block}
                end
              end,
              fn _ -> :ok end
            )

          {:ok, response} = NativeProviderFixture.build_stream_response(stream)

          {:ok,
           %{
             response
             | cancel: fn ->
                 send(owner, :cancel_stream)
                 :ok
               end
           }}
        else
          NativeProviderFixture.build_stream_response([StreamChunk.text("Apple recovered.")])
        end
      end

      credential_opts = [credentials_reader: fn _path -> {:ok, %{}} end, env: %{}]

      resolver_opts =
        ModelSelectionFixture.resolver_opts()
        |> Keyword.delete(:credential_snapshot)
        |> Keyword.put(:apple_availability_fn, fn -> {:ok, 4_096} end)

      session =
        start_test_session(
          provider: Native,
          model_name: "apple:system",
          credentials_snapshot_fn: fn -> MingaAgent.Credentials.snapshot(credential_opts) end,
          provider_opts: [
            model: "apple:system",
            model_resolver_opts: resolver_opts,
            credential_opts: credential_opts,
            apple_counter: apple_counter,
            project_root: dir,
            tools: [],
            mcp_enabled?: false,
            llm_client: client,
            stream_idle_timeout_ms: 1_000,
            stream_idle_clock: {test_pid, clock}
          ]
        )

      assert :ok = Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "Hello Apple")
      assert_receive {^clock, :stream_clock_ready, turn}
      assert_receive {:apple_stream_blocked, _worker}

      assert advance_native_clock(turn, clock, 1_000) == :expired

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{
                         kind: :retry,
                         action_label: "Retry",
                         offer: offer,
                         message_id: msg_id
                       }}}

      assert :counters.get(calls, 1) == 1
      assert {:system, error_text, :error} = message_for_id(session, msg_id)
      assert error_text =~ "stalled without progress for 1s"
      assert error_text =~ "apple/system"
      refute error_text =~ "Apple Intelligence could not complete this request"

      assert :ok = Session.retry_send_error(session, offer, msg_id)
      assert_receive {^clock, :stream_clock_ready, _retry_turn}
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}
      assert {:assistant, "Apple recovered."} in Session.messages(session)
    end

    test "long-running tool and slow-but-live model stream events are not falsely flagged as stalled",
         %{tmp_dir: dir} do
      test_pid = self()
      calls = :counters.new(1, [:atomics])
      clock = :atomics.new(1, [])
      gate = make_ref()

      slow_tool =
        ReqLLM.Tool.new!(
          name: "slow_tool",
          description: "Runs longer than the model idle window",
          parameter_schema: [],
          callback: fn _args ->
            send(test_pid, {:slow_tool_running, self(), gate})

            receive do
              {^gate, :finish} -> {:ok, "slow-tool-done"}
            end
          end
        )

      gated_stream =
        Stream.resource(
          fn -> 0 end,
          fn step ->
            send(test_pid, {:live_http_step, step, self()})

            receive do
              {:emit_http_step, ^step, chunk} -> {[chunk], step + 1}
              {:finish_http_step, ^step} -> {:halt, :done}
            end
          end,
          fn _ -> :ok end
        )

      client = fn _model, _messages, _opts ->
        round = :counters.get(calls, 1)
        :counters.add(calls, 1, 1)

        if round == 0 do
          NativeProviderFixture.build_stream_response([
            tool_call_chunk("tc_slow", "slow_tool", %{})
          ])
        else
          NativeProviderFixture.build_stream_response(gated_stream)
        end
      end

      {:ok, pid} =
        start_provider(
          tmp_dir: dir,
          retain_artifacts?: true,
          tools: [slow_tool],
          llm_client: client,
          stream_idle_timeout_ms: 1_000,
          stream_idle_clock: {test_pid, clock}
        )

      assert :ok = send_prompt(pid, "Run slow tool then stream slowly")
      assert_receive {^clock, :stream_clock_ready, _round0}

      # Advance clock 5x past stream_idle_timeout_ms while the tool is running.
      assert_receive {:slow_tool_running, tool_worker, ^gate}
      :atomics.put(clock, 1, 5_000)
      send(tool_worker, {gate, :finish})

      # Round 1 starts with a fresh deadline at now = 5_000 (deadline = 6_000).
      assert_receive {^clock, :stream_clock_ready, round1}

      assert_receive {:live_http_step, 0, worker}
      assert advance_native_clock(round1, clock, 5_800) == 200
      send(worker, {:emit_http_step, 0, StreamChunk.thinking("working")})

      assert_receive {:live_http_step, 1, ^worker}
      assert advance_native_clock(round1, clock, 6_600) == 200
      send(worker, {:emit_http_step, 1, StreamChunk.meta(%{stream_only?: true})})

      assert_receive {:live_http_step, 2, ^worker}
      assert advance_native_clock(round1, clock, 7_400) == 200
      send(worker, {:emit_http_step, 2, StreamChunk.text("Slow live answer.")})

      assert_receive {:live_http_step, 3, ^worker}
      send(worker, {:finish_http_step, 3})

      events = collect_run_events()
      refute Enum.any?(events, &match?(%Event.Error{}, &1))
      assert Enum.any?(events, &match?(%Event.TextDelta{delta: "Slow live answer."}, &1))
    end

    test "Session reports stalled HTTP model turn with route name and duration, preserves queued follow-up, and recovers via Retry",
         %{tmp_dir: dir} do
      test_pid = self()
      calls = :counters.new(1, [:atomics])
      clock = :atomics.new(1, [])

      client = fn _model, _messages, _opts ->
        attempt = :counters.get(calls, 1)
        :counters.add(calls, 1, 1)

        case attempt do
          0 ->
            NativeProviderFixture.build_stream_response([StreamChunk.text("First reply.")])

          1 ->
            owner = self()

            stream =
              Stream.resource(
                fn -> :block end,
                fn :block ->
                  send(test_pid, {:http_stream_blocked, self()})

                  receive do
                    :cancel_stream -> {:halt, :block}
                  end
                end,
                fn _ -> :ok end
              )

            {:ok, response} = NativeProviderFixture.build_stream_response(stream)

            {:ok,
             %{
               response
               | cancel: fn ->
                   send(owner, :cancel_stream)
                   :ok
                 end
             }}

          2 ->
            NativeProviderFixture.build_stream_response([StreamChunk.text("Recovered reply.")])

          3 ->
            NativeProviderFixture.build_stream_response([StreamChunk.text("Queued reply.")])
        end
      end

      credential_opts = [
        credentials_reader: fn _path -> {:ok, %{}} end,
        env: %{"OPENAI_API_KEY" => "sk-test"}
      ]

      resolver_opts =
        ModelSelectionFixture.resolver_opts(model_id: "gpt-6.1-sol")
        |> Keyword.delete(:credential_snapshot)

      session =
        start_test_session(
          provider: Native,
          model_name: "openai:gpt-6.1-sol",
          credentials_snapshot_fn: fn -> MingaAgent.Credentials.snapshot(credential_opts) end,
          provider_opts: [
            model: "openai:gpt-6.1-sol",
            model_resolver_opts: resolver_opts,
            credential_opts: credential_opts,
            project_root: dir,
            tools: [],
            mcp_enabled?: false,
            llm_client: client,
            stream_idle_timeout_ms: 1_000,
            stream_idle_clock: {test_pid, clock}
          ]
        )

      assert :ok = Session.subscribe(session)

      assert :ok = Session.send_prompt(session, "First turn")
      assert_receive {^clock, :stream_clock_ready, _turn1}
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}

      assert :ok = Session.send_prompt(session, "Second turn that stalls")
      assert_receive {^clock, :stream_clock_ready, turn2}
      assert_receive {:http_stream_blocked, _worker}

      assert {:queued, :follow_up} = Session.queue_follow_up(session, "Queued after stall")
      assert advance_native_clock(turn2, clock, 1_000) == :expired

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{
                         kind: :retry,
                         action_label: "Retry",
                         offer: offer,
                         message_id: msg_id
                       }}}

      assert {:system, error_text, :error} = message_for_id(session, msg_id)
      assert error_text =~ "openai"
      assert error_text =~ "openai/gpt-6.1-sol"
      assert error_text =~ "stalled without progress for 1s"
      assert error_text =~ "timed out"
      assert Session.get_queued_messages(session) == {[], ["Queued after stall"]}

      assert :ok = Session.retry_send_error(session, offer, msg_id)
      assert_receive {^clock, :stream_clock_ready, _turn3}
      assert_receive {^clock, :stream_clock_ready, _turn4}
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}

      assert for({:assistant, body} <- Session.messages(session), do: body) == [
               "First reply.",
               "Recovered reply.",
               "Queued reply."
             ]
    end

    defp advance_native_clock(turn, clock, now) do
      :atomics.put(clock, 1, now)
      ack = make_ref()
      send(turn, {:advance_stream_clock, self(), now, ack})
      assert_receive {^ack, :stream_clock_advanced, next}
      next
    end
  end

  describe "Session timeout recovery offers" do
    test "completed tool checkpoint timeout with no partial answer offers Retry on the error row and resumes without duplicating user prompt or rerunning tools" do
      session = start_timeout_session()
      assert :ok = Session.send_prompt(session, "Run read_check and explain")
      first_request = await_request()

      {_checkpoint_id, expected_messages} =
        checkpoint_completed_tool(session, first_request, "tc_1", "read_check", "marker=ok")

      emit_event(session, first_request.request_id, %Event.Error{
        kind: :timeout,
        message: "Stream failed: :timeout"
      })

      emit_event(session, first_request.request_id, %Event.AgentEnd{usage: nil, outcome: nil})

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{
                         kind: :retry,
                         action_label: "Retry",
                         pending?: false,
                         offer: offer,
                         message_id: message_id
                       }}}

      assert {:system, error_text, :error} = message_for_id(session, message_id)
      assert error_text =~ "timed out"
      assert error_text =~ "completed tool work"
      refute error_text =~ "network connection"
      assert count_user_messages(session) == 1

      assert :ok = Session.retry_send_error(session, offer, message_id)

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{
                         kind: :retry,
                         action_label: "Retrying…",
                         pending?: true,
                         offer: ^offer,
                         message_id: ^message_id
                       }}}

      assert {:error, :retry_pending} = Session.retry_send_error(session, offer, message_id)

      retry_request = await_request()
      assert retry_request.request_id != first_request.request_id
      assert retry_request.messages == expected_messages
      assert count_user_messages(session) == 1

      # Second consecutive timeout before any new tool call stays retryable.
      emit_event(session, retry_request.request_id, %Event.AgentStart{})
      assert_receive {:agent_event, ^session, {:send_error_recovery_changed, nil}}

      emit_event(session, retry_request.request_id, %Event.Error{
        kind: :timeout,
        message: "Stream failed: :timeout"
      })

      emit_event(session, retry_request.request_id, %Event.AgentEnd{usage: nil, outcome: nil})

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{kind: :retry, action_label: "Retry", pending?: false}}}
    end

    test "completed tool checkpoint timeout after partial output preserves partial answer and offers Continue" do
      session = start_timeout_session()
      assert :ok = Session.send_prompt(session, "Run read_check and explain")
      first_request = await_request()

      {_checkpoint_id, _messages} =
        checkpoint_completed_tool(session, first_request, "tc_1", "read_check", "marker=ok")

      emit_event(session, first_request.request_id, %Event.TextDelta{delta: "Half done"})

      emit_event(session, first_request.request_id, %Event.Error{
        kind: :timeout,
        recovery: :continue,
        message: "Stream failed: :timeout"
      })

      emit_event(session, first_request.request_id, %Event.AgentEnd{usage: nil, outcome: nil})

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{
                         kind: :retry,
                         action_label: "Continue",
                         pending?: false,
                         offer: offer,
                         message_id: message_id
                       }}}

      assert {:system, error_text, :error} = message_for_id(session, message_id)
      assert error_text =~ "partial response"
      assert error_text =~ "Continue"
      assert count_user_messages(session) == 1
      assert Enum.any?(Session.messages(session), &match?({:assistant, "Half done"}, &1))

      assert :ok = Session.retry_send_error(session, offer, message_id)

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{
                         kind: :retry,
                         action_label: "Continuing…",
                         pending?: true,
                         offer: ^offer,
                         message_id: ^message_id
                       }}}

      assert {:error, :retry_pending} = Session.retry_send_error(session, offer, message_id)

      continue_request = await_request()
      assert continue_request.request_id != first_request.request_id
      assert count_user_messages(session) == 1
      assert Enum.any?(continue_request.messages, &(&1.role == :tool))
      last_message = hd(Enum.reverse(continue_request.messages))
      assert last_message.role == :user

      assert Enum.any?(last_message.content, fn
               %{text: text} ->
                 text =~ "Half done" and text =~ "continue from where you left off"

               _ ->
                 false
             end)

      assert Enum.count(Session.messages(session), &match?({:assistant, "Half done"}, &1)) == 1
    end

    test "checkpoint with an admitted tool of unknown outcome offers Open Messages and explains why" do
      session = start_timeout_session()
      assert :ok = Session.send_prompt(session, "Run mutating check")
      request = await_request()

      _checkpoint_id = checkpoint_admitted_tool(session, request, "tc_1", "shell")

      emit_event(session, request.request_id, %Event.Error{
        kind: :timeout,
        message: "Stream failed: :timeout"
      })

      emit_event(session, request.request_id, %Event.AgentEnd{usage: nil, outcome: nil})

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{
                         kind: :open_messages,
                         action_label: "Open Messages",
                         offer: offer,
                         message_id: message_id
                       }}}

      assert {:system, error_text, :error} = message_for_id(session, message_id)
      assert error_text =~ "timed out"
      assert error_text =~ "unknown outcome"
      assert {:error, :stale_offer} = Session.retry_send_error(session, offer, message_id)
    end

    test "checkpoint with a pending unfinished tool offers Open Messages and explains why" do
      session = start_timeout_session()
      assert :ok = Session.send_prompt(session, "Run pending check")
      request = await_request()

      _checkpoint_id = checkpoint_pending_tool(session, request, "tc_1", "shell")

      emit_event(session, request.request_id, %Event.Error{
        kind: :timeout,
        message: "Stream failed: :timeout"
      })

      emit_event(session, request.request_id, %Event.AgentEnd{usage: nil, outcome: nil})

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{
                         kind: :open_messages,
                         action_label: "Open Messages",
                         offer: offer,
                         message_id: message_id
                       }}}

      assert {:system, error_text, :error} = message_for_id(session, message_id)
      assert error_text =~ "timed out"
      assert error_text =~ "did not finish"
      assert {:error, :stale_offer} = Session.retry_send_error(session, offer, message_id)
    end

    test "overload cannot replay a turn after a tool effect was admitted" do
      session = start_timeout_session()
      assert :ok = Session.send_prompt(session, "Run mutating check")
      request = await_request()
      _checkpoint_id = checkpoint_admitted_tool(session, request, "tc_1", "shell")

      response = "Our servers are currently overloaded. Please try again later."

      emit_event(
        session,
        request.request_id,
        Native.classified_error_event(response, response, "anthropic")
      )

      emit_event(session, request.request_id, %Event.AgentEnd{})

      assert_receive {:agent_event, ^session, {:status_changed, :error}}

      assert %SendErrorRecovery{kind: :open_messages, offer: offer, message_id: message_id} =
               Session.editor_snapshot(session).send_error_recovery

      assert message_for_id(session, message_id) ==
               {:system, "The model provider is overloaded. Try again shortly.", :error}

      assert {:error, :stale_offer} = Session.retry_send_error(session, offer, message_id)
      refute_received {:continuation_request, _request}
    end

    test "Continue keeps the whole answer across thinking, queued settings, and an MCP warning" do
      session = start_timeout_session()
      assert :ok = Session.send_prompt(session, "Write a note")
      request = await_request()

      emit_event(session, request.request_id, %Event.TextDelta{delta: "First "})
      emit_event(session, request.request_id, %Event.ThinkingDelta{delta: "Private reasoning"})
      emit_event(session, request.request_id, %Event.TextDelta{delta: "half"})
      assert :queued = Session.set_thinking_level(session, "low")
      notice = "Thinking level low at the next model request."
      assert {:system, notice, :info} in Session.messages(session)

      warning = "MCP server docs crashed: :closed"
      send(session, {:agent_provider_lifecycle_event, %Event.Error{message: warning}})
      assert {:system, warning, :error} in Session.messages(session)

      emit_event(session, request.request_id, %Event.Error{
        kind: :timeout,
        recovery: :continue,
        message: "Stream failed: :timeout"
      })

      emit_event(session, request.request_id, %Event.AgentEnd{usage: nil, outcome: nil})

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{
                         kind: :retry,
                         action_label: "Continue",
                         offer: offer,
                         message_id: message_id
                       }}}

      assert :ok = Session.retry_send_error(session, offer, message_id)
      continue_request = await_request()
      assert count_user_messages(session) == 1
      last_message = hd(Enum.reverse(continue_request.messages))

      assert Enum.any?(last_message.content, fn
               %{text: text} ->
                 text =~ "First half" and text =~ "continue from where you left off" and
                   not String.contains?(text, "Private reasoning") and
                   not String.contains?(text, [notice, warning])

               _ ->
                 false
             end)

      assert for({:assistant, text} <- Session.messages(session), do: text) == ["First ", "half"]

      emit_event(session, continue_request.request_id, %Event.AgentStart{})

      emit_event(session, continue_request.request_id, %Event.Error{
        kind: :timeout,
        message: "Stream failed: :timeout"
      })

      emit_event(session, continue_request.request_id, %Event.AgentEnd{usage: nil})

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{
                         action_label: "Retry",
                         offer: retry_offer,
                         message_id: retry_message_id
                       }}}

      assert {:system, retry_error, :error} = message_for_id(session, retry_message_id)
      assert retry_error =~ "timed out"
      refute retry_error =~ "completed tool work"
      assert :ok = Session.retry_send_error(session, retry_offer, retry_message_id)
      assert await_request().messages == continue_request.messages
      assert count_user_messages(session) == 1
    end

    test "uncheckpointed tool activity still refuses Retry and explains why" do
      session = start_timeout_session()
      assert :ok = Session.send_prompt(session, "Run tool")
      request = await_request()

      emit_event(session, request.request_id, %Event.ToolStart{
        tool_call_id: "tc_1",
        name: "shell",
        args: %{"command" => "echo hi"}
      })

      emit_event(session, request.request_id, %Event.Error{
        kind: :timeout,
        message: "Stream failed: :timeout"
      })

      emit_event(session, request.request_id, %Event.AgentEnd{usage: nil, outcome: nil})

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{
                         kind: :open_messages,
                         action_label: "Open Messages",
                         offer: offer,
                         message_id: message_id
                       }}}

      assert {:system, error_text, :error} = message_for_id(session, message_id)
      assert error_text =~ "tool actions may already have run"
      assert {:error, :stale_offer} = Session.retry_send_error(session, offer, message_id)
    end
  end
end
