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

  defp await_finished(session) do
    assert_receive {:agent_event, ^session, {:resumable_boundary, _boundary}}

    if Session.editor_snapshot(session).status != :idle, do: await_finished(session)
  end
end
