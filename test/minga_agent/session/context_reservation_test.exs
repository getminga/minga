defmodule MingaAgent.Session.ContextReservationTest do
  @moduledoc "A native session compacts between tool rounds instead of running out of context."

  use MingaAgent.Test.PrefixSessionCase, async: true

  alias Minga.Config.Options
  alias MingaAgent.Compaction
  alias MingaAgent.Session

  @timeout 5_000

  test "a tool round that passes the threshold stops, compacts, and resumes without rerunning the tool",
       context do
    install_write_tool(context)
    session = start_session(context)
    leave_no_room(context, session)

    assert :ok = Session.send_prompt(session, "write the file")
    assert_receive {:transport_request, 1, _messages, _options}, @timeout

    # The second model request is the summary, not the next turn.
    assert_receive {:transport_request, 2, summary_request, _options}, @timeout
    assert [%{role: :system} = system | _] = summary_request
    assert hd(system.content).text =~ "context summarization assistant"

    # The resumed request carries the summary and the completed tool result, then asks to continue.
    assert_receive {:transport_request, 3, resumed, _options}, @timeout
    assert Enum.any?(resumed, &Compaction.entry/1)
    assert Enum.count(resumed, &match?(%{role: :tool, tool_call_id: "prefix-call"}, &1)) == 1
    assert hd(List.last(resumed).content).text =~ "Continue the work from where it stopped"

    await_finished(session)

    # The tool ran once.
    assert File.read!(Path.join(context.project, "effect.txt")) == "written\n"
    refute_received {:transport_request, 4, _messages, _options}
  end

  test "a compaction between tool rounds that fails still resumes once, on the history as it was",
       context do
    install_write_tool(context)
    session = start_session(context, fail_transport: 2)
    leave_no_room(context, session)

    assert :ok = Session.send_prompt(session, "write the file")
    assert_receive {:transport_request, 2, _summary_request, _options}, @timeout
    assert_receive {:transport_request, 3, resumed, _options}, @timeout
    refute Enum.any?(resumed, &Compaction.entry/1)
    assert Enum.count(resumed, &match?(%{role: :tool, tool_call_id: "prefix-call"}, &1)) == 1

    await_finished(session)
    assert File.read!(Path.join(context.project, "effect.txt")) == "written\n"

    assert Enum.any?(Session.messages(session), fn
             {:system, "Compaction failed" <> _, :error} -> true
             _other -> false
           end)
  end

  test "Stop during a compaction between tool rounds stops the task instead of resuming it",
       context do
    install_write_tool(context)
    session = start_session(context, hold_transport: 2)
    leave_no_room(context, session)

    assert :ok = Session.send_prompt(session, "write the file")
    assert_receive {:transport_request, 2, _summary_request, _options}, @timeout
    assert :ok = Session.abort(session)

    assert Enum.any?(Session.messages(session), fn
             {:system, "Compaction was cancelled." <> _, :error} -> true
             _other -> false
           end)

    refute_receive {:transport_request, 3, _messages, _options}, 200
    assert File.read!(Path.join(context.project, "effect.txt")) == "written\n"
  end

  test "a prompt queued behind a turn is sent after the conversation is compacted", context do
    session = start_session(context, tool_call?: false, hold_transport: 1)
    leave_no_room(context, session)

    assert :ok = Session.send_prompt(session, "first task")
    assert_receive {:transport_request, 1, _messages, _options}, @timeout
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "the queued task")
    send_release(session)

    assert_receive {:transport_request, 2, summary_request, _options}, @timeout
    assert hd(hd(summary_request).content).text =~ "context summarization assistant"

    assert_receive {:transport_request, 3, queued, _options}, @timeout
    assert Enum.any?(queued, &Compaction.entry/1)
    assert hd(List.last(queued).content).text == "the queued task"
    await_finished(session)
  end

  # The fixture transport waits in the provider's task for this message.
  defp send_release(session) do
    %{execution: %{task: task}} = :sys.get_state(Session.get_provider(session))
    send(task.pid, :release_transport)
  end

  # Leaves almost no room, so the request after the first tool round passes the threshold.
  defp leave_no_room(context, session) do
    window = :sys.get_state(session).model_selection.policy.limits.context

    assert {:ok, _} =
             Options.set(context.options_name, :agent_compaction_reserve_tokens, window - 50)

    assert {:ok, _} = Options.set(context.options_name, :agent_compaction_keep_recent_tokens, 1)
  end

  # The yielded request and the compaction each save a boundary before the resumed turn finishes.
  defp await_finished(session) do
    assert_receive {:agent_event, ^session, {:resumable_boundary, _boundary}}, @timeout

    if Session.editor_snapshot(session).status != :idle, do: await_finished(session)
  end
end
