defmodule MingaAgent.Session.PrefixClarificationTest do
  use MingaAgent.Test.PrefixSessionCase, async: true

  alias Minga.Test.Call
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.Session
  alias MingaAgent.SessionStore

  @moduletag :share_null_journal
  @moduletag :share_artifact_runtime

  # All responses reach the model. The Unicode answer also exercises the shared save path.
  for {response, outcome, persist?} <- [
        {{:choice, 1}, %{"status" => "answered", "answer" => "Keep existing output"}, false},
        {{:text, "Keep café output"}, %{"status" => "answered", "answer" => "Keep café output"},
         true},
        {:cancel, %{"status" => "cancelled"}, false}
      ] do
    test "a capable driver resolves one exact clarification with #{inspect(response)}", context do
      prompt = "Which behavior should I preserve?"
      choices = ["Keep output format", "Keep existing output"]

      session =
        start_session(context,
          questions?: true,
          tool_calls: [{"ask_user", %{"prompt" => prompt, "choices" => choices}, "clarify-1"}],
          session_opts: [persist?: unquote(persist?), start_job_owner?: false]
        )

      assert :ok = Session.send_prompt(session, "Clarify the behavior")
      assert_receive {:transport_request, 1, _, options}
      assert Enum.any?(options[:tools], &(&1.name == "ask_user"))

      assert_receive {:agent_event, ^session, {:question_requested, target, question}}
      assert %{prompt: ^prompt, choices: ^choices} = question
      assert {^target, ^question} = Session.pending_question(session)
      refute_receive {:transport_request, 2, _, _}, 0
      assert :ok = Session.unsubscribe(session)
      assert {^target, ^question} = Session.pending_question(session)
      assert :ok = Session.subscribe(session, self(), role: :viewer, questions?: true)

      assert {:error, :not_driver} =
               Session.respond_to_question_as(session, self(), target, :cancel)

      assert :ok = Session.claim_driver(session, self())
      assert :ok = Session.subscribe(session, self(), questions?: true)

      assert {:error, :invalid_answer} =
               Session.respond_to_question_as(session, self(), target, {:choice, 12})

      assert :ok =
               Session.respond_to_question_as(
                 session,
                 self(),
                 target,
                 unquote(Macro.escape(response))
               )

      assert {:error, :question_not_found} =
               Session.respond_to_question_as(session, self(), target, :cancel)

      assert_receive {:transport_request, 2, messages, _}
      assert [%{tool_call_id: "clarify-1"} = result] = Enum.filter(messages, &(&1.role == :tool))

      assert JSON.decode!(Enum.map_join(result.content, "", & &1.text)) ==
               unquote(Macro.escape(outcome))

      if unquote(persist?) do
        await_done(session, "ask_user")
        assert saved_tool_result(context, session, "clarify-1").content == result.content
      else
        assert_receive {:agent_event, ^session,
                        {:tool_ended, %MingaAgent.Event.ToolEnd{name: "ask_user"}}}

        await_live_turn(session)
      end

      assert Session.list_tool_trust(session) == %{}
    end
  end

  test "the model receives the broken rule instead of an opaque invalid_question error",
       context do
    arguments = %{
      "questions" => [
        %{
          "header" => "Output",
          "prompt" => "Which output?",
          "options" => [
            %{"label" => "A", "recommended" => true},
            %{"label" => "B", "recommended" => true}
          ]
        }
      ]
    }

    session =
      start_live_session(context,
        questions?: true,
        tool_calls: [{"ask_user", arguments, "invalid-question"}]
      )

    assert :ok = Session.send_prompt(session, "Clarify")
    assert_receive {:transport_request, 2, messages, _}

    assert [%{tool_call_id: "invalid-question"} = result] =
             Enum.filter(messages, &(&1.role == :tool))

    assert Enum.map_join(result.content, "", & &1.text) =~ "at most one recommended option"
    refute_receive {:agent_event, ^session, {:question_requested, _, _}}, 0
    assert Session.pending_question(session) == nil
  end

  for {response, event, outcome} <- [
        {
          {:answers, [%{choices: [0], text: ""}, nil]},
          :question_answered,
          %{
            "status" => "answered",
            "answers" => [
              %{
                "header" => "Output",
                "status" => "answered",
                "choices" => ["Keep"],
                "text" => ""
              },
              %{"header" => "Format", "status" => "not_answered"}
            ]
          }
        },
        {:cancel, :question_cancelled, %{"status" => "declined"}}
      ] do
    test "a structured question #{event} delivers its result before queued composer messages",
         context do
      arguments = %{
        "questions" => [
          %{
            "header" => "Output",
            "prompt" => "Which output?",
            "options" => [
              %{"label" => "Replace"},
              %{"label" => "Keep", "description" => "Preserve the output.", "recommended" => true}
            ]
          },
          %{
            "header" => "Format",
            "prompt" => "Which format?",
            "options" => [%{"label" => "JSON"}, %{"label" => "Text"}]
          }
        ]
      }

      session =
        start_session(context,
          questions?: true,
          tool_calls: [{"ask_user", arguments, "structured-question"}],
          session_opts: [start_job_owner?: false]
        )

      assert :ok = Session.send_prompt(session, "Clarify first")
      assert_receive {:transport_request, 1, _, _}
      assert_receive {:agent_event, ^session, {:question_requested, target, _}}

      assert {:queued, :steering} = Session.send_prompt(session, "First queued message")

      record = Session.session_id(session)
      assert {:ok, queue_target} = Session.queue_target(session, record)
      second = "Second queued message"
      draft = %DraftSnapshot{text: second, cursor: {0, 0}, attachments: [], paste_blocks: []}
      opts = [artifact_runtime: context.runtime]
      assert {:ok, 1} = SessionStore.save_presentation(record, 0, draft, context.store_dir, opts)
      token = "question-queue-token-001"

      assert {:ok, {2, ^token, :steering, 2}} =
               Session.submit_queued_draft(
                 session,
                 queue_target,
                 :steering,
                 {1, token, [], second},
                 second
               )

      assert Session.get_queued_messages(session) == {["First queued message", second], []}
      refute_receive {:transport_request, 2, _, _}, 0

      assert {:error, :invalid_answer} =
               Session.respond_to_question_as(session, self(), target, {:answers, [nil]})

      assert {^target, _} = Session.pending_question(session)
      refute_receive {:transport_request, 2, _, _}, 0

      assert :ok =
               Session.respond_to_question_as(
                 session,
                 self(),
                 target,
                 unquote(Macro.escape(response))
               )

      assert_receive {:agent_event, ^session, {unquote(event), ^target}}
      assert_receive {:transport_request, 2, messages, _}

      assert [
               %{role: :tool, tool_call_id: "structured-question"} = result,
               %{role: :user} = steering
             ] =
               Enum.take(messages, -2)

      assert JSON.decode!(Enum.map_join(result.content, "", & &1.text)) ==
               unquote(Macro.escape(outcome))

      assert Enum.map_join(steering.content, "", & &1.text) ==
               "First queued message\n\nSecond queued message"

      assert Session.get_queued_messages(session) == {[], []}
      await_done(session, "ask_user")
      assert saved_tool_result(context, session, "structured-question").content == result.content
    end
  end

  test "only pending inputs admitted during this exact question receive the question queue note",
       context do
    session =
      start_session(context,
        questions?: true,
        hold_transport: 1,
        tool_calls: [
          {"ask_user", %{"prompt" => "Which output?", "choices" => ["A", "B"]}, "question"}
        ],
        session_opts: [start_job_owner?: false]
      )

    assert :ok = Session.send_prompt(session, "Clarify")
    assert_receive {:transport_held, 1, transport}
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "Before")
    record = Session.session_id(session)
    send(transport, :release_transport)
    assert_receive {:agent_event, ^session, {:question_requested, target, _}}

    assert {:ok, %{pending: [%{preview: "Before"}]} = contents} =
             Session.queue_contents(session, record)

    refute Map.has_key?(contents, :queued_during_question)

    assert {:queued, :steering} = Session.send_prompt(session, "During")

    assert {:ok,
            %{
              queued_during_question: ^target,
              pending: [%{preview: "During"}, %{preview: "Before"}]
            }} =
             Session.queue_contents(session, record)

    assert :ok = Session.respond_to_question_as(session, self(), target, {:choice, 0})
    assert {:ok, contents} = Session.queue_contents(session, record)
    refute Map.has_key?(contents, :queued_during_question)
  end

  for initially_capable? <- [true, false] do
    test "retained native history does not change its tool schema when driver capability was #{initially_capable?}",
         context do
      initial = unquote(initially_capable?)
      session = start_live_session(context, questions?: initial, tool_call?: false)

      assert :ok = Session.send_prompt(session, "Before capability change")
      assert_receive {:transport_request, 1, _, before}
      assert Enum.any?(before[:tools], &(&1.name == "ask_user")) == initial
      await_live_turn(session)

      assert :ok = Session.unsubscribe(session)
      assert :ok = Session.subscribe(session, self(), questions?: not initial)

      assert :ok = Session.send_prompt(session, "After capability change")
      assert_receive {:transport_request, 2, _, current}
      assert Enum.any?(current[:tools], &(&1.name == "ask_user")) == initial
      await_live_turn(session)
    end
  end

  for answer_queued_first? <- [true, false] do
    test "a dead clarification worker cannot answer or open the next question, answer queued first: #{answer_queued_first?}",
         context do
      session =
        start_live_session(context,
          questions?: true,
          tool_calls: [
            {"ask_user", %{"prompt" => "Which output?"}, "first-question"},
            {"ask_user", %{"prompt" => "Which format?"}, "second-question"}
          ]
        )

      assert :ok = Session.send_prompt(session, "Clarify both settings")
      assert_receive {:agent_event, ^session, {:question_requested, target, _}}
      assert target.tool_call_id == "first-question"

      %{turn_execution: execution} = Call.state(session)
      %{reply_to: {worker, _}} = Session.TurnExecution.pending_question(execution)

      if unquote(answer_queued_first?) do
        assert :ok = :sys.suspend(session)
        reply = make_ref()

        try do
          send(
            session,
            {:"$gen_call", {self(), reply}, {:respond_to_question_as, self(), target, :cancel}}
          )

          stop_question_worker(worker)
        after
          :sys.resume(session)
        end

        assert_receive {^reply, {:error, :question_not_found}}
      else
        stop_question_worker(worker)
      end

      assert_receive {:agent_event, ^session, {:question_interrupted, ^target}}
      assert_receive {:agent_event, ^session, {:error, _message}}
      assert Session.pending_question(session) == nil

      assert {:error, :question_not_found} =
               Session.respond_to_question_as(session, self(), target, :cancel)

      refute_receive {:agent_event, ^session, {:question_cancelled, ^target}}, 0
      refute_receive {:agent_event, ^session, {:question_requested, _, _}}, 0
      refute_receive {:transport_request, 2, _, _}, 0
    end
  end

  test "aborting a waiting clarification retires its exact target without answering", context do
    session =
      start_live_session(context,
        questions?: true,
        tool_calls: [{"ask_user", %{"prompt" => "Which output?"}, "interrupted-question"}]
      )

    assert :ok = Session.send_prompt(session, "Clarify first")
    assert_receive {:agent_event, ^session, {:question_requested, target, _}}
    assert :ok = Session.abort(session)
    assert_receive {:agent_event, ^session, {:question_interrupted, ^target}}
    assert Session.pending_question(session) == nil

    assert {:error, :question_not_found} =
             Session.respond_to_question_as(session, self(), target, {:text, "Too late"})

    refute_receive {:transport_request, 2, _, _}, 0
  end

  for recovery <- [:continue, :new_message, :reload_checkpoint] do
    test "a failed subagent and pending question preserve history on #{recovery}", context do
      assert_recovery(context, unquote(recovery))
    end
  end

  defp assert_recovery(context, recovery) do
    calls = :atomics.new(1, [])
    owner = self()

    client = fn model, messages, options ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
        count = :atomics.add_get(calls, 1, 1)
        send(owner, {:recovery_request, count, messages})

        chunks = recovery_chunks(count)
        stream_response(model, chunks)
      end
    end

    # Stopping a child that does not exist fails before any child or model route can start.
    session =
      start_session(context,
        questions?: true,
        provider_opts: [llm_client: client],
        session_opts: [session_manager: nil, start_job_owner?: false]
      )

    assert :ok = Session.send_prompt(session, "Clarify first")
    await_idle(session)
    record = Session.session_id(session)
    previous = load_continuation(context, record)

    assert :ok = Session.send_prompt(session, "Clarify next")

    assert_receive {:agent_event, ^session,
                    {:tool_ended, %MingaAgent.Event.ToolEnd{name: "task_stop", is_error: true}}}

    assert_receive {:agent_event, ^session, {:question_requested, _, _}}
    checkpointed = load_continuation(context, record)
    assert checkpointed.tool_checkpoint

    [%{status: {:completed, failure}}, %{tool_call_id: "pending-question"}] =
      checkpointed.tool_checkpoint.calls

    assert failure.metadata.is_error
    assert Enum.map_join(failure.content, "", & &1.text) =~ "Child agent not found: missing-child"

    session =
      if recovery == :reload_checkpoint do
        # A failed reconciliation on the old code left this last valid checkpoint on disk.
        assert :ok = stop_supervised!({:session, context.suffix})

        restored =
          start_session(context,
            questions?: true,
            provider_opts: [llm_client: client],
            session_opts: [start_job_owner?: false]
          )

        assert :ok = Session.load_session(restored, record)
        assert Session.source_project_root(restored) == context.project
        restored
      else
        assert :ok = Session.stop_turn(session, Session.editor_snapshot(session).stop_target)

        refute_receive {:agent_event, ^session,
                        {:error, "Effect reconciliation save failed: " <> _}},
                       0

        session
      end

    saved = load_continuation(context, record)
    assert saved.tool_checkpoint == nil
    assert saved.active_request == nil
    assert saved.durable_revision == saved.revision
    assert Enum.take(saved.messages, length(previous.messages)) == previous.messages

    assert Enum.take(saved.messages, length(checkpointed.tool_checkpoint.messages)) ==
             checkpointed.tool_checkpoint.messages

    assert Enum.at(saved.messages, -2) == failure
    result = List.last(saved.messages)
    assert result.tool_call_id == "pending-question"
    assert Enum.map_join(result.content, "", & &1.text) =~ "Clarification interrupted"

    case recovery do
      :continue ->
        assert :ok =
                 Session.continue_stopped(
                   session,
                   Session.editor_snapshot(session).continue_target
                 )

      _ ->
        assert :ok = Session.send_prompt(session, "Use the existing output")
    end

    assert_receive {:recovery_request, 3, messages}

    expected =
      Enum.map(saved.messages, &MingaAgent.Providers.Native.ReqLLMAdapter.request_message/1)

    assert Enum.take(messages, length(expected)) == expected
    await_idle(session)
    completed = load_continuation(context, record)
    assert Enum.take(completed.messages, length(saved.messages)) == saved.messages
    assert %{role: :assistant, content: [%{text: "finished"}]} = List.last(completed.messages)
  end

  test "reopening a waiting clarification makes the interruption explicit without asking again",
       context do
    session =
      start_session(context,
        questions?: true,
        tool_calls: [{"ask_user", %{"prompt" => "Which output?"}, "restart-question"}],
        session_opts: [start_job_owner?: false]
      )

    record = Session.session_id(session)
    assert :ok = Session.send_prompt(session, "Clarify before restart")
    assert_receive {:transport_request, 1, _, _}
    assert_receive {:agent_event, ^session, {:question_requested, target, _}}
    assert :ok = stop_supervised!({:session, context.suffix})

    restored =
      start_session(context,
        questions?: true,
        tool_call?: false,
        session_opts: [start_job_owner?: false]
      )

    assert :ok = Session.load_session(restored, record)
    assert Session.source_project_root(restored) == context.project
    assert Session.pending_question(restored) == nil

    assert {:error, :question_not_found} =
             Session.respond_to_question_as(restored, self(), target, {:text, "Too late"})

    assert %ReqLLM.Message{role: :tool} =
             result =
             saved_tool_result(context, restored, "restart-question")

    assert Enum.map_join(result.content, "", & &1.text) =~ "Clarification interrupted"
    refute_receive {:transport_request, _, _, _}, 0
  end

  test "AgentEnd while ask_user is active does not retire the pending question", context do
    session =
      start_live_session(context,
        questions?: true,
        tool_calls: [{"ask_user", %{"prompt" => "Which output?"}, "active-question"}]
      )

    assert :ok = Session.send_prompt(session, "Clarify the behavior")
    assert_receive {:transport_request, 1, _, _}
    assert_receive {:agent_event, ^session, {:question_requested, target, question}}

    send(session, {:agent_provider_event, target.request_id, %MingaAgent.Event.AgentEnd{}})

    assert {^target, ^question} = Session.pending_question(session)
    assert Session.editor_snapshot(session).status == :tool_executing
    assert Session.TurnExecution.phase(Call.state(session).turn_execution) == :question_waiting

    assert :ok = Session.respond_to_question_as(session, self(), target, {:text, "Keep output"})
    assert_receive {:transport_request, 2, _, _}

    assert_receive {:agent_event, ^session,
                    {:tool_ended, %MingaAgent.Event.ToolEnd{name: "ask_user"}}}

    await_live_turn(session)
  end

  defp load_continuation(context, record) do
    assert {:ok, saved} =
             MingaAgent.SessionStore.load(record, context.store_dir,
               artifact_runtime: context.runtime
             )

    saved.continuation
  end

  defp stop_question_worker(worker) do
    monitor = Process.monitor(worker)
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
  end

  defp recovery_chunks(2) do
    response_chunks(true, 2,
      tool_calls: [
        {"task_stop", %{"id" => "missing-child"}, "failed-child"},
        {"ask_user", %{"prompt" => "Which output?"}, "pending-question"}
      ]
    )
  end

  defp recovery_chunks(count), do: response_chunks(false, count, [])
end
