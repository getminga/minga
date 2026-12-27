defmodule MingaAgent.Session.PrefixClarificationTest do
  use MingaAgent.Test.PrefixSessionCase, async: true

  alias Minga.Test.Call
  alias MingaAgent.Session
  alias MingaAgent.SessionStore
  alias ReqLLM.StreamChunk

  @moduletag :share_null_journal
  @moduletag :share_artifact_runtime
  @moduletag :share_builtin_tool_registry

  test "only the current driver can answer or cancel the exact question, even after AgentEnd",
       context do
    prompt = "Which behavior should I preserve?"
    choices = ["Keep output format", "Keep existing output"]

    session =
      start_live_session(context,
        questions?: true,
        tool_calls: [
          {"ask_user", %{"prompt" => prompt, "choices" => choices}, "choice"},
          {"ask_user", %{"prompt" => "Which fallback?"}, "fallback"}
        ]
      )

    assert :ok = Session.send_prompt(session, "Clarify the behavior")
    assert_receive {:transport_request, 1, _, options}
    assert Enum.any?(options[:tools], &(&1.name == "ask_user"))

    assert_receive {:agent_event, ^session, {:question_requested, target, question}}
    assert %{prompt: ^prompt, choices: ^choices} = question
    send(session, {:agent_provider_event, target.request_id, %MingaAgent.Event.AgentEnd{}})
    assert {^target, ^question} = Session.pending_question(session)
    assert Session.editor_snapshot(session).status == :tool_executing
    assert Session.TurnExecution.phase(Call.state(session).turn_execution) == :question_waiting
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

    assert :ok = Session.respond_to_question_as(session, self(), target, {:choice, 1})

    assert_receive {:agent_event, ^session,
                    {:question_requested, fallback, %{prompt: "Which fallback?"}}}

    assert {:error, :question_not_found} =
             Session.respond_to_question_as(session, self(), target, :cancel)

    refute_receive {:transport_request, 2, _, _}, 0
    assert :ok = Session.respond_to_question_as(session, self(), fallback, :cancel)

    assert_receive {:transport_request, 2, messages, _}

    assert [%{tool_call_id: "choice"} = answer, %{tool_call_id: "fallback"} = cancellation] =
             Enum.filter(messages, &(&1.role == :tool))

    assert tool_json(answer) == %{"status" => "answered", "answer" => "Keep existing output"}
    assert tool_json(cancellation) == %{"status" => "cancelled"}
    assert_receive {:agent_event, ^session, :turn_completed}
    assert Session.list_tool_trust(session) == %{}
  end

  test "the Unicode clarification sent to the model survives a real save", context do
    session =
      start_session(context,
        questions?: true,
        tool_calls: [{"ask_user", %{"prompt" => "Which output?"}, "unicode"}],
        session_opts: [start_job_owner?: false]
      )

    assert :ok = Session.send_prompt(session, "Clarify the behavior")
    assert_receive {:agent_event, ^session, {:question_requested, target, _}}

    assert :ok =
             Session.respond_to_question_as(session, self(), target, {:text, "Keep café output"})

    assert_receive {:transport_request, 2, messages, _}
    assert [%{tool_call_id: "unicode"} = answer] = Enum.filter(messages, &(&1.role == :tool))
    assert tool_json(answer) == %{"status" => "answered", "answer" => "Keep café output"}
    await_done(session, "ask_user")
    assert saved_tool_result(context, session, "unicode").content == answer.content
  end

  defp tool_json(message), do: JSON.decode!(Enum.map_join(message.content, "", & &1.text))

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

      second = "Second queued message"

      record = Session.session_id(session)
      assert {:ok, queue_target} = Session.queue_target(session, record)
      token = "question-queue-token-001"

      assert {:ok, {2, ^token, :steering, 1}} =
               Session.submit_queued_draft(
                 session,
                 queue_target,
                 :steering,
                 {0, token, [], second},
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

      assert tool_json(result) == unquote(Macro.escape(outcome))

      assert Enum.map_join(steering.content, "", & &1.text) ==
               "First queued message\n\nSecond queued message"

      assert Session.get_queued_messages(session) == {[], []}

      await_done(session, "ask_user")

      assert saved_tool_result(context, session, "structured-question").content ==
               result.content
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
      assert current[:tools] == before[:tools]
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
    # Stop-and-continue and reload keep the durable checks. A fresh prompt after Stop only needs live history.
    persist? = recovery != :new_message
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
        session_opts: [session_manager: nil, start_job_owner?: false, persist?: persist?]
      )

    assert :ok = Session.send_prompt(session, "Clarify first")
    assert_receive {:recovery_request, 1, _}
    await_recovery_turn(session, persist?)
    record = Session.session_id(session)
    previous = read_continuation(context, session, record, persist?).messages

    assert :ok = Session.send_prompt(session, "Clarify next")
    assert_receive {:recovery_request, 2, _}

    assert_receive {:agent_event, ^session,
                    {:tool_ended, %MingaAgent.Event.ToolEnd{name: "task_stop", is_error: true}}}

    assert_receive {:agent_event, ^session, {:question_requested, target, _}}
    checkpointed = read_continuation(context, session, record, persist?)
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
        assert Session.pending_question(restored) == nil

        assert {:error, :question_not_found} =
                 Session.respond_to_question_as(restored, self(), target, {:text, "Too late"})

        refute_receive {:agent_event, ^restored, {:question_requested, _, _}}, 0
        refute_receive {:recovery_request, 3, _}, 0
        refute_receive {:transport_request, _, _, _}, 0
        restored
      else
        assert :ok = Session.stop_turn(session, Session.editor_snapshot(session).stop_target)

        refute_receive {:agent_event, ^session,
                        {:error, "Effect reconciliation save failed: " <> _}},
                       0

        session
      end

    saved = read_continuation(context, session, record, persist?)
    assert saved.tool_checkpoint == nil
    assert saved.active_request == nil
    if persist?, do: assert(saved.durable_revision == saved.revision)
    assert Enum.take(saved.messages, length(previous)) == previous

    assert Enum.take(saved.messages, length(checkpointed.tool_checkpoint.messages)) ==
             checkpointed.tool_checkpoint.messages

    assert [^failure, %ReqLLM.Message{role: :tool, tool_call_id: "pending-question"} = result] =
             Enum.take(saved.messages, -2)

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

    {prefix, tail} = Enum.split(messages, length(expected))
    assert prefix == expected

    instruction =
      if recovery == :continue,
        do:
          "Your previous response was interrupted mid-stream. Please continue from where you left off. Do not repeat what you already said.",
        else: "Use the existing output"

    assert [%{role: :user, content: [%{text: ^instruction}]}] = tail
    await_recovery_turn(session, persist?)

    completed = read_continuation(context, session, record, persist?).messages
    {prefix, tail} = Enum.split(completed, length(saved.messages))
    assert prefix == saved.messages
    assert [%{role: :assistant, content: [%{text: "recovered"}]}] = Enum.take(tail, -1)

    if recovery != :continue do
      assert [
               %{role: :user, content: [%{text: "Use the existing output"}]},
               %{role: :assistant}
             ] = tail
    end
  end

  defp await_recovery_turn(session, true), do: await_idle(session)
  defp await_recovery_turn(session, false), do: await_live_turn(session)

  defp read_continuation(_context, session, _record, false), do: Call.state(session).continuation

  defp read_continuation(context, _session, record, true) do
    assert {:ok, saved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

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

  defp recovery_chunks(3) do
    [StreamChunk.text("recovered"), StreamChunk.meta(%{finish_reason: :stop})]
  end

  defp recovery_chunks(count), do: response_chunks(false, count, [])
end
