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

  setup context do
    unique = System.unique_integer([:positive])
    events = Module.concat(__MODULE__, "Events#{unique}")
    registry = Module.concat(__MODULE__, "Providers#{unique}")
    provider_id = Map.get(context, :provider_id, "turn_recovery_fixture")

    start_supervised!({Registry, keys: :duplicate, name: events})
    start_supervised!({ProviderRegistry, name: registry, events: events})
    :ok = MingaAgent.ProviderPacks.Native.register(registry)

    {:ok, reporter} =
      ProviderRegistry.register_with_reporter(registry,
        id: provider_id,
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
    refute Session.session_id(session) == id
    new_provider = Session.get_provider(session)
    assert :ok = Call.call(new_provider, {:observe, self(), %{send_prompt: :lose_ack}})

    assert {:error, :provider_dispatch_unconfirmed} =
             Session.send_prompt(session, "Explicit fresh prompt")

    assert_receive {:provider_call, :send_prompt, %{request_id: fresh}}
    refute fresh == request.request_id
    send(session, {:agent_provider_event, request.request_id, %Event.AgentEnd{}})
    assert_fenced(session)
    send(session, {:agent_provider_event, fresh, %Event.AgentEnd{}})
    assert :ok = Session.send_prompt(session, "Only this request can clear its fence")
    assert_receive {:provider_call, :send_prompt, _request}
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

  for operation <- [:send, :attached_send, :steering, :follow_up] do
    test "#{operation} reports dispatch ambiguity after a successful slow preflight", context do
      {session, _provider} =
        start_session(context, %{get_state: {:delay, 2_000}, send_prompt: :stall})

      assert {:error, :provider_dispatch_unconfirmed} =
               send_when_idle(session, unquote(operation))

      assert_receive {:provider_call, :send_prompt, _request}
      assert_fenced(session)
    end
  end

  defp send_when_idle(session, :send), do: Session.send_prompt(session, "At most once")

  defp send_when_idle(session, :attached_send),
    do: Session.send_prompt_as(session, self(), "At most once")

  defp send_when_idle(session, :steering), do: Session.queue_steering(session, "At most once")
  defp send_when_idle(session, :follow_up), do: Session.queue_follow_up(session, "At most once")

  test "synchronous Continue reports dispatch ambiguity after a successful slow preflight",
       context do
    {session, provider} = start_session(context, %{})
    assert :ok = Session.send_prompt(session, "Start")
    assert_receive {:provider_call, :send_prompt, request}
    assert :ok = Session.stop_turn(session, {Session.session_id(session), request.request_id})

    assert :ok =
             Call.call(
               provider,
               {:observe, self(), %{get_state: {:delay, 2_000}, continue: :stall}}
             )

    assert {:error, :provider_dispatch_unconfirmed} = Session.continue(session)
    assert_receive {:provider_call, :continue, _request}
    assert_fenced(session)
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

  test "only the newer Continue terminal releases its fence without draining queued prompts",
       context do
    {session, _provider} = start_session(context, %{continue: :lose_ack})
    assert :ok = Session.send_prompt(session, "Original prompt")
    assert_receive {:provider_call, :send_prompt, original}
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "Keep this queued")
    target = {Session.session_id(session), original.request_id}
    assert :ok = Session.stop_turn(session, target)

    assert {:error, :provider_dispatch_unconfirmed} = Session.continue_stopped(session, target)
    assert_receive {:provider_call, :continue, continued}
    send(session, {:agent_provider_event, original.request_id, %Event.AgentEnd{}})
    assert_fenced(session)

    send(session, {:agent_provider_event, continued.request_id, %Event.AgentEnd{}})
    assert Session.get_queued_messages(session) == {[], ["Keep this queued"]}
    refute_received {:provider_call, :send_prompt, _}
    assert :ok = Session.send_prompt(session, "Fresh prompt after the exact Continue end")
    assert_receive {:provider_call, :send_prompt, _}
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

  test "Stop during tool-result grace does not require a second end or report an unknown tool as cancelled",
       context do
    {session, _provider} =
      start_session(context, %{abort: :lose_ack}, external_tool_grace_ms: 30_000)

    assert :ok = Session.send_prompt(session, "Run a tool")
    assert_receive {:provider_call, :send_prompt, request}
    assert_receive {:agent_event, ^session, {:status_changed, :thinking}}
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "Keep this queued")

    send(
      session,
      {:agent_provider_event, request.request_id,
       %Event.ToolStart{tool_call_id: "tool", name: "shell", args: %{}}}
    )

    approval = %Event.ToolApproval{
      tool_call_id: "tool",
      name: "shell",
      args: %{"command" => "ls"},
      reply_to: self()
    }

    send(session, {:agent_provider_event, request.request_id, approval})
    assert_receive {:agent_event, ^session, {:approval_pending, %{target: target}}}
    send(session, {:agent_provider_event, request.request_id, %Event.AgentEnd{}})
    assert_receive {:tool_approval_response, "tool", :reject}
    assert Session.status(session) == :tool_executing

    assert {:error, :no_pending_approval} = Session.respond_to_approval(session, target, :approve)

    send(
      session,
      {:agent_provider_event, request.request_id, %{approval | tool_call_id: "after-end"}}
    )

    assert_receive {:tool_approval_response, "after-end", :reject}

    assert :ok = Session.stop_turn(session, {Session.session_id(session), request.request_id})
    refute_received {:provider_call, :abort, _}
    assert Session.get_queued_messages(session) == {[], ["Keep this queued"]}
    assert %{continue_target: nil} = Session.editor_snapshot(session)

    assert {:error, :stale_turn} =
             Session.continue_stopped(session, {Session.session_id(session), request.request_id})

    refute_received {:provider_call, :continue, _}

    assert {:tool_call, %ToolCall{status: :error, result: result}} =
             Enum.find(
               Session.messages(session),
               &match?({:tool_call, %ToolCall{id: "tool"}}, &1)
             )

    assert result =~ "Outcome indeterminate"
    assert :ok = Session.send_prompt(session, "Inspect the tool's possible changes")
    assert_receive {:provider_call, :send_prompt, %{request_id: next}}
    refute next == request.request_id
  end

  for terminal <- [:bare, :with_outcome] do
    test "a confirmed provider error (#{terminal}) saves the partial reply without sending the queue",
         context do
      {session, _provider} = start_session(context, %{})
      assert :ok = Session.send_prompt(session, "First request")
      assert_receive {:provider_call, :send_prompt, request}
      assert {:queued, :follow_up} = Session.queue_follow_up(session, "Follow-up must wait")

      send(
        session,
        {:agent_provider_event, request.request_id,
         %Event.TextDelta{delta: "Visible partial reply."}}
      )

      send(
        session,
        {:agent_provider_event, request.request_id,
         %Event.ToolStart{tool_call_id: "tool", name: "read", args: %{}}}
      )

      send(
        session,
        {:agent_provider_event, request.request_id,
         %Event.Error{kind: :request_admission_refused, message: "Turn interrupted"}}
      )

      send(
        session,
        {:agent_provider_event, request.request_id, failure_terminal(request, unquote(terminal))}
      )

      assert Session.status(session) == :error
      assert_receive {:agent_event, ^session, {:error, "Turn interrupted"}}
      assert Session.get_queued_messages(session) == {[], ["Follow-up must wait"]}
      refute_received {:provider_call, :send_prompt, _queued}

      assert Enum.count(
               Session.messages(session),
               &(&1 == {:assistant, "Visible partial reply."})
             ) == 1

      assert :ok = Session.send_prompt(session, "What did you see?")
      assert_receive {:provider_call, :send_prompt, follow_up}

      assert ["Interrupted assistant response (incomplete):\n\nVisible partial reply."] ==
               for(
                 %{role: :assistant, content: [%ContentPart{text: text}]} <- follow_up.messages,
                 do: text
               )
    end
  end

  defp failure_terminal(_request, :bare), do: %Event.AgentEnd{}

  defp failure_terminal(request, :with_outcome) do
    messages = Enum.concat(request.messages, [ReqLLM.Context.assistant("Unsuccessful reply")])
    %Event.AgentEnd{outcome: Outcome.new(request, messages)}
  end

  test "AgentEnd before AgentStart fails without sending the queue or wedging a new prompt",
       context do
    {session, _provider} = start_session(context, %{send_prompt: :silent})
    assert :ok = Session.send_prompt(session, "Start the turn")
    assert_receive {:provider_call, :send_prompt, request}
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "Keep this queued")
    send(session, {:agent_provider_event, request.request_id, %Event.AgentEnd{}})

    assert_receive {:agent_event, ^session, {:error, message}}
    assert message =~ "before confirming it had started"
    assert Session.status(session) == :error
    assert Session.get_queued_messages(session) == {[], ["Keep this queued"]}
    refute_received {:provider_call, :send_prompt, _}
    assert :ok = Session.send_prompt(session, "A new prompt")
    assert_receive {:provider_call, :send_prompt, %{request_id: next}}
    refute next == request.request_id
  end

  test "an approval must retire if AgentEnd arrives before AgentStart", context do
    {session, _provider} = start_session(context, %{send_prompt: :silent})
    assert :ok = Session.send_prompt(session, "Start the turn")
    assert_receive {:provider_call, :send_prompt, request}
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "Keep this queued")

    approval = %Event.ToolApproval{
      tool_call_id: "approval-before-start",
      name: "shell",
      args: %{"command" => "ls"},
      reply_to: self()
    }

    send(session, {:agent_provider_event, request.request_id, approval})
    assert_receive {:agent_event, ^session, {:approval_pending, _approval}}
    send(session, {:agent_provider_event, request.request_id, %Event.AgentEnd{}})

    assert_receive {:tool_approval_response, "approval-before-start", :reject}
    assert_receive {:agent_event, ^session, {:error, message}}
    assert message =~ "before confirming it had started"
    assert Session.status(session) == :error
    assert Session.get_queued_messages(session) == {[], ["Keep this queued"]}
    refute_received {:provider_call, :send_prompt, _}
    assert :ok = Session.send_prompt(session, "A new prompt")
    assert_receive {:provider_call, :send_prompt, %{request_id: next}}
    refute next == request.request_id
  end

  @tag :tmp_dir
  test "Send Now preserves a single admitted prompt and returns uncertainty to the editor",
       %{tmp_dir: dir} = context do
    {session, provider} = start_session(context, %{}, persist?: true, session_store_dir: dir)
    assert :ok = Session.send_prompt(session, "First turn")
    assert_receive {:provider_call, :send_prompt, request}
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "Send now")
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "Keep queued")
    assert :ok = Call.call(provider, {:observe, self(), %{send_prompt: :lose_ack}})
    id = Session.session_id(session)

    assert {:error, :provider_dispatch_unconfirmed} =
             Session.send_queued_input_now(session, id, {1, 1})

    request_id = request.request_id
    assert_receive {:provider_call, :abort, ^request_id}
    assert_receive {:provider_call, :send_prompt, replacement}
    assert Session.get_queued_messages(session) == {[], ["Keep queued"]}
    assert Enum.count(Session.messages(session), &(&1 == {:user, "Send now"})) == 1
    assert_fenced(session)

    send(session, {:agent_provider_event, replacement.request_id, %Event.AgentEnd{}})
    assert Session.status(session) == :error
    assert Session.get_queued_messages(session) == {[], ["Keep queued"]}
    refute_received {:provider_call, :send_prompt, _}
  end

  @tag :tmp_dir
  test "Send Now leaves all queued input alone when the stop could not be confirmed",
       %{tmp_dir: dir} = context do
    {session, _provider} =
      start_session(context, %{abort: :lose_ack}, persist?: true, session_store_dir: dir)

    assert :ok = Session.send_prompt(session, "First turn")
    assert_receive {:provider_call, :send_prompt, request}
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "Send now")
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "Keep queued")

    assert {:error, :stop_unconfirmed} =
             Session.send_queued_input_now(session, Session.session_id(session), {1, 1})

    request_id = request.request_id
    assert_receive {:provider_call, :abort, ^request_id}
    assert Session.get_queued_messages(session) == {[], ["Send now", "Keep queued"]}
    refute {:user, "Send now"} in Session.messages(session)
    assert_fenced(session)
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

  for provider_id <- ["turn_recovery_fixture", "test", "explicit"] do
    @tag provider_id: provider_id
    test "registered provider #{provider_id} overload offers Open Messages after AgentEnd even without tool events",
         %{provider_id: provider_id} = context do
      session =
        new_session(context,
          provider_id: provider_id,
          model_name: "test-model",
          external_turn_end_ms: Call.timeout()
        )

      assert :ok = Session.subscribe(session)
      provider = Session.get_provider(session)
      assert :ok = Call.call(provider, {:observe, self(), %{}})
      assert %{connection: %{provider_id: ^provider_id}} = Session.editor_snapshot(session)
      assert :ok = Session.send_prompt(session, "Explain this change")
      assert_receive {:provider_call, :send_prompt, request}

      emit(provider, request.request_id, %Event.Error{
        kind: :overloaded,
        message: "The remote inference queue has too many requests."
      })

      message = "The model provider is overloaded. Try again shortly."
      assert_receive {:agent_event, ^session, {:error, ^message}}
      assert Session.editor_snapshot(session).send_error_recovery == nil

      assert [id] =
               for(
                 {id, {:system, ^message, :error}} <- Session.messages_with_ids(session),
                 do: id
               )

      emit(provider, request.request_id, %Event.AgentEnd{})

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{
                         kind: :open_messages,
                         action_label: "Open Messages",
                         offer: offer,
                         message_id: ^id
                       }}}

      assert {:error, :stale_offer} = Session.retry_send_error(session, offer, id)
      refute_received {:provider_call, :send_prompt, _retry}
    end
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
  test "a reopened crash keeps one incomplete reply before a tool and preserves the older branch cut",
       %{tmp_dir: dir} = context do
    {session, provider} = start_session(context, %{}, persist?: true, session_store_dir: dir)
    monitor = Process.monitor(provider)
    id = Session.session_id(session)

    assert :ok = Session.send_prompt(session, "Which folder?")
    assert_receive {:provider_call, :send_prompt, previous}
    emit(provider, previous.request_id, %Event.TextDelta{delta: "The project folder."})
    assert_receive {:agent_event, ^session, {:text_delta, "The project folder."}}
    send(session, {:agent_provider_event, previous.request_id, %Event.AgentEnd{}})
    assert Session.status(session) == :idle
    assert {:ok, %{continuation: older}} = SessionStore.load(id, dir)

    assert :ok = Session.send_prompt(session, "Describe the file")
    assert_receive {:provider_call, :send_prompt, request}
    emit(provider, request.request_id, %Event.TextDelta{delta: "The file begins with a heading."})
    assert_receive {:agent_event, ^session, {:text_delta, "The file begins with a heading."}}

    emit(provider, request.request_id, %Event.ToolStart{
      tool_call_id: "read",
      name: "read",
      args: %{}
    })

    assert_receive {:agent_event, ^session,
                    {:tool_started, %Event.ToolStart{tool_call_id: "read"}}}

    Process.exit(provider, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^provider, :killed}

    assert_receive {:agent_event, ^session, {:resumable_boundary, revision}}
                   when revision > older.revision

    assert {:ok, %{messages: transcript, continuation: crashed}} = SessionStore.load(id, dir)
    assert List.starts_with?(crashed.boundaries, older.boundaries)
    assert length(crashed.boundaries) > length(older.boundaries)
    assert List.starts_with?(crashed.messages, older.messages)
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
