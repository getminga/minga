defmodule MingaAgent.Session.TurnFailureTest do
  use ExUnit.Case, async: true

  alias Minga.RenderModel.UI.AgentChat.SendErrorRecovery
  alias Minga.Test.Call
  alias MingaAgent.Credentials.Snapshot
  alias MingaAgent.Event
  alias MingaAgent.ProviderRegistry
  alias MingaAgent.Session
  alias MingaAgent.Session.Outcome
  alias MingaAgent.SessionStore
  alias MingaAgent.Test.TurnRecoveryProvider
  alias MingaAgent.ToolCall
  alias ReqLLM.Message.ContentPart

  setup do
    unique = System.unique_integer([:positive])
    events = Module.concat(__MODULE__, "Events#{unique}")
    registry = Module.concat(__MODULE__, "Providers#{unique}")

    start_supervised!({Registry, keys: :duplicate, name: events})
    start_supervised!({ProviderRegistry, name: registry, events: events})
    :ok = MingaAgent.ProviderPacks.Native.register(registry)

    {:ok, reporter} =
      ProviderRegistry.register_with_reporter(registry,
        id: "turn_recovery_fixture",
        source: :config,
        module: TurnRecoveryProvider,
        display_name: "Turn recovery fixture"
      )

    :ok = ProviderRegistry.report_status(registry, reporter, {:ready, "test account"})

    :ok =
      ProviderRegistry.report_models(registry, reporter, [%{id: "test-model", name: "Test model"}])

    %{registry: registry, events: events}
  end

  test "a provider exit before Send replies retains the admitted prompt and refuses replay",
       context do
    {session, provider} = start_session(context, %{send_prompt: :disconnect})
    monitor = Process.monitor(provider)
    id = Session.session_id(session)

    assert {:error, :provider_dispatch_unconfirmed} = Session.send_prompt(session, "One prompt")
    assert_receive {:provider_call, :send_prompt, request}
    assert_receive {:DOWN, ^monitor, :process, ^provider, {:shutdown, :transport_lost}}
    assert Session.session_id(session) == id
    assert Enum.count(Session.messages(session), &(&1 == {:user, "One prompt"})) == 1
    assert_fenced(session)

    assert :ok = Session.new_session(session)
    new_provider = Session.get_provider(session)
    assert :ok = Call.call(new_provider, {:observe, self(), %{}})
    assert :ok = Session.send_prompt(session, "Explicit fresh prompt")
    assert_receive {:provider_call, :send_prompt, %{request_id: fresh}}
    refute fresh == request.request_id
  end

  test "a provider callback that never replies cannot hold the conversation process", context do
    {session, provider} =
      start_session(context, %{send_prompt: :stall}, external_turn_call_ms: 15)

    assert {:error, :provider_dispatch_unconfirmed} =
             Session.send_prompt(session, "Slow admission")

    assert_receive {:provider_call, :send_prompt, request}
    assert Session.get_provider(session) == provider
    assert_fenced(session)
    emit(provider, request.request_id, %Event.AgentEnd{})
    assert_receive {:agent_event, ^session, {:system_message, _message, :info}}
    assert :ok = Session.send_prompt(session, "A new prompt after confirmation")
    assert_receive {:provider_call, :send_prompt, %{request_id: next}}
    refute next == request.request_id
  end

  test "a blocked provider preflight neither admits a prompt nor holds the Session", context do
    {session, provider} = start_session(context, %{get_state: :stall}, external_turn_call_ms: 25)

    assert {:error, :provider_not_ready} = Session.send_prompt(session, "Not admitted")
    assert Session.get_provider(session) == provider
    refute {:user, "Not admitted"} in Session.messages(session)
    refute_received {:provider_call, :send_prompt, _}
    assert :ok = Session.send_prompt(session, "Try a new prompt")
    assert_receive {:provider_call, :send_prompt, %{messages: messages}}
    assert [%{role: :user, content: [%ContentPart{text: "Try a new prompt"}]}] = messages
  end

  for reason <- [:timeout, :closed] do
    test "an ambiguous #{reason} return is not a refusal or permission to retry", context do
      {session, provider} = start_session(context, %{send_prompt: {:error, unquote(reason)}})

      assert {:error, :provider_dispatch_unconfirmed} =
               Session.send_prompt(session, "One attempt")

      assert_receive {:provider_call, :send_prompt, request}

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{kind: :open_messages, offer: offer, message_id: id}}}

      assert {:error, :stale_offer} = Session.retry_send_error(session, offer, id)
      assert_fenced(session)
      emit(provider, request.request_id, %Event.AgentEnd{})
      assert_receive {:agent_event, ^session, {:system_message, _message, :info}}
      assert :ok = Session.send_prompt(session, "A separate question")
    end
  end

  test "a provider exit during Continue leaves the stopped conversation available", context do
    {session, provider} = start_session(context, %{continue: :disconnect})
    monitor = Process.monitor(provider)
    assert :ok = Session.send_prompt(session, "Original prompt")
    assert_receive {:provider_call, :send_prompt, request}
    target = {Session.session_id(session), request.request_id}
    assert :ok = Session.stop_turn(session, target)
    assert_receive {:provider_call, :abort, _}

    assert {:error, :provider_dispatch_unconfirmed} = Session.continue_stopped(session, target)
    assert_receive {:provider_call, :continue, %{request_id: continued}}
    assert_receive {:DOWN, ^monitor, :process, ^provider, {:shutdown, :transport_lost}}
    refute continued == request.request_id
    assert {:user, "Original prompt"} in Session.messages(session)
    assert_fenced(session)
  end

  test "Stop without a provider acknowledgment marks running tools unknown", context do
    tool = %Event.ToolStart{tool_call_id: "write", name: "write", args: %{}}
    {session, provider} = start_session(context, %{send_prompt: [tool], abort: :lose_ack})
    assert :ok = Session.send_prompt(session, "Update the file")
    assert_receive {:provider_call, :send_prompt, request}

    assert_receive {:agent_event, ^session,
                    {:tool_started, %Event.ToolStart{tool_call_id: "write"}}}

    request_id = request.request_id
    target = {Session.session_id(session), request_id}

    assert {:error, :stop_unconfirmed} = Session.stop_turn(session, target)
    assert_receive {:provider_call, :abort, ^request_id}
    assert Session.get_provider(session) == provider
    assert Session.status(session) == :error
    refute {:system, "Stopped", :info} in Session.messages(session)

    assert Enum.any?(Session.messages(session), fn
             {:tool_call, %ToolCall{id: "write", status: :error, result: text}} ->
               text =~ "indeterminate"

             _other ->
               false
           end)

    assert_fenced(session)
  end

  test "request-scoped Abort also reports unconfirmed shutdown, never a stopped turn", context do
    {session, _provider} = start_session(context, %{abort: :lose_ack})
    assert :ok = Session.send_prompt(session, "Wait for the remote result")
    assert_receive {:provider_call, :send_prompt, request}

    assert {:error, :stop_unconfirmed} =
             Session.abort_for_id(session, Session.session_id(session), request.request_id)

    assert Session.status(session) == :error
    assert_fenced(session)
  end

  test "a completed outcome cannot release a queued turn after the provider reported an error",
       context do
    {session, _provider} = start_session(context, %{})
    assert :ok = Session.send_prompt(session, "First request")
    assert_receive {:provider_call, :send_prompt, request}
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "Follow-up must wait")

    outcome =
      Outcome.new(
        request,
        Enum.concat(request.messages, [ReqLLM.Context.assistant("Unsuccessful reply")])
      )

    send(
      session,
      {:agent_provider_event, request.request_id,
       %Event.Error{kind: :request_admission_refused, message: "Turn interrupted"}}
    )

    send(session, {:agent_provider_event, request.request_id, %Event.AgentEnd{outcome: outcome}})

    assert Session.status(session) == :error
    assert_receive {:agent_event, ^session, {:error, "Turn interrupted"}}
    refute_received {:provider_call, :send_prompt, _queued}
  end

  test "a silent accepted request settles and only its exact end releases the fence", context do
    {session, provider} =
      start_session(context, %{send_prompt: :silent}, external_turn_idle_ms: 15)

    assert :ok = Session.send_prompt(session, "No progress")
    assert_receive {:provider_call, :send_prompt, request}

    assert_receive {:agent_event, ^session,
                    {:send_error_recovery_changed, %SendErrorRecovery{kind: :open_messages}}}

    assert Session.status(session) == :error
    assert_fenced(session)

    emit(provider, "other-request", %Event.AgentEnd{})
    assert_fenced(session)
    emit(provider, request.request_id, %Event.AgentEnd{})

    assert_receive {:agent_event, ^session,
                    {:system_message,
                     "The provider confirmed that the previous turn ended. You can send a new message.",
                     :info}}

    assert :ok = Session.send_prompt(session, "Now check the result")
    assert_receive {:provider_call, :send_prompt, %{request_id: new}}
    refute new == request.request_id
  end

  test "a provider error without AgentEnd fails on its own deadline and rejects late new tools",
       context do
    error = %Event.Error{
      kind: :request_admission_refused,
      message: "The provider lost its connection."
    }

    new_tool = %Event.ToolStart{tool_call_id: "late", name: "late tool", args: %{}}

    {session, _provider} =
      start_session(context, %{send_prompt: [error, new_tool]}, external_turn_end_ms: 15)

    assert :ok = Session.send_prompt(session, "Do not replay")
    assert_receive {:provider_call, :send_prompt, _request}
    assert_receive {:agent_event, ^session, {:error, "The provider lost its connection."}}
    assert_receive {:agent_event, ^session, {:error, message}}
    assert message =~ "cannot confirm"
    assert Session.status(session) == :error
    refute Enum.any?(Session.messages(session), &match?({:tool_call, %ToolCall{id: "late"}}, &1))
    assert_fenced(session)
  end

  test "a pending user question does not spend the provider silence budget", context do
    question = %Event.QuestionRequest{
      tool_call_id: "choice",
      question: %{"prompt" => "Which one?", "choices" => ["First", "Second"]},
      reply_to: self()
    }

    {session, _provider} =
      start_session(context, %{send_prompt: [question]}, external_turn_idle_ms: 30)

    assert :ok = Session.send_prompt(session, "Ask me before proceeding")
    assert_receive {:agent_event, ^session, {:question_requested, target, _question}}
    refute_receive {:agent_event, ^session, {:error, _}}, 80

    assert :ok = Session.respond_to_question_as(session, self(), target, {:text, "First"})
    assert_receive {:question_response, "choice", {:answered, "First"}}
    assert_receive {:agent_event, ^session, {:error, message}}
    assert message =~ "cannot confirm"
  end

  @tag :tmp_dir
  test "the next request after reopening a crashed conversation includes one incomplete reply",
       %{tmp_dir: dir} = context do
    {session, provider} = start_session(context, %{}, persist?: true, session_store_dir: dir)
    monitor = Process.monitor(provider)
    id = Session.session_id(session)
    assert :ok = Session.send_prompt(session, "Describe the file")
    assert_receive {:provider_call, :send_prompt, request}
    emit(provider, request.request_id, %Event.TextDelta{delta: "The file begins with a heading."})
    assert_receive {:agent_event, ^session, {:text_delta, "The file begins with a heading."}}
    Process.exit(provider, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^provider, :killed}
    assert_receive {:agent_event, ^session, {:resumable_boundary, _revision}}
    assert {:ok, %{messages: transcript}} = SessionStore.load(id, dir)
    assert Enum.count(transcript, &(&1 == {:assistant, "The file begins with a heading."})) == 1
    :ok = stop_supervised(Session)

    reopened = new_session(context, persist?: true, session_store_dir: dir)
    assert :ok = Session.load_session(reopened, id)
    assert :ok = Call.call(Session.get_provider(reopened), {:observe, self(), %{}})
    assert :ok = Session.send_prompt(reopened, "What did the heading say?")
    assert_receive {:provider_call, :send_prompt, follow_up}

    replies =
      for %{role: :assistant, content: [%ContentPart{text: text}]} <- follow_up.messages, do: text

    assert replies == [
             "Interrupted assistant response (incomplete):\n\nThe file begins with a heading."
           ]
  end

  defp start_session(context, script, opts \\ []) do
    session = new_session(context, opts)
    assert :ok = Session.set_provider(session, "turn_recovery_fixture", model: "test-model")
    assert :ok = Session.subscribe(session, self(), questions?: true)
    provider = Session.get_provider(session)
    assert :ok = Call.call(provider, {:observe, self(), script})
    {session, provider}
  end

  defp new_session(context, opts) do
    start_supervised!(
      {Session,
       Keyword.merge(
         [
           provider_registry: context.registry,
           events_registry: context.events,
           persist?: false,
           start_job_owner?: false,
           hooks_enabled?: false,
           provider_restart_backoff_base_ms: 30_000,
           credentials_configured_fn: fn -> false end,
           credentials_snapshot_fn: fn -> Snapshot.new(%{}, nil) end
         ],
         opts
       )}
    )
  end

  defp assert_fenced(session) do
    assert {:error, message} = Session.send_prompt(session, "Cannot dispatch yet")
    assert message =~ "cannot confirm"
    refute_received {:provider_call, :send_prompt, _}
  end

  defp emit(provider, request_id, event), do: send(provider, {:emit, request_id, event})
end
