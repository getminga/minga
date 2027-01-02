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

    assert :ok = Session.request_usage_summary(session, self())
    assert_receive {:agent_event, ^session, {:usage_summary, async_summary}}
    assert async_summary.session_id == summary.session_id
  end

  defp await_finished(session) do
    assert_receive {:agent_event, ^session, {:resumable_boundary, _boundary}}

    if Session.editor_snapshot(session).status != :idle, do: await_finished(session)
  end
end
