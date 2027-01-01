defmodule MingaAgent.Session.GatewayReplayTest do
  use MingaAgent.Test.PrefixSessionCase, async: true

  alias Minga.Config.Options
  alias Minga.RenderModel.UI.AgentChat.SendErrorRecovery
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias MingaAgent.Compaction
  alias MingaAgent.Compaction.BranchSummary
  alias MingaAgent.InferenceRoute.Message, as: RouteMessage
  alias MingaAgent.InferenceRoute.Request, as: RouteRequest
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ModelGateway
  alias MingaAgent.Providers.Native
  alias MingaAgent.Session
  alias MingaAgent.Session.Continuation
  alias MingaAgent.Session.PrefixStore
  alias MingaAgent.Session.Transcript
  alias MingaAgent.Session.TurnExecution
  alias MingaAgent.SessionStore
  alias MingaAgent.Test.FixtureInferenceRoute
  alias ReqLLM.Context

  test "replacing a gateway installation requires a fresh conversation even after a model handoff",
       context do
    {context, gateway_model, other_gateway_model, replace_installation} =
      gateway_replay_fixture(context)

    session = start_session(context, model: gateway_model, tool_call?: false)
    original_session = Session.session_id(session)
    assert :ok = Session.send_prompt(session, "first synthetic prompt")
    assert_gateway_prompt("first synthetic prompt")
    await_idle(session)

    assert :ok = Session.set_model(session, other_gateway_model, Call.timeout())
    assert :ok = Session.set_model(session, "openai:other-model", Call.timeout())
    assert :ok = Session.send_prompt(session, "portable handoff prompt")
    assert_receive {:transport_request, 1, portable, _options}
    assert Context.user("first synthetic prompt") in portable
    await_idle(session)

    # Returning through another model is allowed when the original installation is still live.
    assert :ok = Session.set_model(session, gateway_model, Call.timeout())
    replace_installation.()

    assert {:error, {:portable_context_transition_required, %{message: message}}} =
             Session.send_prompt(session, "do not send")

    assert message =~ "/new"
    assert_gateway_switch_rejected(session, gateway_model)
    assert_gateway_switch_rejected(session, other_gateway_model)

    assert :ok = Session.set_model(session, "openai:other-model", Call.timeout())

    # The gateway's older response and its provenance survive both the portable handoff and reload.
    assert :ok = stop_supervised!({:session, context.suffix})
    session = start_session(context, tool_call?: false)
    assert :ok = Session.load_session(session, original_session)
    assert_gateway_switch_rejected(session, gateway_model)
    assert_gateway_switch_rejected(session, other_gateway_model)
    refute_received {:fixture_route_request, _, _}

    assert :ok = Session.new_session(session)
    refute Session.session_id(session) == original_session
    assert :ok = Session.set_model(session, gateway_model, Call.timeout())
    assert :ok = Session.send_prompt(session, "fresh synthetic prompt")
    assert_gateway_prompt("fresh synthetic prompt")
    await_idle(session)
  end

  test "portable compaction retains gateway installation evidence through a second compaction and reload",
       context do
    {context, gateway_model, _other_model, replace_installation} = gateway_replay_fixture(context)
    assert {:ok, 1} = Options.set(context.options_name, :agent_compaction_keep_recent_tokens, 1)

    session = start_session(context, model: gateway_model, tool_call?: false)
    record = Session.session_id(session)
    assert :ok = Session.send_prompt(session, "gateway context")
    assert_gateway_prompt("gateway context")
    await_idle(session)

    assert :ok = Session.set_model(session, "openai:gpt-6.1-sol", Call.timeout())

    for prompt <- ["new context", "more new context"] do
      assert {:ok, before} =
               SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

      assert :ok = Session.send_prompt(session, prompt)
      await_boundary_after(session, before.continuation.revision)
      assert {:ok, _summary} = Session.compact(session, focus: "keep the synthetic context")
    end

    assert_receive {:transport_request, 1, _before_compaction, _options}

    assert {:ok, saved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    [_system, summary | kept] = saved.continuation.messages
    assert %{"summary" => summary_text} = Compaction.entry(summary)
    assert summary_text =~ "finished"
    gateway_reply = Context.assistant("synthetic gateway response")
    refute Enum.any?(kept, &(&1.content == gateway_reply.content))

    assert :ok = stop_supervised!({:session, context.suffix})
    reopened = start_session(context, tool_call?: false)
    assert :ok = Session.load_session(reopened, record)

    assert :ok = Session.send_prompt(reopened, "read the compacted history")
    assert_receive {:transport_request, 1, outbound, _options}

    assert %ReqLLM.Message{} =
             sent_summary = Enum.find(outbound, &(&1.content == summary.content))

    refute inspect(sent_summary.metadata) =~ gateway_connection_id(1)
    await_boundary_after(reopened, saved.continuation.revision)

    assert :ok = Session.set_model(reopened, gateway_model, Call.timeout())
    assert :ok = Session.set_model(reopened, "openai:gpt-6.1-sol", Call.timeout())

    replace_installation.()
    assert_gateway_switch_rejected(reopened, gateway_model)
  end

  test "branch summarization refuses a historical prefix different from Native's binding",
       context do
    {context, gateway_model, _other_model, replace_installation} = gateway_replay_fixture(context)
    {session, shared_turn} = seed_gateway_summary_history(context, gateway_model)

    assert {:ok, _message} = Session.branch_at(session, shared_turn)
    assert :ok = Session.set_model(session, "openai:gpt-6.1-sol", Call.timeout())
    replace_installation.()
    assert :ok = Session.set_model(session, gateway_model, Call.timeout())
    assert :ok = Session.switch_branch(session, 1)
    assert {:user, "abandoned synthetic work"} in Session.messages(session)

    assert {:ok, :started} = Session.branch_at(session, shared_turn, summarize: true)
    HandledObserver.await(session, &is_nil(&1.compaction))

    assert {:system, "Branch summary failed:" <> message, :error} =
             Enum.find(
               Session.messages(session),
               &match?({:system, "Branch summary failed:" <> _, :error}, &1)
             )

    assert message =~ "gateway work"
    assert message =~ "/new"
    assert {:user, "abandoned synthetic work"} in Session.messages(session)
    refute_received {:fixture_route_request, _, _}
  end

  for kind <- [:portable, :branch] do
    test "#{kind} summaries retain their producing gateway even without gateway source evidence",
         context do
      {context, gateway_model, _other_model, replace_installation} =
        gateway_replay_fixture(context)

      {session, shared_turn} = seed_gateway_summary_history(context, gateway_model)
      id = Session.session_id(session)

      {entry, source_text} =
        summarize_gateway_history(unquote(kind), session, shared_turn, context.options_name)

      assert_receive {:fixture_route_request, _model,
                      %RouteRequest{
                        conversation: %{purpose: :summary, session_id: ^id},
                        messages: [%RouteMessage{content: [{:text, prompt}]}]
                      }}

      assert prompt =~ source_text

      assert {:ok, saved} =
               SessionStore.load(Session.session_id(session), context.store_dir,
                 artifact_runtime: context.runtime
               )

      assert %ReqLLM.Message{} =
               summary =
               Enum.find(saved.continuation.messages, &(entry.(&1) != nil))

      assert :ok = Session.set_model(session, "openai:gpt-6.1-sol", Call.timeout())

      assert {:ok, switched} =
               SessionStore.load(Session.session_id(session), context.store_dir,
                 artifact_runtime: context.runtime
               )

      assert :ok = Session.send_prompt(session, "Read the synthetic summary")
      assert_receive {:transport_request, 1, outbound, _options}
      assert %ReqLLM.Message{} = sent = Enum.find(outbound, &(&1.content == summary.content))
      refute inspect(sent.metadata) =~ gateway_connection_id(1)
      await_boundary_after(session, switched.continuation.revision)

      replace_installation.()
      assert_gateway_switch_rejected(session, gateway_model)
      refute_received {:fixture_route_request, _, _}
    end
  end

  test "the selected gateway rejects a branch summary from a replaced installation", context do
    {context, gateway_model, _other_model, replace_installation} = gateway_replay_fixture(context)
    session = start_session(context, model: gateway_model, tool_call?: false)

    assert :ok = Session.send_prompt(session, "old branch work")
    assert_gateway_prompt("old branch work")
    await_idle(session)

    assert {:ok, old} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    assert {:ok, prepared} = BranchSummary.prepare(old.continuation.messages, nil)
    summary = BranchSummary.message("A synthetic summary of the old branch", prepared)

    replace_installation.()
    assert :ok = Session.new_session(session)
    assert :ok = Session.set_model(session, gateway_model, Call.timeout())
    assert :ok = Session.send_prompt(session, "work on the replacement gateway")
    assert_gateway_prompt("work on the replacement gateway")
    await_idle(session)

    assert {:ok, current} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    # The current prefix matches Native's binding, but the actual source history does not.
    prefixes = current.continuation.prefixes
    prefix = PrefixStore.resolve(prefixes, prefixes.selected)
    provider = Session.get_provider(session)

    assert {:ok, admit} =
             Native.compaction_summarizer(provider, prefix, Session.session_id(session))

    assert {:error, reason} = admit.([summary])
    assert reason =~ "gateway work"
    assert reason =~ "/new"

    # Model selection is already settled when a branch summary is added to its continuation.
    id = Continuation.next_boundary_floor(current.continuation)
    assert {:ok, branched} = Continuation.seed_messages(current.continuation, [summary], id)

    assert {:ok, request, _active} =
             Continuation.begin_request(branched, "branch-replay", id + 1, "continue")

    assert {:error, reason} = Native.send_prompt(provider, request)
    assert reason =~ "gateway work"
    assert reason =~ "/new"
    refute_received {:fixture_route_request, _, _}
  end

  defp summarize_gateway_history(:portable, session, _turn, options) do
    assert {:ok, 1} = Options.set(options, :agent_compaction_keep_recent_tokens, 1)

    assert {:ok, "synthetic gateway response"} =
             Session.compact(session, focus: "Summarize the synthetic history")

    {&Compaction.entry/1, "shared synthetic work"}
  end

  defp summarize_gateway_history(:branch, session, turn, _options) do
    assert {:ok, :started} = Session.branch_at(session, turn, summarize: true)
    HandledObserver.await(session, &is_nil(&1.compaction))
    {&BranchSummary.entry/1, "abandoned synthetic work"}
  end

  defp seed_gateway_summary_history(context, gateway_model) do
    session = start_session(context, tool_call?: false)
    assert :ok = Session.set_model(session, gateway_model, Call.timeout())
    assert :ok = Session.seed_messages(session, [{:user, "shared synthetic work"}])
    assert :ok = Session.seed_messages(session, [{:user, "abandoned synthetic work"}])

    turn =
      Enum.find_index(Session.messages(session), &match?({:user, "shared synthetic work"}, &1))

    {session, turn}
  end

  test "retained stopped input pins the original gateway before any assistant response",
       context do
    {context, gateway_model, _other_model, replace_installation} =
      gateway_replay_fixture(context, [{:block_after, []}])

    session = start_session(context, model: gateway_model, tool_call?: false)
    record = Session.session_id(session)
    assert :ok = Session.send_prompt(session, "pending gateway input")
    assert_gateway_prompt("pending gateway input")
    assert_receive {:fixture_route_blocked, _model}

    %{stop_target: stop_target} = Session.editor_snapshot(session)
    assert :ok = Session.stop_turn(session, stop_target)
    assert_receive {:fixture_route_cancelled, _model}
    assert :ok = Session.set_model(session, "openai:other-model", Call.timeout())

    assert :ok = stop_supervised!({:session, context.suffix})
    reopened = start_session(context, tool_call?: false)
    assert :ok = Session.load_session(reopened, record)
    assert {:user, "pending gateway input"} in Session.messages(reopened)

    replace_installation.()
    assert_gateway_switch_rejected(reopened, gateway_model)
  end

  test "retrying a transient rate limit on a saved named gateway chat preserves gateway metadata and hits the same route",
       context do
    reply = {:events, [{:text, "synthetic gateway response"}, {:finish, :stop}]}

    {context, gateway_model, _other_model, replace_installation} =
      gateway_replay_fixture(context, [{:error, :rate_limited}, reply])

    session = start_session(context, model: gateway_model, tool_call?: false)
    assert :ok = Session.send_prompt(session, "retryable gateway prompt")

    assert_receive {:fixture_route_request, first_model,
                    %RouteRequest{
                      messages: [
                        %RouteMessage{role: :user, content: [{:text, "retryable gateway prompt"}]}
                      ]
                    } = first_request}

    assert_receive {:agent_event, ^session,
                    {:send_error_recovery_changed,
                     %SendErrorRecovery{
                       kind: :retry,
                       action_label: "Retry",
                       offer: offer,
                       message_id: message_id
                     }}}

    assert_receive {:agent_event, ^session, {:resumable_boundary, first_revision}}

    assert :ok = Session.retry_send_error(session, offer, message_id)

    assert_receive {:fixture_route_request, second_model,
                    %RouteRequest{
                      messages: [
                        %RouteMessage{role: :user, content: [{:text, "retryable gateway prompt"}]}
                      ]
                    } = second_request}

    assert second_model == first_model
    assert second_request.messages == first_request.messages
    assert second_request.model == first_request.model

    await_boundary_after(session, first_revision)

    assert :ok = Session.set_model(session, "openai:other-model", Call.timeout())
    replace_installation.()
    assert_gateway_switch_rejected(session, gateway_model)
  end

  test "a contributed timeout names the route and preserves the answer and queued follow-up",
       context do
    observer = self()
    gate = make_ref()

    partial_timeout = fn _request ->
      finish =
        Stream.map([:timeout], fn reason ->
          send(observer, {:waiting_to_report_timeout, self()})

          receive do
            ^gate -> {:finish, {:error, reason}}
          after
            Call.timeout() -> raise "the queued follow-up was not admitted"
          end
        end)

      {:events, Stream.concat([{:text, "First part."}], finish)}
    end

    {context, gateway_model, _other_model, _replace_installation} =
      gateway_replay_fixture(context, [
        {:events, [{:finish, {:error, :timeout}}]},
        {:respond, partial_timeout},
        {:events, [{:text, "Second part."}, {:finish, :stop}]},
        {:events, [{:text, "Queued reply."}, {:finish, :stop}]}
      ])

    session =
      start_session(context,
        model: gateway_model,
        tool_call?: false,
        provider_opts: [max_retries: 1, retry_base_delay_ms: 1]
      )

    assert :ok = Session.send_prompt(session, "Write a note")
    assert_receive {:fixture_route_request, model, first_request}
    assert_receive {:fixture_route_request, ^model, retry_request}
    assert first_request.messages == retry_request.messages
    assert first_request.credential == retry_request.credential
    assert_receive {:waiting_to_report_timeout, worker}
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "Check the note")
    send(worker, gate)

    assert_receive {:agent_event, ^session,
                    {:send_error_recovery_changed,
                     %SendErrorRecovery{action_label: "Continue", offer: offer, message_id: id}}}

    assert {:ok, gateway} =
             ModelGateway.new(:work, base_url: "https://owned-fixture.example.invalid/v1")

    label = gateway.name

    assert {^id, {:system, message, :error}} =
             List.keyfind(Session.messages_with_ids(session), id, 0)

    assert message =~ "#{label}: The model response timed out."
    assert Session.get_queued_messages(session) == {[], ["Check the note"]}
    refute_received {:fixture_route_request, ^model, _}

    assert :ok = Session.retry_send_error(session, offer, id)
    assert_receive {:fixture_route_request, ^model, continue_request}
    assert continue_request.credential == first_request.credential

    assert [%RouteMessage{role: :user, content: [{:text, "Write a note"}]}, next] =
             continue_request.messages

    assert %RouteMessage{role: :user, content: [{:text, instruction}]} = next
    assert instruction =~ "First part."
    assert_receive {:fixture_route_request, ^model, queued_request}

    assert List.last(queued_request.messages) == %RouteMessage{
             role: :user,
             content: [{:text, "Check the note"}]
           }

    HandledObserver.await(session, fn state ->
      TurnExecution.status(state.turn_execution) == :idle and
        {:assistant, "Queued reply."} in Transcript.messages(state.transcript)
    end)

    assert for({:assistant, text} <- Session.messages(session), do: text) ==
             ["First part.", "Second part.", "Queued reply."]
  end

  defp gateway_replay_fixture(context, steps \\ nil) do
    registry = :"replay_gateway_routes_#{context.suffix}"
    start_supervised!({InferenceRouteRegistry, name: registry})

    {:ok, gateway} = ModelGateway.new(:work, base_url: "https://owned-fixture.example.invalid/v1")
    route_id = ModelGateway.route_id(gateway)
    model_id = "gateway-replay-#{context.suffix}"
    other_id = "other-#{model_id}"
    models = Enum.map([model_id, other_id], &FixtureInferenceRoute.model(id: &1))

    {:ok, reporter} =
      InferenceRouteRegistry.register(
        registry,
        [
          source: {:bundle, :model_gateways},
          id: route_id,
          module: FixtureInferenceRoute,
          display_name: gateway.name
        ],
        config: [models: models]
      )

    :ok = InferenceRouteRegistry.report_status(registry, reporter, {:ready, gateway.base_url})

    reply = {:events, [{:text, "synthetic gateway response"}, {:finish, :stop}]}
    {:ok, _script} = FixtureInferenceRoute.script(model_id, steps || [reply, reply])

    installation = fn generation ->
      %{
        "routes" => %{
          route_id => %{
            "env" => %{
              "MINGA_GATEWAY_URL" => gateway.base_url,
              "MINGA_GATEWAY_TOKEN" => "synthetic-token-#{generation}",
              "MINGA_GATEWAY_CONNECTION" => gateway_connection_id(generation),
              "FIXTURE_ACCOUNT" => gateway.base_url
            }
          }
        }
      }
    end

    credentials = start_supervised!({Agent, fn -> installation.(1) end})

    credential_opts =
      context.credential_opts
      |> Keyword.delete(:config_dir)
      |> Keyword.put(:credentials_reader, fn _path -> {:ok, Agent.get(credentials, & &1)} end)

    resolver_opts = Keyword.put(context.resolver_opts, :inference_routes, registry)
    context = %{context | credential_opts: credential_opts, resolver_opts: resolver_opts}
    replace_installation = fn -> Agent.update(credentials, fn _old -> installation.(2) end) end
    {context, "#{route_id}:#{model_id}", "#{route_id}:#{other_id}", replace_installation}
  end

  defp gateway_connection_id(generation),
    do: Base.url_encode64(<<generation::128>>, padding: false)

  defp await_boundary_after(session, previous_revision) do
    assert_receive {:agent_event, ^session, {:resumable_boundary, revision}}
                   when revision > previous_revision

    assert Session.editor_snapshot(session).status == :idle
  end

  defp assert_gateway_prompt(text) do
    assert_receive {:fixture_route_request, _model,
                    %RouteRequest{
                      messages: [%RouteMessage{role: :user, content: [{:text, ^text}]}]
                    }}
  end

  defp assert_gateway_switch_rejected(session, target) do
    unchanged_selection = Session.model_selection(session)
    unchanged_messages = Session.messages(session)

    assert {:error, reason} = Session.set_model(session, target, Call.timeout())
    assert reason =~ "gateway work"
    assert reason =~ "/new"
    assert Session.model_selection(session) == unchanged_selection
    assert Session.messages(session) == unchanged_messages
  end
end
