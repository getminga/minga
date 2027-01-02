defmodule MingaAgent.Session.ContextUsageAndSummaryTest do
  use MingaAgent.Test.PrefixSessionCase, async: true

  alias MingaAgent.{Session, TurnUsage}

  test "context_usage/2 and context_usage_report include pre-send breakdown and draft tokens",
       context do
    session = start_session(context)

    assert :ok = Session.send_prompt(session, "Say hi")
    assert_receive {:transport_request, 1, _messages, _options}
    await_finished(session)

    report =
      Session.context_usage(session,
        draft: %{
          text: String.duplicate("draft ", 40),
          image_count: 1,
          attachment_chars: 200
        }
      )

    assert report.instructions_tokens > 0
    assert is_integer(report.tool_schemas_tokens)
    assert report.history_tokens > 0
    assert report.draft_tokens > 60
    assert report.total_estimated_tokens >= report.draft_tokens + report.instructions_tokens
    assert report.reserve_tokens > 0

    if is_integer(report.context_window) do
      assert is_integer(report.headroom_tokens)
      assert is_integer(report.pressure_percent)
    end
  end

  test "usage_summary/2 and request_usage_summary/3 preserve unknown provenance and secret-free routing",
       context do
    session = start_session(context)

    summary = Session.usage_summary(session)
    assert summary.session_id != ""
    assert summary.turn_count == 0
    assert summary.tool_call_count == 0
    assert summary.tool_error_count == 0
    assert %TurnUsage{tokens_provenance: :unknown, cost_provenance: :unknown} = summary.usage
    assert summary.model_routing.route_label != ""
    assert summary.model_routing.credential_profile != ""
    assert summary.model_routing.capabilities_label != ""
    refute summary.model_routing.credential_profile =~ "sk-"
    assert summary.context.prefix_available?
    assert summary.context.instructions_tokens > 0
    assert is_integer(summary.context.tool_schemas_tokens)

    assert :ok = Session.request_usage_summary(session, self())
    assert_receive {:agent_event, ^session, {:usage_summary, async_summary}}
    assert async_summary.session_id == summary.session_id
  end

  test "headroom and pressure use the same effective pre-send count when trusted tokens exceed local estimate",
       context do
    high_usage_client = fn model, _messages, _options ->
      stream = [
        ReqLLM.StreamChunk.text("ok"),
        ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
      ]

      {:ok, handle} =
        ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
          %{
            finish_reason: :stop,
            usage: %{
              input_tokens: 190_000,
              output_tokens: 1_000,
              usage_reported: %{input: true, output: true}
            }
          }
        end)

      {:ok,
       %ReqLLM.StreamResponse{
         stream: stream,
         metadata_handle: handle,
         cancel: fn -> :ok end,
         model: model,
         context: %ReqLLM.Context{messages: []}
       }}
    end

    session = start_session(context, provider_opts: [llm_client: high_usage_client])

    assert :ok = Session.send_prompt(session, "Say hi")
    await_finished(session)

    report =
      Session.context_usage(session,
        draft: %{text_chars: 400, image_count: 0, attachment_chars: 0}
      )

    if is_integer(report.context_window) do
      expected_effective = max(report.tokens + report.draft_tokens, report.total_estimated_tokens)

      assert report.pressure_percent ==
               min(div(expected_effective * 100, report.context_window), 100)

      assert report.headroom_tokens ==
               max(report.context_window - expected_effective - report.reserve_tokens, 0)

      assert report.pressure_high?
      assert report.headroom_tokens == 0
    end
  end

  test "stopping during a follow-up provider call preserves completed tool-round usage once",
       context do
    install_write_tool(context)
    test_pid = self()
    call_count = :counters.new(1, [:atomics])

    client = fn model, messages, options ->
      n = :counters.get(call_count, 1)
      :counters.add(call_count, 1, 1)

      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
        if n == 0 do
          stream = [
            ReqLLM.StreamChunk.tool_call("prefix_write", %{"path" => "note.txt"}, %{
              id: "tc_1",
              index: 0
            }),
            ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
          ]

          {:ok, handle} =
            ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
              %{
                finish_reason: :stop,
                usage: %{
                  input_tokens: 5,
                  output_tokens: 2,
                  provider_cost: %{cost: 0.001, byok: false, upstream_cost: nil},
                  usage_reported: %{input: true, output: true}
                }
              }
            end)

          {:ok,
           %ReqLLM.StreamResponse{
             stream: stream,
             metadata_handle: handle,
             cancel: fn -> :ok end,
             model: model,
             context: %ReqLLM.Context{messages: []}
           }}
        else
          send(test_pid, :round_two_started)

          receive do
            :never -> {:error, :unreachable}
          end
        end
      end
    end

    session = start_session(context, provider_opts: [llm_client: client])

    assert :ok = Session.send_prompt(session, "Write then stop")
    assert_receive :round_two_started, 5_000

    provider = Session.get_provider(session)

    request_id =
      :sys.get_state(provider).execution
      |> MingaAgent.Providers.Native.ExecutionState.request()
      |> Map.fetch!(:request_id)

    assert :ok = Session.abort(session)

    summary = Session.usage_summary(session)

    assert %TurnUsage{
             input: 5,
             output: 2,
             cost: 0.001,
             tokens_provenance: :reported,
             cost_provenance: :reported
           } = summary.usage

    assert {:ok, %{session_cost: 0.001}} = Minga.Test.Call.call(provider, :get_budget)

    # Re-delivering aborted usage for the same request ID must not double-count.
    assert MapSet.member?(:sys.get_state(session).settled_usage_request_ids, request_id)
    send(session, {:agent_aborted_usage, request_id, summary.usage})
    assert Session.usage_summary(session).usage == summary.usage
  end

  test "provider events carrying legacy 5-field SDK TurnUsage structs normalize cleanly",
       context do
    test_pid = self()

    client = fn _model, _messages, _options ->
      send(test_pid, :provider_called)

      receive do
        :never -> {:error, :unreachable}
      end
    end

    session = start_session(context, provider_opts: [llm_client: client])

    legacy_usage = %{
      __struct__: TurnUsage,
      input: 10,
      output: 5,
      cache_read: 2,
      cache_write: 0,
      cost: 0.01
    }

    assert :ok = Session.send_prompt(session, "Legacy SDK event")
    assert_receive :provider_called, 5_000

    provider = Session.get_provider(session)

    request_id =
      :sys.get_state(provider).execution
      |> MingaAgent.Providers.Native.ExecutionState.request()
      |> Map.fetch!(:request_id)

    send(
      session,
      {:agent_provider_event, request_id,
       %MingaAgent.Event.AgentEnd{usage: legacy_usage, outcome: nil}}
    )

    # Wait for the session to process the provider event.
    _ = Session.editor_snapshot(session)

    assert %TurnUsage{
             input: 10,
             output: 5,
             cache_read: 2,
             cache_write: 0,
             cost: 0.01,
             tokens_provenance: :reported,
             cost_provenance: :reported,
             cache_read_reported?: true,
             cache_write_reported?: false
           } = Session.usage_summary(session).usage

    # A second legacy event with a new request ID aggregates cleanly without KeyError.
    send(session, {:agent_aborted_usage, "legacy-req-2", legacy_usage})

    assert %TurnUsage{
             input: 20,
             output: 10,
             cache_read: 4,
             cache_write: 0,
             cost: cost,
             tokens_provenance: :reported,
             cost_provenance: :reported,
             cache_read_reported?: true,
             cache_write_reported?: false
           } = Session.usage_summary(session).usage

    assert_in_delta cost, 0.02, 0.0001
  end

  test "omitted usage records incomplete provenance without emitting a reply usage badge",
       context do
    omitted_usage_client = fn model, _messages, _options ->
      stream = [
        ReqLLM.StreamChunk.text("ok"),
        ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
      ]

      {:ok, handle} =
        ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
          %{finish_reason: :stop, usage: nil}
        end)

      {:ok,
       %ReqLLM.StreamResponse{
         stream: stream,
         metadata_handle: handle,
         cancel: fn -> :ok end,
         model: model,
         context: %ReqLLM.Context{messages: []}
       }}
    end

    session = start_session(context, provider_opts: [llm_client: omitted_usage_client])
    assert :ok = Session.send_prompt(session, "Say ok without usage")
    await_finished(session)

    summary = Session.usage_summary(session)
    assert summary.usage.missing_usage? == true
    assert summary.usage.tokens_provenance == :unknown

    messages = Session.messages(session)
    refute Enum.any?(messages, &match?({:usage, _}, &1))
  end

  test "reported zero usage still emits a reply usage badge", context do
    zero_usage_client = fn model, _messages, _options ->
      stream = [
        ReqLLM.StreamChunk.text("ok"),
        ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
      ]

      {:ok, handle} =
        ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
          %{
            finish_reason: :stop,
            usage: %{
              input_tokens: 0,
              output_tokens: 0,
              usage_reported: %{input: true, output: true}
            }
          }
        end)

      {:ok,
       %ReqLLM.StreamResponse{
         stream: stream,
         metadata_handle: handle,
         cancel: fn -> :ok end,
         model: model,
         context: %ReqLLM.Context{messages: []}
       }}
    end

    session = start_session(context, provider_opts: [llm_client: zero_usage_client])
    assert :ok = Session.send_prompt(session, "Say ok with reported zero")
    await_finished(session)

    messages = Session.messages(session)

    assert Enum.any?(
             messages,
             &match?(
               {:usage, %TurnUsage{input: 0, output: 0, tokens_provenance: :reported}},
               &1
             )
           )
  end

  defp await_finished(session) do
    assert_receive {:agent_event, ^session, {:resumable_boundary, _boundary}}

    if Session.editor_snapshot(session).status != :idle, do: await_finished(session)
  end
end
