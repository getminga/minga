defmodule MingaAgent.InferenceRouteSessionTest do
  @moduledoc "Drives real Session and Native turns through the fixture contributed route."
  use Minga.Test.SessionCase, async: true

  alias Minga.Extension.InvocationContext
  alias Minga.Extension.ModelRoutes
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

  setup %{tmp_dir: dir} do
    suffix = System.unique_integer([:positive])
    registry = :"session_inference_routes_#{suffix}"
    source = {:extension, :"fixture_session_bridge_#{suffix}"}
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
          source: source,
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
      source: source,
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
    await_turn_complete()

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

    :ok = InferenceRouteRegistry.unregister_source(ctx.registry, ctx.source)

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
    :ok = InferenceRouteRegistry.unregister_source(ctx.registry, ctx.source)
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

  describe "stalled model turn detection and recovery" do
    test "route declaring stall_handling: :route buffering past host stream_idle_timeout_ms is not cancelled by Minga",
         ctx do
      ctx = register_self_managed_route(ctx)
      clock = :atomics.new(1, [])
      model_id = ctx.model_id

      {:ok, _script} = FixtureInferenceRoute.script(model_id, [{:mailbox, []}])

      session =
        start_route_session(ctx,
          provider_opts: [
            model: "#{ctx.route_id}:#{ctx.model_id}",
            project_root: ctx.dir,
            mcp_enabled?: false,
            model_resolver_opts: [inference_routes: ctx.registry, models: [], providers: []],
            credential_opts: [credentials_reader: fn _path -> {:ok, %{}} end, env: %{}],
            stream_idle_timeout_ms: 1_000,
            stream_idle_clock: {self(), clock}
          ]
        )

      assert :ok = Session.send_prompt(session, "Stream a large tool argument")
      assert_receive {:fixture_mailbox_owner, ^model_id, route_owner}
      assert_receive {^clock, :stream_clock_ready, turn}
      assert_request(model_id)
      assert_receive {:fixture_mailbox_waiting, ^model_id, ^route_owner}

      # Simulate the bridge buffering fragments silently well past Minga's 1,000 ms host timer.
      assert advance_session_stream_clock(turn, clock, 5_000) == :infinity

      send(
        route_owner,
        {:fixture_mailbox_event, route_owner, {:text, "Buffered reply finished."}}
      )

      assert_receive {:fixture_mailbox_waiting, ^model_id, ^route_owner}
      send(route_owner, {:fixture_mailbox_event, route_owner, {:finish, :stop}})
      assert_receive {:fixture_mailbox_waiting, ^model_id, ^route_owner}
      send(route_owner, {:fixture_mailbox_done, route_owner})

      await_turn_complete()

      refute Enum.any?(Session.messages(session), &match?({:system, _, :error}, &1))
      assert {:assistant, "Buffered reply finished."} in Session.messages(session)
      assert Minga.Extension.CodeLease.active_leases(source: ctx.source) == []
    end

    test "route declaring stall_handling: :route surfaces route :timeout without automatic retry, names the route, and Retry recovers",
         ctx do
      ctx = register_self_managed_route(ctx)
      model_id = ctx.model_id

      {:ok, _script} =
        FixtureInferenceRoute.script(model_id, [
          text("First reply."),
          {:mailbox, []},
          text("Recovered second reply."),
          text("Queued follow-up reply.")
        ])

      session =
        start_route_session(ctx,
          provider_opts: [
            model: "#{ctx.route_id}:#{ctx.model_id}",
            project_root: ctx.dir,
            mcp_enabled?: false,
            model_resolver_opts: [inference_routes: ctx.registry, models: [], providers: []],
            credential_opts: [credentials_reader: fn _path -> {:ok, %{}} end, env: %{}],
            max_retries: 3,
            retry_base_delay_ms: 1
          ]
        )

      assert :ok = Session.send_prompt(session, "First turn")
      assert_request(model_id)
      await_turn_complete()

      assert :ok = Session.send_prompt(session, "Second turn that stalls")
      second_request = assert_request(model_id)
      assert_receive {:fixture_mailbox_owner, ^model_id, route_owner}
      assert_receive {:fixture_mailbox_waiting, ^model_id, ^route_owner}
      assert {:queued, :follow_up} = Session.queue_follow_up(session, "Queued after stall")
      finish_mailbox_route(model_id, route_owner, {:finish, {:error, :timeout}})

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{
                         kind: :retry,
                         action_label: "Retry",
                         offer: offer,
                         message_id: msg_id
                       }}}

      await_failed_turn_settled(session)

      assert Minga.Extension.CodeLease.active_leases(source: ctx.source) == []

      assert {^msg_id, {:system, error_text, :error}} =
               List.keyfind(Session.messages_with_ids(session), msg_id, 0)

      assert error_text =~ "Fixture (subscription)"
      assert error_text =~ ctx.route_id
      assert error_text =~ "timed out"
      assert Session.get_queued_messages(session) == {[], ["Queued after stall"]}
      refute_received {:fixture_route_request, ^model_id, _}

      assert :ok = Session.retry_send_error(session, offer, msg_id)
      retry_request = assert_request(model_id)
      assert retry_request.messages == second_request.messages

      queued_request = assert_request(model_id)
      assert List.last(queued_request.messages).content == [{:text, "Queued after stall"}]

      await_turn_complete()

      assert for({:assistant, body} <- Session.messages(session), do: body) == [
               "First reply.",
               "Recovered second reply.",
               "Queued follow-up reply."
             ]

      assert Minga.Extension.CodeLease.active_leases(source: ctx.source) == []
    end

    test "route declaring stall_handling: :route keeps tool history and partial reply and Continue sends queued follow-up once",
         ctx do
      ctx = register_self_managed_route(ctx)
      model_id = ctx.model_id
      tool_calls = :counters.new(1, [:atomics])

      echo =
        ReqLLM.Tool.new!(
          name: "fixture_echo",
          description: "Echoes once",
          parameter_schema: %{"type" => "object", "properties" => %{}},
          callback: fn _args ->
            :counters.add(tool_calls, 1, 1)
            {:ok, "tool-output-1"}
          end
        )

      {:ok, _script} =
        FixtureInferenceRoute.script(model_id, [
          {:events,
           [
             {:tool_call, %ToolCall{id: "tc_1", name: "fixture_echo", arguments: %{}}},
             {:finish, :tool_calls}
           ]},
          {:mailbox, [{:text, "Partial after tool."}]},
          text("Continued after tool."),
          text("Follow-up done.")
        ])

      session =
        start_route_session(ctx,
          provider_opts: [
            model: "#{ctx.route_id}:#{ctx.model_id}",
            project_root: ctx.dir,
            tools: [echo],
            mcp_enabled?: false,
            model_resolver_opts: [inference_routes: ctx.registry, models: [], providers: []],
            credential_opts: [credentials_reader: fn _path -> {:ok, %{}} end, env: %{}],
            max_retries: 3,
            retry_base_delay_ms: 1
          ]
        )

      assert :ok = Session.send_prompt(session, "Run tool then answer")
      assert_request(model_id)
      assert_request(model_id)
      assert_receive {:fixture_mailbox_owner, ^model_id, route_owner}
      assert_receive {:agent_event, ^session, {:text_delta, "Partial after tool."}}
      assert_receive {:fixture_mailbox_waiting, ^model_id, ^route_owner}

      assert {:queued, :follow_up} = Session.queue_follow_up(session, "Then follow up")
      finish_mailbox_route(model_id, route_owner, {:finish, {:error, :timeout}})

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{
                         kind: :retry,
                         action_label: "Continue",
                         offer: offer,
                         message_id: msg_id
                       }}}

      assert {^msg_id, {:system, error_text, :error}} =
               List.keyfind(Session.messages_with_ids(session), msg_id, 0)

      assert error_text =~ "Fixture (subscription)"
      assert error_text =~ ctx.route_id
      assert error_text =~ "timed out"
      assert error_text =~ "completed tool work"
      assert error_text =~ "partial response"
      assert error_text =~ "Select Continue"
      assert Session.get_queued_messages(session) == {[], ["Then follow up"]}
      refute_received {:fixture_route_request, ^model_id, _}

      assert :ok = Session.retry_send_error(session, offer, msg_id)
      continue_request = assert_request(model_id)
      assert Enum.any?(continue_request.messages, &(&1.role == :tool))

      assert List.last(continue_request.messages).content |> hd() |> elem(1) =~
               "Partial after tool."

      queued_request = assert_request(model_id)
      assert List.last(queued_request.messages).content == [{:text, "Then follow up"}]

      await_turn_complete()

      assert :counters.get(tool_calls, 1) == 1

      assert for({:assistant, body} <- Session.messages(session), do: body) == [
               "Partial after tool.",
               "Continued after tool.",
               "Follow-up done."
             ]
    end

    test "ordinary contributed extension route automatically retries a bare :timeout before any reply",
         ctx do
      model_id = ctx.model_id

      {:ok, _script} =
        FixtureInferenceRoute.script(model_id, [
          {:events, [{:finish, {:error, :timeout}}]},
          text("Recovered after transient timeout.")
        ])

      session =
        start_route_session(ctx,
          provider_opts: [
            model: "#{ctx.route_id}:#{ctx.model_id}",
            project_root: ctx.dir,
            mcp_enabled?: false,
            model_resolver_opts: [inference_routes: ctx.registry, models: [], providers: []],
            credential_opts: [credentials_reader: fn _path -> {:ok, %{}} end, env: %{}],
            max_retries: 2,
            retry_base_delay_ms: 1
          ]
        )

      assert :ok = Session.send_prompt(session, "Retry transient timeout")
      first_request = assert_request(model_id)
      retry_request = assert_request(model_id)
      assert retry_request.messages == first_request.messages

      await_turn_complete()

      refute Enum.any?(Session.messages(session), &match?({:system, _, :error}, &1))
      assert {:assistant, "Recovered after transient timeout."} in Session.messages(session)
    end

    test "ordinary contributed extension route stops on host idle timeout, names the route and duration, releases code lease, and recovers via Retry",
         ctx do
      clock = :atomics.new(1, [])
      model_id = ctx.model_id

      {:ok, _script} =
        FixtureInferenceRoute.script(model_id, [
          {:block_after, []},
          text("Recovered after host idle timeout.")
        ])

      session =
        start_route_session(ctx,
          provider_opts: [
            model: "#{ctx.route_id}:#{ctx.model_id}",
            project_root: ctx.dir,
            mcp_enabled?: false,
            model_resolver_opts: [inference_routes: ctx.registry, models: [], providers: []],
            credential_opts: [credentials_reader: fn _path -> {:ok, %{}} end, env: %{}],
            max_retries: 2,
            retry_base_delay_ms: 1,
            stream_idle_timeout_ms: 1_000,
            stream_idle_clock: {self(), clock}
          ]
        )

      assert :ok = Session.send_prompt(session, "Silent ordinary extension")
      assert_receive {^clock, :stream_clock_ready, turn}
      assert_request(model_id)
      assert_receive {:fixture_route_blocked, ^model_id}

      source = ctx.source
      drain_ref = make_ref()
      assert :ok = Minga.Extension.CodeLease.notify_when_drained(source, self(), drain_ref)

      assert advance_session_stream_clock(turn, clock, 1_000) == :expired
      assert_receive {:fixture_route_cancelled, ^model_id}
      assert_receive {Minga.Extension.CodeLease, :drained, ^source, ^drain_ref}

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{
                         kind: :retry,
                         action_label: "Retry",
                         offer: offer,
                         message_id: msg_id
                       }}}

      await_failed_turn_settled(session)

      assert {^msg_id, {:system, error_text, :error}} =
               List.keyfind(Session.messages_with_ids(session), msg_id, 0)

      assert error_text =~ "Fixture (subscription)"
      assert error_text =~ ctx.route_id
      assert error_text =~ "stalled without progress for 1s"
      refute_received {:fixture_route_request, ^model_id, _}

      assert :ok = Session.retry_send_error(session, offer, msg_id)
      assert_receive {^clock, :stream_clock_ready, _retry_turn}
      assert_request(model_id)
      await_turn_complete()

      assert {:assistant, "Recovered after host idle timeout."} in Session.messages(session)
    end

    test "stopping a silent route turn cancels it, releases code lease, preserves history and queued messages, and continue_stopped resumes",
         ctx do
      model_id = ctx.model_id

      {:ok, _script} =
        FixtureInferenceRoute.script(model_id, [
          text("Earlier reply."),
          {:block_after, [{:text, "Before stop."}]},
          text("Resumed after stop."),
          text("Queued after continue.")
        ])

      session = start_route_session(ctx)
      assert :ok = Session.send_prompt(session, "First")
      assert_request(model_id)
      await_turn_complete()

      assert :ok = Session.send_prompt(session, "Second that hangs")
      assert_request(model_id)
      assert_receive {:agent_event, ^session, {:text_delta, "Before stop."}}
      assert_receive {:fixture_route_blocked, ^model_id}

      source = ctx.source
      assert {:queued, :follow_up} = Session.queue_follow_up(session, "After continue")
      assert [_lease] = Minga.Extension.CodeLease.active_leases(source: source)

      %{stop_target: stop_target} = Session.editor_snapshot(session)
      assert {_sid, _rid} = stop_target

      drain_ref = make_ref()
      assert :ok = Minga.Extension.CodeLease.notify_when_drained(source, self(), drain_ref)

      assert :ok = Session.stop_turn(session, stop_target)
      assert_receive {:fixture_route_cancelled, ^model_id}
      assert_receive {Minga.Extension.CodeLease, :drained, ^source, ^drain_ref}
      assert Minga.Extension.CodeLease.active_leases(source: source) == []

      assert %{status: :stopped, continue_target: {_, _} = continue_target} =
               Session.editor_snapshot(session)

      assert Session.get_queued_messages(session) == {[], ["After continue"]}

      assert :ok = Session.continue_stopped(session, continue_target)
      continue_request = assert_request(model_id)

      assert Enum.any?(continue_request.messages, fn msg ->
               Enum.any?(msg.content, &match?({:text, "Earlier reply."}, &1))
             end)

      queued_request = assert_request(model_id)
      assert List.last(queued_request.messages).content == [{:text, "After continue"}]

      await_turn_complete()

      assert for({:assistant, body} <- Session.messages(session), do: body) == [
               "Earlier reply.",
               "Before stop.",
               "Resumed after stop.",
               "Queued after continue."
             ]
    end

    test "healthy contributed route delivering events to the startup caller mailbox completes with idle timeout enabled",
         ctx do
      model_id = ctx.model_id
      clock = :atomics.new(1, [])

      {:ok, _script} = FixtureInferenceRoute.script(model_id, [{:mailbox, []}])

      session =
        start_route_session(ctx,
          provider_opts: [
            model: "#{ctx.route_id}:#{ctx.model_id}",
            project_root: ctx.dir,
            mcp_enabled?: false,
            model_resolver_opts: [inference_routes: ctx.registry, models: [], providers: []],
            credential_opts: [credentials_reader: fn _path -> {:ok, %{}} end, env: %{}],
            stream_idle_timeout_ms: 1_000,
            stream_idle_clock: {self(), clock}
          ]
        )

      assert :ok = Session.send_prompt(session, "Hello mailbox route")
      assert_receive {:fixture_mailbox_owner, ^model_id, route_owner}
      assert_receive {^clock, :stream_clock_ready, turn}
      assert_request(model_id)
      assert_receive {:fixture_mailbox_waiting, ^model_id, ^route_owner}

      assert advance_session_stream_clock(turn, clock, 800) == 200
      send(route_owner, {:fixture_mailbox_event, route_owner, {:text, "Healthy mailbox reply."}})
      assert_receive {:fixture_mailbox_waiting, ^model_id, ^route_owner}

      assert advance_session_stream_clock(turn, clock, 1_600) == 200
      send(route_owner, {:fixture_mailbox_event, route_owner, {:finish, :stop}})
      assert_receive {:fixture_mailbox_waiting, ^model_id, ^route_owner}
      send(route_owner, {:fixture_mailbox_done, route_owner})

      await_turn_complete()

      assert [_, {:user, "Hello mailbox route"}, {:assistant, "Healthy mailbox reply."}] =
               Session.messages(session)

      assert Minga.Extension.CodeLease.active_leases(source: ctx.source) == []
    end

    test "released claude_bridge declaration via ModelRoutes preserves self-managed stall handling without stall_handling field",
         ctx do
      suffix = System.unique_integer([:positive])
      model_id = "claude_model_#{suffix}"
      models = [FixtureInferenceRoute.model(id: model_id, display_name: "Claude Sonnet")]
      clock = :atomics.new(1, [])

      {:ok, _reporter} =
        InvocationContext.with_source({:extension, :claude_bridge}, fn ->
          InvocationContext.with_extension_version("0.2.2", fn ->
            ModelRoutes.register(
              [
                id: "claude_bridge",
                module: FixtureInferenceRoute,
                display_name: "Claude (subscription)",
                short_name: "Claude",
                setup_action: %{
                  label: "Use Claude subscription (Claude Code)",
                  description: "Sign in with the Claude Code CLI. Minga never sees your login."
                },
                config: [models: models]
              ],
              registry: ctx.registry
            )
          end)
        end)

      {:ok, _script} =
        FixtureInferenceRoute.script(model_id, [
          {:mailbox, []},
          {:events, [{:finish, {:error, :timeout}}]},
          text("Bridge recovered.")
        ])

      session =
        start_route_session(ctx,
          provider_opts: [
            model: "claude_bridge:#{model_id}",
            project_root: ctx.dir,
            mcp_enabled?: false,
            model_resolver_opts: [inference_routes: ctx.registry, models: [], providers: []],
            credential_opts: [credentials_reader: fn _path -> {:ok, %{}} end, env: %{}],
            max_retries: 3,
            retry_base_delay_ms: 1,
            stream_idle_timeout_ms: 1_000,
            stream_idle_clock: {self(), clock}
          ]
        )

      assert :ok = Session.send_prompt(session, "Buffered bridge turn")
      assert_receive {:fixture_mailbox_owner, ^model_id, route_owner}
      assert_receive {^clock, :stream_clock_ready, turn1}
      assert_request(model_id)
      assert_receive {:fixture_mailbox_waiting, ^model_id, ^route_owner}
      assert advance_session_stream_clock(turn1, clock, 5_000) == :infinity

      send(route_owner, {:fixture_mailbox_event, route_owner, {:text, "Bridge live reply."}})
      assert_receive {:fixture_mailbox_waiting, ^model_id, ^route_owner}
      send(route_owner, {:fixture_mailbox_event, route_owner, {:finish, :stop}})
      assert_receive {:fixture_mailbox_waiting, ^model_id, ^route_owner}
      send(route_owner, {:fixture_mailbox_done, route_owner})
      await_turn_complete()

      assert :ok = Session.send_prompt(session, "Stalled bridge turn")
      assert_request(model_id)

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{
                         kind: :retry,
                         action_label: "Retry",
                         offer: offer,
                         message_id: msg_id
                       }}}

      await_failed_turn_settled(session)

      assert {^msg_id, {:system, error_text, :error}} =
               List.keyfind(Session.messages_with_ids(session), msg_id, 0)

      assert error_text =~ "Claude (subscription)"
      assert error_text =~ "claude_bridge"
      assert error_text =~ "timed out"
      refute_received {:fixture_route_request, ^model_id, _}

      assert :ok = Session.retry_send_error(session, offer, msg_id)
      assert_request(model_id)
      await_turn_complete()

      assert {:assistant, "Bridge recovered."} in Session.messages(session)
    end

    test "older claude_bridge 0.2.1 omitting stall_handling keeps host idle watchdog active",
         ctx do
      suffix = System.unique_integer([:positive])
      model_id = "claude_021_#{suffix}"
      models = [FixtureInferenceRoute.model(id: model_id, display_name: "Claude Sonnet")]
      clock = :atomics.new(1, [])

      {:ok, _reporter} =
        InvocationContext.with_source({:extension, :claude_bridge}, fn ->
          InvocationContext.with_extension_version("0.2.1", fn ->
            ModelRoutes.register(
              [
                id: "claude_bridge_021",
                module: FixtureInferenceRoute,
                display_name: "Claude (subscription)",
                short_name: "Claude",
                config: [models: models]
              ],
              registry: ctx.registry
            )
          end)
        end)

      {:ok, _script} =
        FixtureInferenceRoute.script(model_id, [
          {:block_after, []},
          text("Recovered 0.2.1 reply.")
        ])

      session =
        start_route_session(ctx,
          provider_opts: [
            model: "claude_bridge_021:#{model_id}",
            project_root: ctx.dir,
            mcp_enabled?: false,
            model_resolver_opts: [inference_routes: ctx.registry, models: [], providers: []],
            credential_opts: [credentials_reader: fn _path -> {:ok, %{}} end, env: %{}],
            max_retries: 3,
            retry_base_delay_ms: 1,
            stream_idle_timeout_ms: 1_000,
            stream_idle_clock: {self(), clock}
          ]
        )

      assert :ok = Session.send_prompt(session, "Silent 0.2.1 bridge turn")
      assert_receive {^clock, :stream_clock_ready, turn}
      assert_request(model_id)
      assert_receive {:fixture_route_blocked, ^model_id}

      assert advance_session_stream_clock(turn, clock, 1_000) == :expired
      assert_receive {:fixture_route_cancelled, ^model_id}

      assert_receive {:agent_event, ^session,
                      {:send_error_recovery_changed,
                       %SendErrorRecovery{
                         kind: :retry,
                         action_label: "Retry",
                         offer: offer,
                         message_id: msg_id
                       }}}

      await_failed_turn_settled(session)

      assert {^msg_id, {:system, error_text, :error}} =
               List.keyfind(Session.messages_with_ids(session), msg_id, 0)

      assert error_text =~ "Claude (subscription)"
      assert error_text =~ "claude_bridge_021"
      assert error_text =~ "stalled without progress for 1s"

      assert :ok = Session.retry_send_error(session, offer, msg_id)
      assert_receive {^clock, :stream_clock_ready, _retry_turn}
      assert_request(model_id)
      await_turn_complete()

      assert {:assistant, "Recovered 0.2.1 reply."} in Session.messages(session)
    end
  end

  defp register_self_managed_route(ctx) do
    suffix = System.unique_integer([:positive])
    route_id = "selfmanaged#{suffix}"
    model_id = "selfmodel#{suffix}"

    models = [FixtureInferenceRoute.model(id: model_id, display_name: "Fixture Model")]

    {:ok, _reporter} =
      InvocationContext.with_source(ctx.source, fn ->
        ModelRoutes.register(
          [
            id: route_id,
            module: FixtureInferenceRoute,
            display_name: "Fixture (subscription)",
            short_name: "Claude",
            stall_handling: :route,
            config: [models: models]
          ],
          registry: ctx.registry
        )
      end)

    %{ctx | route_id: route_id, model_id: model_id}
  end

  defp finish_mailbox_route(model_id, route_owner, finish_event) do
    send(route_owner, {:fixture_mailbox_event, route_owner, finish_event})
    assert_receive {:fixture_mailbox_waiting, ^model_id, ^route_owner}
    send(route_owner, {:fixture_mailbox_done, route_owner})
    :ok
  end

  defp await_failed_turn_settled(session) do
    # Synchronize with Native so retire_turn has sent both Event.Error and Event.AgentEnd,
    # then confirm through Session's public query that the turn has left :active.
    Call.state(Session.get_provider(session))
    refute Session.active?(session)
  end

  defp advance_session_stream_clock(consumer, clock, now) do
    :atomics.put(clock, 1, now)
    ack = make_ref()
    send(consumer, {:advance_stream_clock, self(), now, ack})
    assert_receive {^ack, :stream_clock_advanced, next}
    next
  end

  defp model_change_request(:set_model, ctx),
    do: {:set_model, "#{ctx.route_id}:#{ctx.second_model_id}"}

  defp model_change_request(:cycle_model, _ctx), do: :cycle_model

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
