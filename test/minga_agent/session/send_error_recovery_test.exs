defmodule MingaAgent.Session.SendErrorRecoveryTest do
  use Minga.Test.SessionCase, async: true

  alias Minga.RenderModel.UI.AgentChat.SendErrorRecovery
  alias Minga.Test.SessionContinuationProvider
  alias MingaAgent.Event
  alias MingaAgent.Providers.Native
  alias MingaAgent.Session
  alias MingaAgent.Session.Outcome
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaEditor.Frontend.Protocol.GUI, as: ProtocolGUI
  alias ReqLLM.Message.ContentPart

  @moduletag share_session_artifacts: true

  @overload_response "Our servers are currently overloaded. Please try again later."
  @overload_message "The model provider is overloaded. Try again shortly."

  @partial_answer "This is the part of the answer the provider sent."

  defp overload_result(:dispatch),
    do: {:error, %ReqLLM.Error.API.Request{reason: @overload_response}}

  defp overload_result(:stream) do
    failure = %ReqLLM.Error.API.Request{status: 529, provider_code: "overloaded_error"}
    stream_error = %ReqLLM.Error.API.Stream{cause: failure, reason: "Provider stream failed"}
    text = ReqLLM.StreamChunk.text(@partial_answer)

    build_stream_response(
      Stream.concat([text], Stream.map([:fail], fn _ -> raise stream_error end))
    )
  end

  defp await_request do
    assert_receive {:continuation_request, request}
    request
  end

  defp emit_event(session, request_id, event) do
    send(session, {:agent_provider_event, request_id, event})
  end

  defp emit_error(session, request_id, kind, message) do
    emit_event(session, request_id, %Event.Error{kind: kind, message: message})
    emit_event(session, request_id, %Event.AgentEnd{usage: nil, outcome: nil})
  end

  for stage <- [:dispatch, :stream] do
    @tag overload_stage: stage
    test "a Native overload during #{stage} offers Retry for the original image request", %{
      overload_stage: stage
    } do
      assert {:ok, :ready} = MingaAgent.ModelCatalog.load()
      owner = self()
      attempts = :counters.new(1, [:atomics])

      client = fn model, messages, opts ->
        with :ok <- admit_mock_request!(messages, opts) do
          :counters.add(attempts, 1, 1)
          send(owner, {:inference_attempt, model, messages})

          if :counters.get(attempts, 1) == 1 do
            overload_result(stage)
          else
            build_stream_response([ReqLLM.StreamChunk.text("Recovered answer.")])
          end
        end
      end

      resolver_opts =
        Keyword.update!(ModelSelectionFixture.resolver_opts(), :models, fn [model] ->
          [%{model | modalities: %{"input" => ["text", "image"], "output" => ["text"]}}]
        end)

      session =
        start_test_session(
          provider: Native,
          model_name: ModelSelectionFixture.model_intent(),
          provider_opts: [
            model_resolver_opts: resolver_opts,
            credential_opts: [env: %{"OPENAI_API_KEY" => "fixture-openai-key"}],
            llm_client: client,
            max_retries: 0
          ]
        )

      assert :ok = Session.subscribe(session)
      session_id = Session.session_id(session)
      image = ContentPart.image(<<137, 80, 78, 71>>, "image/png")
      assert :ok = Session.send_prompt(session, [ContentPart.text("Explain this image"), image])
      assert_receive {:inference_attempt, model, messages}

      assert [%{content: [%{text: "Explain this image"}, ^image]}] =
               Enum.filter(messages, &(&1.role == :user))

      assert_receive {:agent_event, ^session, {:status_changed, :error}}

      assert %SendErrorRecovery{
               kind: :retry,
               action_label: "Retry",
               pending?: false,
               offer: offer,
               message_id: message_id
             } = Session.editor_snapshot(session).send_error_recovery

      assert {message_id, {:system, @overload_message, :error}} in Session.messages_with_ids(
               session
             )

      if stage == :stream do
        assert {:assistant, @partial_answer} in Session.messages(session)
      end

      assert :ok = Session.retry_send_error(session, offer, message_id)
      assert_receive {:inference_attempt, ^model, ^messages}
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}

      assert Session.session_id(session) == session_id
      assert Enum.count(Session.messages(session), &match?({:user, _, _}, &1)) == 1
      assert {:assistant, "Recovered answer."} in Session.messages(session)
    end
  end

  test "recoverable unreachable error offers :retry, retries exact original prompt and attachments, prevents duplicate retries, and clears on stream start" do
    session = start_subscribed_session(SessionContinuationProvider, test_pid: self())

    prompt_parts = [
      %ContentPart{type: :text, text: "Explain this attachment"},
      %ContentPart{type: :file, data: "log line 1\n", media_type: "text/plain", filename: "a.log"}
    ]

    assert :ok = Session.send_prompt(session, prompt_parts)
    first_request = await_request()

    emit_error(session, first_request.request_id, :unreachable, "econnrefused")

    assert_receive {:agent_event, ^session,
                    {:send_error_recovery_changed,
                     %SendErrorRecovery{
                       kind: :retry,
                       action_label: "Retry",
                       pending?: false,
                       offer: offer,
                       message_id: message_id
                     } = recovery}}

    assert offer >= 2
    assert message_id > 0
    assert Session.editor_snapshot(session).send_error_recovery == recovery

    user_count_before =
      session
      |> Session.messages()
      |> Enum.count(&(match?({:user, _, _}, &1) or match?({:user, _}, &1)))

    assert user_count_before == 1

    # Retry sends the exact original prompt + attachments without appending a new user message.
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

    # Duplicate retry while pending is rejected without dispatching another request.
    assert {:error, :retry_pending} = Session.retry_send_error(session, offer, message_id)

    retry_request = await_request()
    assert retry_request.request_id != first_request.request_id
    assert retry_request.messages == first_request.messages

    # No duplicate "try again" or extra user message was added.
    user_count_after =
      session
      |> Session.messages()
      |> Enum.count(&(match?({:user, _, _}, &1) or match?({:user, _}, &1)))

    assert user_count_after == 1

    # Streaming start clears the pending recovery offer.
    emit_event(session, retry_request.request_id, %Event.AgentStart{})

    assert_receive {:agent_event, ^session, {:send_error_recovery_changed, nil}}
    assert Session.editor_snapshot(session).send_error_recovery == nil

    # Finish turn cleanly.
    emit_event(session, retry_request.request_id, %Event.TextDelta{delta: "Done"})

    emit_event(
      session,
      retry_request.request_id,
      %Event.AgentEnd{
        usage: nil,
        outcome: Outcome.new(retry_request, retry_request.messages)
      }
    )
  end

  test "stale offer or wrong message_id is rejected" do
    session = start_subscribed_session(SessionContinuationProvider, test_pid: self())
    assert :ok = Session.send_prompt(session, "Hello")
    request = await_request()

    emit_error(session, request.request_id, :unreachable, "timeout")

    assert_receive {:agent_event, ^session,
                    {:send_error_recovery_changed, %SendErrorRecovery{} = recovery}}

    assert {:error, :stale_offer} =
             Session.retry_send_error(session, recovery.offer + 99, recovery.message_id)

    assert {:error, :stale_offer} =
             Session.retry_send_error(session, recovery.offer, recovery.message_id + 1)
  end

  test "zero-tool safety check blocks :retry when a tool started during the turn" do
    session = start_subscribed_session(SessionContinuationProvider, test_pid: self())
    assert :ok = Session.send_prompt(session, "Run a check")
    request = await_request()

    emit_event(
      session,
      request.request_id,
      %Event.ToolStart{
        tool_call_id: "tc_1",
        name: "shell",
        args: %{"command" => "echo hi"}
      }
    )

    emit_error(session, request.request_id, :unreachable, "timeout")

    assert_receive {:agent_event, ^session,
                    {:send_error_recovery_changed,
                     %SendErrorRecovery{
                       kind: :open_messages,
                       action_label: "Open Messages",
                       pending?: false
                     } = recovery}}

    assert {:error, :stale_offer} =
             Session.retry_send_error(session, recovery.offer, recovery.message_id)
  end

  test "non-retryable error kinds map to the appropriate recovery action" do
    cases = [
      {:auth_failed, :sign_in, "Sign in", "auth failed"},
      {:unknown, :choose_model, "Choose model", "usage_limit_reached"},
      {:invalid_model, :choose_model, "Choose model", "invalid model"},
      {:provider_error, :open_messages, "Open Messages", "unexpected provider error"},
      {:internal_error, :open_messages, "Open Messages", "internal error"}
    ]

    for {error_kind, expected_kind, expected_label, message} <- cases do
      session = start_subscribed_session(SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "Hello")
      request = await_request()

      emit_error(session, request.request_id, error_kind, message)

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{
                         kind: ^expected_kind,
                         action_label: ^expected_label,
                         pending?: false
                       }}}
    end
  end

  test "surface_action 198 decodes valid intents and rejects malformed payloads" do
    op = Minga.Protocol.Opcodes.gui_action_surface_action()

    for action <- ["retry", "sign_in", "choose_model", "open_messages"] do
      payload = <<198, 42::64, byte_size(action)::8, action::binary, 7::64>>

      assert {:ok, {:surface_action, 198, 42, ^action, 7}} =
               ProtocolGUI.decode_gui_action(op, payload)
    end

    # offer == 0 rejected
    assert :error = ProtocolGUI.decode_gui_action(op, <<198, 0::64, 5::8, "retry", 7::64>>)
    # row_id == 0 rejected
    assert :error = ProtocolGUI.decode_gui_action(op, <<198, 42::64, 5::8, "retry", 0::64>>)
    # row_id > u32::MAX rejected
    assert :error =
             ProtocolGUI.decode_gui_action(
               op,
               <<198, 42::64, 5::8, "retry", 0x1_0000_0000::64>>
             )

    # unknown action rejected
    assert :error = ProtocolGUI.decode_gui_action(op, <<198, 42::64, 6::8, "delete", 7::64>>)
  end

  test "/new session reset clears send_error_recovery and stale last_turn_origin" do
    session = start_subscribed_session(SessionContinuationProvider, test_pid: self())
    assert :ok = Session.send_prompt(session, "Original prompt")
    request = await_request()

    emit_error(session, request.request_id, :unreachable, "timeout")

    assert_receive {:agent_event, ^session,
                    {:send_error_recovery_changed,
                     %SendErrorRecovery{kind: :retry, offer: offer, message_id: message_id}}}

    assert :ok = Session.new_session(session)

    assert_receive {:agent_event, ^session, {:send_error_recovery_changed, nil}}
    assert Session.editor_snapshot(session).send_error_recovery == nil
    assert {:error, :stale_offer} = Session.retry_send_error(session, offer, message_id)
  end

  test "abort during a pending retry clears Retrying state and last_turn_origin" do
    session = start_subscribed_session(SessionContinuationProvider, test_pid: self())
    assert :ok = Session.send_prompt(session, "Original prompt")
    request = await_request()

    emit_error(session, request.request_id, :unreachable, "timeout")

    assert_receive {:agent_event, ^session,
                    {:send_error_recovery_changed,
                     %SendErrorRecovery{kind: :retry, offer: offer, message_id: message_id}}}

    assert :ok = Session.retry_send_error(session, offer, message_id)
    _retry_request = await_request()

    assert_receive {:agent_event, ^session,
                    {:send_error_recovery_changed,
                     %SendErrorRecovery{pending?: true, action_label: "Retrying…"}}}

    assert :ok = Session.abort(session)

    assert_receive {:agent_event, ^session, {:send_error_recovery_changed, nil}}
    assert Session.editor_snapshot(session).send_error_recovery == nil
    assert {:error, :stale_offer} = Session.retry_send_error(session, offer, message_id)
  end

  test "Event.AgentStart clears even a non-pending send_error_recovery offer" do
    session = start_subscribed_session(SessionContinuationProvider, test_pid: self())
    assert :ok = Session.send_prompt(session, "Prompt A")
    request = await_request()

    emit_event(session, request.request_id, %Event.Error{kind: :unreachable, message: "timeout"})

    assert_receive {:agent_event, ^session,
                    {:send_error_recovery_changed,
                     %SendErrorRecovery{kind: :retry, pending?: false}}}

    emit_event(session, request.request_id, %Event.AgentStart{})

    assert_receive {:agent_event, ^session, {:send_error_recovery_changed, nil}}
    assert Session.editor_snapshot(session).send_error_recovery == nil
  end

  test "queued follow-up failure offers retry for the queued prompt and attachments instead of the previous turn" do
    session = start_subscribed_session(SessionContinuationProvider, test_pid: self())
    assert :ok = Session.send_prompt(session, "First prompt")
    first_request = await_request()

    queued_parts = [
      %ContentPart{type: :text, text: "Second queued prompt"},
      %ContentPart{type: :file, data: "queued log\n", media_type: "text/plain", filename: "q.log"}
    ]

    assert {:queued, :follow_up} = Session.queue_follow_up(session, queued_parts)

    emit_event(session, first_request.request_id, %Event.AgentStart{})
    emit_event(session, first_request.request_id, %Event.TextDelta{delta: "ok"})

    emit_event(
      session,
      first_request.request_id,
      %Event.AgentEnd{
        usage: nil,
        outcome:
          Outcome.new(
            first_request,
            Enum.concat(first_request.messages, [ReqLLM.Context.assistant("ok")])
          )
      }
    )

    queued_request = await_request()
    assert queued_request.request_id != first_request.request_id
    assert queued_request.messages != first_request.messages

    emit_error(session, queued_request.request_id, :unreachable, "timeout")

    assert_receive {:agent_event, ^session,
                    {:send_error_recovery_changed,
                     %SendErrorRecovery{
                       kind: :retry,
                       action_label: "Retry",
                       offer: offer,
                       message_id: message_id
                     }}}

    assert :ok = Session.retry_send_error(session, offer, message_id)
    retry_request = await_request()
    assert retry_request.request_id != queued_request.request_id
    assert retry_request.messages == queued_request.messages
    assert retry_request.messages != first_request.messages
  end

  test "sent-now queued turn failure offers retry for the sent-now prompt and attachments" do
    dir = Minga.Test.TempDir.create!()

    session =
      start_test_session(
        provider: SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        persist?: true,
        session_store_dir: dir
      )

    Session.subscribe(session)
    record_id = Session.session_id(session)
    assert :ok = Session.send_prompt(session, "First prompt")
    first_request = await_request()

    sent_now_parts = [
      %ContentPart{type: :text, text: "Urgent queued prompt"},
      %ContentPart{type: :file, data: "urgent log\n", media_type: "text/plain", filename: "u.log"}
    ]

    assert {:queued, :follow_up} = Session.queue_follow_up(session, sent_now_parts)
    {:ok, [summary]} = Session.queued_input_summaries(session, record_id)
    assert :ok = Session.send_queued_input_now(session, record_id, summary.identity)

    sent_now_request = await_request()
    assert sent_now_request.request_id != first_request.request_id
    assert sent_now_request.messages != first_request.messages

    emit_error(session, sent_now_request.request_id, :unreachable, "timeout")

    assert_receive {:agent_event, ^session,
                    {:send_error_recovery_changed,
                     %SendErrorRecovery{
                       kind: :retry,
                       action_label: "Retry",
                       offer: offer,
                       message_id: message_id
                     }}}

    assert :ok = Session.retry_send_error(session, offer, message_id)
    retry_request = await_request()
    assert retry_request.request_id != sent_now_request.request_id
    assert retry_request.messages == sent_now_request.messages
    assert retry_request.messages != first_request.messages
  end
end
