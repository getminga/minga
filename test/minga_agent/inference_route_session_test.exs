defmodule MingaAgent.InferenceRouteSessionTest do
  @moduledoc "Drives real Session and Native turns through the fixture contributed route."
  use Minga.Test.SessionCase, async: true

  alias Minga.RenderModel.UI.AgentChat.SendErrorRecovery
  alias Minga.Test.Call
  alias MingaAgent.Credentials.Snapshot
  alias MingaAgent.InferenceRoute.{ConversationRef, Credential, Message, Request, ToolCall, Usage}
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ModelSelection
  alias MingaAgent.ModelSelection.Credential.RouteOwned
  alias MingaAgent.Session.ProviderLifecycle
  alias MingaAgent.Test.FixtureInferenceRoute

  @moduletag :tmp_dir
  @moduletag share_session_artifacts: true
  @source {:extension, :fixture_session_bridge}

  setup %{tmp_dir: dir} do
    suffix = System.unique_integer([:positive])
    registry = :"session_inference_routes_#{suffix}"
    start_supervised!({InferenceRouteRegistry, name: registry})

    route_id = "fixture#{suffix}"
    model_id = "model#{suffix}"
    second_model_id = "second#{suffix}"

    models = [
      FixtureInferenceRoute.model(id: model_id, display_name: "Fixture Model"),
      FixtureInferenceRoute.model(id: second_model_id, display_name: "Second Fixture Model")
    ]

    {:ok, reporter} =
      InferenceRouteRegistry.register(
        registry,
        [
          source: @source,
          id: route_id,
          module: FixtureInferenceRoute,
          display_name: "Fixture (subscription)",
          short_name: "Claude"
        ],
        config: [models: models]
      )

    %{
      dir: dir,
      registry: registry,
      reporter: reporter,
      route_id: route_id,
      model_id: model_id,
      second_model_id: second_model_id
    }
  end

  defp start_route_session(ctx, opts \\ []) do
    echo =
      ReqLLM.Tool.new!(
        name: "fixture_echo",
        description: "Echoes a fixed value",
        parameter_schema: %{"type" => "object", "properties" => %{}},
        callback: fn _args -> {:ok, "echoed"} end
      )

    session =
      start_test_session(
        Keyword.merge(
          [
            provider: Native,
            credentials_snapshot_fn: fn -> Snapshot.new(%{}, nil) end,
            provider_opts: [
              model: "#{ctx.route_id}:#{ctx.model_id}",
              project_root: ctx.dir,
              tools: [echo],
              mcp_enabled?: false,
              model_resolver_opts: [inference_routes: ctx.registry, models: [], providers: []],
              credential_opts: [credentials_reader: fn _path -> {:ok, %{}} end, env: %{}]
            ]
          ],
          opts
        )
      )

    Session.subscribe(session)
    session
  end

  defp text(value), do: {:events, [{:text, value}, {:finish, :stop}]}

  defp assert_request(model_id) do
    assert_receive {:fixture_route_request, ^model_id, %Request{} = request}
    request
  end

  test "a contributed model streams a reply with core-owned turn identity", ctx do
    {:ok, _script} =
      FixtureInferenceRoute.script(ctx.model_id, [
        {:events,
         [
           {:thinking, "Considering"},
           {:text, "Hello from the route"},
           {:usage, %Usage{input_tokens: 12, output_tokens: 4}},
           {:finish, :stop}
         ]}
      ])

    session = start_route_session(ctx)
    assert :ok = Session.send_prompt(session, "hi")

    request = assert_request(ctx.model_id)
    assert_receive {:agent_event, ^session, {:thinking_delta, "Considering"}}
    assert_receive {:agent_event, ^session, {:text_delta, "Hello from the route"}}
    await_turn_complete()

    assert %ConversationRef{purpose: :turn} = conversation = request.conversation
    assert conversation.owner == session
    assert conversation.session_id == Session.session_id(session)
    assert is_binary(conversation.epoch_id)
    assert is_integer(conversation.conversation_revision)
    assert request.credential == Credential.new(%{})
    assert is_binary(request.system)
    assert [%Message{role: :user, content: [{:text, "hi"}]}] = request.messages
    # Routes such as the Claude subscription bridge read each tool's description from here.
    assert [
             %{
               name: "fixture_echo",
               description: "Echoes a fixed value",
               input_schema: %{"type" => "object"}
             }
           ] = request.tools

    assert request.options.reasoning == "off"
    assert is_integer(request.options.max_output_tokens)

    # A subscription route reports tokens but no dollar cost.
    assert %MingaAgent.TurnUsage{input: 12, output: 4, cost: cost} = Session.usage(session)
    assert cost == 0.0
  end

  test "a contributed route's overload classification preserves streamed text and offers Retry",
       ctx do
    partial = "Part of the answer arrived before the queue filled."

    {:ok, _script} =
      FixtureInferenceRoute.script(ctx.model_id, [
        {:events, [{:text, partial}, {:finish, {:error, :queue_full}}]},
        text("Recovered answer.")
      ])

    session = start_route_session(ctx)
    assert :ok = Session.send_prompt(session, "Write a note")
    request = assert_request(ctx.model_id)
    assert_receive {:agent_event, ^session, {:text_delta, ^partial}}

    assert_receive {:agent_event, ^session,
                    {:send_error_recovery_changed,
                     %SendErrorRecovery{
                       kind: :retry,
                       action_label: "Retry",
                       offer: offer,
                       message_id: id
                     }}}

    assert {id, {:system, "The model provider is overloaded. Try again shortly.", :error}} in Session.messages_with_ids(
             session
           )

    assert :ok = Session.retry_send_error(session, offer, id)
    retry = assert_request(ctx.model_id)
    assert retry.conversation.session_id == request.conversation.session_id
    assert retry.messages == request.messages
    await_turn_complete()

    assert for({:assistant, text} <- Session.messages(session), do: text) ==
             [partial, "Recovered answer."]
  end

  test "a route tool call runs through Minga and the follow-up carries the result", ctx do
    {:ok, _script} =
      FixtureInferenceRoute.script(ctx.model_id, [
        {:events,
         [
           {:tool_call, %ToolCall{id: "tc_route", name: "fixture_echo", arguments: %{}}},
           {:finish, :tool_calls}
         ]},
        text("tool finished")
      ])

    session = start_route_session(ctx)
    assert :ok = Session.send_prompt(session, "use the tool")

    first_request = assert_request(ctx.model_id)
    second_request = assert_request(ctx.model_id)
    assert_receive {:agent_event, ^session, {:text_delta, "tool finished"}}

    assert %Message{role: :assistant, content: assistant} =
             Enum.find(second_request.messages, &(&1.role == :assistant))

    assert {:tool_call, %ToolCall{id: "tc_route", name: "fixture_echo", arguments: %{}}} in assistant

    assert [%Message{content: [{:tool_result, "tc_route", result_parts, false}]}] =
             Enum.filter(second_request.messages, &(&1.role == :tool))

    assert Enum.any?(result_parts, &match?({:text, text} when is_binary(text), &1))
    assert Enum.any?(result_parts, fn {:text, text} -> text =~ "echoed" end)

    first = first_request.conversation
    second = second_request.conversation
    assert second.session_id == first.session_id
    assert second.epoch_id == first.epoch_id
    assert second.request_id == first.request_id
    assert second.conversation_revision >= first.conversation_revision
  end

  test "compaction asks the route for an isolated summary", ctx do
    {:ok, _script} =
      FixtureInferenceRoute.script(ctx.model_id, [
        text("ready"),
        text("Summary of the earlier conversation")
      ])

    session = start_route_session(ctx)

    assert :ok = Session.send_prompt(session, "warm up")
    turn_request = assert_request(ctx.model_id)
    await_turn_complete()

    provider = Session.get_provider(session)
    assert {:ok, summarize} = MingaAgent.Providers.Native.compaction_summarizer(provider)

    assert {:ok, "Summary of the earlier conversation", _usage} =
             summarize.([ReqLLM.Context.user("summarize this")], max_tokens: 256)

    summary_request = assert_request(ctx.model_id)
    assert %ConversationRef{purpose: :summary} = summary = summary_request.conversation
    assert summary.owner == session
    assert summary.conversation_revision == nil
    assert is_reference(summary.request_id)
    assert summary.epoch_id in [nil, turn_request.conversation.epoch_id]
    assert summary_request.tools == []
  end

  test "a refusing plan window reads as a usage limit with its reset and offers a model switch",
       ctx do
    resets_at = DateTime.add(DateTime.utc_now(), 3_600)

    :ok =
      InferenceRouteRegistry.report_usage(ctx.registry, ctx.reporter, [
        %{kind: "five_hour", utilization: 1.0, resets_at: resets_at, status: :rejected}
      ])

    {:ok, _script} = FixtureInferenceRoute.script(ctx.model_id, [{:error, :rate_limited}])

    session = start_route_session(ctx)
    assert :ok = Session.send_prompt(session, "hi")

    assert_receive {:agent_event, ^session, {:error, message}}

    assert message =~
             ~r/\AYour Claude usage limit is reached\. It resets (at|\w{3}, \w{3} \d{1,2} at) \d{1,2}:\d{2} (AM|PM)\. Choose another model with \/model to continue now\.\z/

    assert_receive {:agent_event, ^session, {:model_limit_reached, ^message}}
  end

  test "a refusing plan window whose reset has passed leaves a rate limit transient", ctx do
    resets_at = DateTime.add(DateTime.utc_now(), -60)

    :ok =
      InferenceRouteRegistry.report_usage(ctx.registry, ctx.reporter, [
        %{kind: "five_hour", utilization: 1.0, resets_at: resets_at, status: :rejected}
      ])

    {:ok, _script} = FixtureInferenceRoute.script(ctx.model_id, [{:error, :rate_limited}])

    session = start_route_session(ctx)
    assert :ok = Session.send_prompt(session, "hi")

    assert_receive {:agent_event, ^session, {:error, message}}
    assert message == "Fixture route is rate limited."
    assert {:system, message, :error} in Session.messages(session)
    refute_received {:agent_event, ^session, {:model_limit_reached, _message}}
  end

  test "a route that reports a usage limit itself keeps its sentence and offers a model switch",
       ctx do
    {:ok, _script} = FixtureInferenceRoute.script(ctx.model_id, [{:error, :usage_limit_reached}])

    session = start_route_session(ctx)
    assert :ok = Session.send_prompt(session, "hi")

    assert_receive {:agent_event, ^session, {:error, message}}
    assert message == "Fixture plan is out of usage until next week."
    assert_receive {:agent_event, ^session, {:model_limit_reached, ^message}}
  end

  test "a route failure is classified by the route", ctx do
    {:ok, _script} = FixtureInferenceRoute.script(ctx.model_id, [{:error, :rate_limited}])

    session = start_route_session(ctx)
    assert :ok = Session.send_prompt(session, "hi")

    assert_receive {:agent_event, ^session, {:error, message}}
    assert message == "Fixture route is rate limited."

    # Without a refusing window and its reset time there is no plan limit to announce.
    assert {:system, message, :error} in Session.messages(session)
    refute_received {:agent_event, ^session, {:model_limit_reached, _message}}
  end

  test "an invalid route event fails the turn with a clear message instead of crashing", ctx do
    {:ok, _script} =
      FixtureInferenceRoute.script(ctx.model_id, [{:events, [{:text, "ok"}, {:bogus, 1}]}])

    session = start_route_session(ctx)
    assert :ok = Session.send_prompt(session, "hi")

    assert_receive {:agent_event, ^session, {:error, message}}
    assert message =~ "sent an invalid response"
    assert is_binary(Session.session_id(session))
  end

  test "stopping a turn keeps the partial reply and cancels the route", ctx do
    model_id = ctx.model_id

    {:ok, _script} =
      FixtureInferenceRoute.script(ctx.model_id, [
        {:block_after, [{:text, "Partial answer before stop"}]}
      ])

    session = start_route_session(ctx)
    assert :ok = Session.send_prompt(session, "start then stop")
    _request = assert_request(ctx.model_id)

    assert_receive {:agent_event, ^session, {:text_delta, "Partial answer before stop"}}

    assert_receive {:fixture_route_blocked, ^model_id}
    assert :ok = Session.abort(session)

    assert_receive {:fixture_route_cancelled, ^model_id}
    refute_receive {:fixture_route_cancelled, ^model_id}, 200

    assert Enum.any?(Session.messages(session), fn
             {:assistant, text} when is_binary(text) -> text =~ "Partial answer before stop"
             _other -> false
           end)
  end

  test "a route removed while idle fails the next send without falling back", ctx do
    {:ok, _script} = FixtureInferenceRoute.script(ctx.model_id, [text("first")])

    session = start_route_session(ctx)
    assert :ok = Session.send_prompt(session, "first")
    _first_request = assert_request(ctx.model_id)
    assert_receive {:agent_event, ^session, {:text_delta, "first"}}
    await_turn_complete()

    :ok = InferenceRouteRegistry.unregister_source(ctx.registry, @source)

    assert :ok = Session.send_prompt(session, "second")
    assert_receive {:agent_event, ^session, {:error, message}}
    assert message =~ "no extension provides it"
    refute_received {:fixture_route_request, _model, _request}
    assert is_binary(Session.session_id(session))
  end

  test "a due provider retry reports the removal of its exact inference route", ctx do
    session =
      start_route_session(ctx,
        provider_restart_backoff_base_ms: 30_000,
        provider_restart_backoff_max_ms: 30_000
      )

    provider = Session.get_provider(session)
    selection = Session.model_selection(session)
    assert is_pid(provider)
    Process.exit(provider, :kill)

    assert_receive {:agent_event, ^session, {:error, "Agent provider crashed. Retrying in " <> _}}

    {_timer_ref, token} = ProviderLifecycle.retry_timer(Call.state(session).provider)
    :ok = InferenceRouteRegistry.unregister_source(ctx.registry, @source)
    send(session, {:start_provider, token})

    explanation = InferenceRouteRegistry.unregistered_message(ctx.route_id)
    assert_receive {:agent_event, ^session, {:error, ^explanation}}

    snapshot = Session.editor_snapshot(session)
    assert snapshot.error == explanation
    assert snapshot.connection.problem == {:resolution, {:route_unavailable, explanation}}
    assert snapshot.connection.provider_phase == :stopped
    assert Session.model_selection(session) == selection
    assert Session.get_provider(session) == nil
  end

  test "a ready contributed model can be selected and pins the reported account", ctx do
    session = start_route_session(ctx)

    :ok =
      InferenceRouteRegistry.report_status(ctx.registry, ctx.reporter, {:ready, "me@example.com"})

    assert :ok =
             Session.set_model(session, "#{ctx.route_id}:#{ctx.second_model_id}", Call.timeout())

    assert %ModelSelection{
             route: %{request_provider: :contributed, model_id: second_model_id},
             credential: %RouteOwned{account_ref: "me@example.com"}
           } = Session.model_selection(session)

    assert second_model_id == ctx.second_model_id
  end

  for operation <- [:set_model, :cycle_model] do
    test "#{operation} cannot commit a route replaced during provider preview", ctx do
      {:ok, _script} = FixtureInferenceRoute.script(ctx.model_id, [text("ready")])
      store_dir = Path.join(ctx.dir, "sessions")
      session = start_route_session(ctx, persist?: true, session_store_dir: store_dir)
      assert {:ok, _, nil, _} = Session.discover_available_models(session)
      assert :ok = Session.set_model(session, "#{ctx.route_id}:#{ctx.model_id}", Call.timeout())
      assert :ok = Session.send_prompt(session, "warm up")
      assert_request(ctx.model_id)
      await_turn_complete()

      selection = Session.model_selection(session)
      session_id = Session.session_id(session)
      assert {:ok, saved_before} = SessionStore.load(session_id, store_dir)
      provider = Session.get_provider(session)
      assert {:ok, entry} = InferenceRouteRegistry.lookup(ctx.registry, ctx.route_id)
      request = model_change_request(unquote(operation), ctx)

      :ok = :sys.suspend(provider)
      :erlang.trace(session, true, [:send])

      pending =
        try do
          pending = :gen_server.send_request(session, request)

          assert_receive {:trace, ^session, :send, {:"$gen_call", _, {:preview_prefix, _, _}},
                          ^provider}

          assert {:ok, reporter} =
                   InferenceRouteRegistry.register(ctx.registry, entry.spec, config: entry.config)

          assert :ok =
                   InferenceRouteRegistry.report_status(
                     ctx.registry,
                     reporter,
                     {:ready, "fixture@example.com"}
                   )

          pending
        after
          :erlang.trace(session, false, [:send])
          :ok = :sys.resume(provider)
        end

      assert {:reply, {:error, message}} = :gen_server.receive_response(pending, wait_timeout())
      assert is_binary(message) and message =~ "refresh"
      assert Session.model_selection(session) == selection
      assert {:ok, saved_after} = SessionStore.load(session_id, store_dir)
      assert saved_after.model_selection == saved_before.model_selection

      assert {:ok, _, nil, _} = Session.discover_available_models(session)

      assert {:reply, result} =
               :gen_server.receive_response(
                 :gen_server.send_request(session, request),
                 wait_timeout()
               )

      assert result == :ok or match?({:ok, _}, result)
      assert Session.model_selection(session).route.model_id == ctx.second_model_id
    end
  end

  defp model_change_request(:set_model, ctx),
    do: {:set_model, "#{ctx.route_id}:#{ctx.second_model_id}"}

  defp model_change_request(:cycle_model, _ctx), do: :cycle_model

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
