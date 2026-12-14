defmodule MingaAgent.Session.SendNowNativeTest do
  use MingaAgent.Test.PrefixSessionCase, async: true

  alias MingaAgent.Session
  alias MingaAgent.SessionStore

  test "send_queued_input_now interrupts an active Native turn, keeps Stopped before the new turn, and preserves queued siblings",
       context do
    session = start_session(context, tool_call?: false, hold_transport: [1, 2])
    id = Session.session_id(session)

    assert :ok = Session.send_prompt(session, "First request")
    assert_receive {:transport_request, 1, _messages, _opts}
    assert_receive {:transport_held, 1, _transport_pid}

    assert {:queued, :steering} = Session.send_prompt(session, "Steer sibling")
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "Send immediately")
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "After immediate")

    assert :ok = Session.send_queued_input_now(session, id, {2, 1})
    assert_receive {:transport_request, 2, second_messages, _opts}
    assert_receive {:transport_held, 2, transport_2}

    assert_receive {:agent_event, ^session, {:continue_target_changed, {^id, _stopped_req}}}
    assert_receive {:agent_event, ^session, {:continue_target_changed, nil}}
    assert_receive {:agent_event, ^session, {:status_changed, :thinking}}
    assert %{continue_target: nil, status: :thinking} = Session.editor_snapshot(session)

    # The interrupted request stays stopped before the new user turn in the transcript.
    assert [
             {:system, _, :info},
             {:user, "First request"},
             {:system, "Stopped", :info},
             {:user, "Send immediately"} | _rest
           ] = Session.messages(session)

    assert Enum.any?(second_messages, fn msg ->
             msg.role == :user and
               Enum.any?(msg.content, &(Map.get(&1, :text) == "Send immediately"))
           end)

    send(transport_2, :release_transport)

    # Request 2 finishes and immediately triggers request 3 for the remaining queued siblings.
    assert_receive {:agent_event, ^session, {:resumable_boundary, _boundary}}
    assert_receive {:transport_request, 3, third_messages, _opts}

    assert Enum.any?(third_messages, fn msg ->
             msg.role == :user and
               Enum.any?(msg.content, &(Map.get(&1, :text) =~ "Steer sibling")) and
               Enum.any?(msg.content, &(Map.get(&1, :text) =~ "After immediate"))
           end)

    await_idle(session)
    assert Session.get_queued_messages(session) == {[], []}

    assert {:ok, saved} =
             SessionStore.load(id, context.store_dir, artifact_runtime: context.runtime)

    assert Enum.any?(saved.messages, &match?({:system, "Stopped", :info}, &1))
    assert Enum.any?(saved.messages, &match?({:user, "Send immediately"}, &1))

    assert :ok = Session.send_prompt(session, "Follow-up after send now")
    assert_receive {:transport_request, 4, _messages, _opts}
    await_idle(session)
  end

  test "send_queued_input_now interrupts a Native turn waiting on a question and dispatches immediately",
       context do
    session =
      start_session(context,
        questions?: true,
        each_prompt?: false,
        tool_calls: [{"ask_user", %{"prompt" => "Pick one", "choices" => ["A", "B"]}, "q-1"}]
      )

    id = Session.session_id(session)
    assert :ok = Session.send_prompt(session, "Ask me first")
    assert_receive {:agent_event, ^session, {:question_requested, _target, _question}}
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "Skip question and do this")

    assert :ok = Session.send_queued_input_now(session, id, {1, 1})
    assert_receive {:transport_request, 2, _messages, _opts}
    await_idle(session)

    assert Session.pending_question(session) == nil

    assert [
             {:system, _, :info},
             {:user, "Ask me first"},
             {:tool_call, %{name: "ask_user", status: :cancelled}},
             {:system, "Stopped", :info},
             {:user, "Skip question and do this"},
             {:assistant, "finished"},
             {:usage, _}
           ] = Session.messages(session)
  end
end
