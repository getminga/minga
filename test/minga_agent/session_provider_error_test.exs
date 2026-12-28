defmodule MingaAgent.SessionProviderErrorTest do
  use Minga.Test.SessionCase, async: true

  # Completion includes durable checkpoints and shared filesystem waits, not a five-second event SLA.
  @durable_workflow_timeout 30_000
  alias Minga.Config.Options
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.InferenceRouteRegistry.UsageLimits
  alias MingaAgent.ModelCandidate
  alias MingaAgent.ModelDiscovery
  alias MingaAgent.ModelSelection.Credential.OAuth
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target
  alias MingaAgent.UsageLimit

  describe "MCP crash handling" do
    test "adds a system message and can still run a builtin tool" do
      dir = Minga.Test.TempDir.create!()
      test_pid = self()
      call_count = :counters.new(1, [:atomics])
      oauth_path = Path.join(dir, "credentials/oauth.json")

      assert :ok =
               MingaAgent.OAuth.write_oauth_file(
                 %{
                   access: "fixture-access",
                   refresh: "fixture-refresh",
                   account_id: "fixture-account",
                   expires: System.system_time(:millisecond) + 3_600_000
                 },
                 oauth_path
               )

      credential_opts = [
        config_dir: Path.join(dir, "credentials"),
        env: %{},
        oauth_path: oauth_path
      ]

      resolver_opts =
        MingaAgent.Test.ModelSelectionFixture.resolver_opts(model_id: "gpt-6.1-sol")
        |> Keyword.delete(:credential_snapshot)

      # Keep recovery and builtin effect admission on this case's own durability queue.
      event_log =
        start_supervised!(
          {MingaAgent.EventLog,
           name: nil,
           db_dir: Path.join(dir, "events"),
           retention_sweep?: false,
           health_check: :none}
        )

      suffix = System.unique_integer([:positive])

      artifact_opts = [
        name: nil,
        root: Path.join(dir, "artifacts"),
        quota: Module.concat(__MODULE__, "RecoveryArtifactQuota#{suffix}"),
        registry: Module.concat(__MODULE__, "RecoveryArtifactRegistry#{suffix}"),
        store_supervisor: Module.concat(__MODULE__, "RecoveryArtifactStores#{suffix}")
      ]

      start_supervised!({MingaAgent.ArtifactSupervisor, artifact_opts})
      {:ok, artifact_runtime} = MingaAgent.ArtifactSupervisor.runtime(artifact_opts)

      llm_client = fn _model, messages, opts ->
        with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, opts) do
          count = :counters.get(call_count, 1)
          :counters.add(call_count, 1, 1)
          send(test_pid, {:session_mcp_tools, count, Enum.map(opts[:tools], & &1.name)})

          chunks =
            case count do
              0 ->
                [
                  ReqLLM.StreamChunk.tool_call("list_mcp_tools", %{}, %{id: "tc_list", index: 0}),
                  ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
                ]

              1 ->
                [
                  ReqLLM.StreamChunk.text("listed"),
                  ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
                ]

              2 ->
                [
                  ReqLLM.StreamChunk.tool_call("builtin_echo", %{}, %{id: "tc_builtin", index: 0}),
                  ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
                ]

              _done ->
                [
                  ReqLLM.StreamChunk.text("still works"),
                  ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
                ]
            end

          # Only successful enumeration signals exhaustion; cancellation must not satisfy the wait.
          stream =
            Stream.transform(
              chunks,
              fn -> count end,
              fn chunk, call -> {[chunk], call} end,
              fn call ->
                send(test_pid, {:mcp_response_stream_exhausted, call})
                {[], call}
              end,
              fn _call -> :ok end
            )

          mcp_session_stream(stream)
        end
      end

      options_server = start_supervised!({Options, name: nil})
      assert {:ok, :destructive} = Options.set(options_server, :agent_tool_approval, :destructive)

      session =
        start_test_session(
          options_server: options_server,
          persist?: true,
          session_store_dir: Path.join(dir, "sessions"),
          event_log_server: event_log,
          artifact_runtime: artifact_runtime,
          provider: Native,
          credentials_snapshot_fn: fn -> MingaAgent.Credentials.snapshot(credential_opts) end,
          provider_opts: [
            model: "openai:gpt-6.1-sol",
            project_root: dir,
            tools: [mcp_session_builtin_tool()],
            config: %MingaAgent.Config{
              tool_approval: :destructive,
              mcp_servers: [%ServerConfig{name: "Local Tools", command: "ignored"}]
            },
            model_resolver_opts: resolver_opts,
            credential_opts: credential_opts,
            mcp_enabled?: true,
            mcp_transport: FakeTransport,
            mcp_transport_opts: [
              tools: [%{"name" => "echo-text", "inputSchema" => %{"type" => "object"}}],
              test_pid: self()
            ],
            llm_client: llm_client
          ]
        )

      Session.subscribe(session)
      _provider = Session.get_provider(session)

      assert :ok = Session.send_prompt(session, "discover mcp", :infinity)

      assert_receive {:agent_event, ^session,
                      {:approval_pending,
                       %Public{target: %Target{} = target, name: "list_mcp_tools"}}}

      assert :ok = Session.respond_to_approval(session, target, :approve)
      assert_receive {:mcp_transport_started, "Local Tools", transport}
      await_durable_mcp_turn(session, "list_mcp_tools", 1, "MCP discovery")

      FakeTransport.crash(transport)

      assert_receive {:agent_event, ^session, {:error, message}}
      assert message =~ "MCP server Local Tools stopped"
      assert Enum.any?(Session.messages(session), &match?({:system, _text, :error}, &1))
      assert_receive {:agent_event, ^session, {:status_changed, :error}}

      assert :ok = Session.send_prompt(session, "continue", :infinity)
      await_durable_mcp_turn(session, "builtin_echo", 3, "builtin recovery")
      assert_receive {:session_mcp_tools, 2, tool_names}
      assert "builtin_echo" in tool_names
      assert "list_mcp_tools" in tool_names
      assert "call_mcp_tool" in tool_names
      refute "mcp_local_tools__echo_text" in tool_names

      assert Enum.any?(Session.messages(session), fn
               {:tool_call,
                %{name: "builtin_echo", status: :complete, is_error: false, result: "builtin ok"}} ->
                 true

               _ ->
                 false
             end)
    end
  end

  describe "failed turn error messages" do
    test "a provider stream failure adds one error message" do
      dir = Minga.Test.TempDir.create!()
      session = start_failing_native_session(dir, fn _count -> {:error, :stream_failed} end)

      assert :ok = Session.send_prompt(session, "fail", :infinity)
      message = await_failed_turn(session)

      assert error_messages(session) == [message]
    end

    test "a provider stream failure after a tool-call group adds one error message" do
      dir = Minga.Test.TempDir.create!()
      File.write!(Path.join(dir, "test.txt"), "file contents")

      session =
        start_failing_native_session(dir, fn
          0 ->
            build_stream_response([
              ReqLLM.StreamChunk.tool_call("read_file", %{"path" => "test.txt"}, %{
                id: "tc_read",
                index: 0
              }),
              ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
            ])

          _after_tool ->
            {:error, :stream_failed}
        end)

      assert :ok = Session.set_tool_trust(session, "read_file", :turn)
      assert :ok = Session.send_prompt(session, "read then fail", :infinity)
      message = await_failed_turn(session)

      messages = Session.messages(session)

      assert Enum.any?(messages, fn
               {:system, "Interrupted tool-call group reconciled without replay" <> _, _level} ->
                 true

               _other ->
                 false
             end)

      assert error_messages(session) == [message]
    end
  end

  describe "hosted request admission" do
    test "an oversized next-round request is refused before transport and keeps the completed tool result" do
      dir = Minga.Test.TempDir.create!()
      File.write!(Path.join(dir, "test.txt"), "file contents")
      {listener, port} = loopback_listener()

      [model] = ModelSelectionFixture.resolver_opts(model_id: "gpt-6.1-sol")[:models]
      model = %{model | limits: %{"context" => 8_192, "input" => nil, "output" => 512}}

      # The prompt alone exceeds the fixture model's context, so compaction cannot make it fit.
      oversized = String.duplicate("word ", 10_000)

      respond = fn
        0, _model, _messages, opts ->
          # Admit round 0 with a compact body so round 1 hits the gate on the oversized prompt.
          with :ok <-
                 Minga.Test.SessionCase.admit_mock_request!(
                   [%{role: :user, content: "round-0"}],
                   opts
                 ) do
            build_stream_response([
              ReqLLM.StreamChunk.tool_call("read_file", %{"path" => "test.txt"}, %{
                id: "tc_read",
                index: 0
              }),
              ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
            ])
          end

        _next_round, model, messages, opts ->
          # The real ReqLLM build and Minga's on_finch_request gate; transport would reach the listener.
          opts = Keyword.merge(opts, base_url: "http://127.0.0.1:#{port}", api_key: "sk-test")
          ReqLLM.stream_text(model, messages, opts)
      end

      session = start_failing_native_session(dir, respond, [], models: [model])

      assert :ok = Session.set_tool_trust(session, "read_file", :turn)
      assert :ok = Session.send_prompt(session, oversized, :infinity)
      message = await_failed_turn(session)

      assert message =~ "Compaction cannot shrink a single item"
      assert message =~ "The saved history was retained"
      refute_received {:loopback_connection, ^listener}

      # The completed tool result was durably accepted before the refused call and is still in the conversation.
      assert [result] =
               for(
                 {:tool_call, %{id: "tc_read"} = call} <- Session.messages(session),
                 do: call.result
               )

      assert result =~ "file contents"
    end
  end

  # Reports any connection, so a test can prove a refused request was never sent.
  @spec loopback_listener() :: {port(), :inet.port_number()}
  defp loopback_listener do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    test = self()

    spawn_link(fn ->
      case :gen_tcp.accept(listener) do
        {:ok, _socket} -> send(test, {:loopback_connection, listener})
        {:error, _closed} -> :ok
      end
    end)

    on_exit(fn -> :gen_tcp.close(listener) end)
    {listener, port}
  end

  describe "subscription usage limits" do
    # The 429 ChatGPT Pro returned on 2026-11-23 when its weekly limit was reached, as ReqLLM reports
    # it. Only the reset moves, so the limit is still in force whenever this test runs.
    defp usage_limit_error(%DateTime{} = resets_at) do
      ReqLLM.Error.API.Request.exception(
        reason: "The usage limit has been reached",
        status: 429,
        response_body: %{
          "eligible_promo" => nil,
          "limit_window_minutes" => 10_080,
          "message" => "The usage limit has been reached",
          "plan_type" => "pro",
          "resets_at" => DateTime.to_unix(resets_at),
          "resets_in_seconds" => 172_541,
          "type" => "usage_limit_reached"
        },
        provider_code: "usage_limit_reached",
        retryable: true
      )
    end

    test "a usage limit names its plan and reset, is not retried or followed by queued input, and marks the route in every session until a request succeeds" do
      dir = Minga.Test.TempDir.create!()
      test_pid = self()
      resets_at = DateTime.utc_now() |> DateTime.add(2 * 86_400) |> DateTime.truncate(:second)

      # Both sessions share one route registry, as every session in the editor does.
      registry = :"usage_limit_routes_#{System.unique_integer([:positive])}"
      start_supervised!({MingaAgent.InferenceRouteRegistry, name: registry})

      # The ChatGPT account lists the model, so /model can show its route.
      inventory = fn conn ->
        Req.Test.json(conn, %{"models" => [%{"slug" => "gpt-6.1-sol", "visibility" => "list"}]})
      end

      session =
        start_failing_native_session(
          Path.join(dir, "limited"),
          fn
            0 ->
              send(test_pid, {:usage_limit_request, 0, self()})

              receive do
                :respond -> {:error, usage_limit_error(resets_at)}
              end

            count ->
              send(test_pid, {:usage_limit_request, count, self()})
              build_stream_response([ReqLLM.StreamChunk.text("unexpected")])
          end,
          [plug: inventory],
          inference_routes: registry
        )

      # Another session signed in to the same ChatGPT account.
      other =
        start_failing_native_session(
          Path.join(dir, "other"),
          fn count ->
            send(test_pid, {:other_request, count})

            build_stream_response([
              ReqLLM.StreamChunk.text("back again"),
              ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
            ])
          end,
          [plug: inventory],
          inference_routes: registry
        )

      assert :ok = Session.send_prompt(session, "hello", :infinity)
      assert_receive {:usage_limit_request, 0, request}, @durable_workflow_timeout
      assert {:queued, :follow_up} = Session.queue_follow_up(session, "after the limit")
      send(request, :respond)

      message = await_failed_turn(session)

      assert message =~
               ~r/\AYour ChatGPT Pro usage limit is reached\. It resets \w{3}, \w{3} \d{1,2} at \d{1,2}:\d{2} (AM|PM)\. Choose another model with \/model to continue now\.\z/

      assert_received {:agent_event, ^session, {:model_limit_reached, ^message}}
      assert error_messages(session) == [message]

      # Neither an in-turn retry nor the queued follow-up reaches the provider.
      refute_received {:usage_limit_request, _count, _request}
      assert {[], ["after the limit"]} = Session.get_queued_messages(session)

      # /model in either session lists the route as limit-reached until the reset passes or a
      # request succeeds.
      for owner <- [session, other] do
        assert {:ok, candidates, _notice, _validity} = Session.discover_available_models(owner)
        assert [limited] = remote_candidates(candidates)

        assert %MingaAgent.UsageLimit{
                 service: "ChatGPT",
                 plan: "pro",
                 window_minutes: 10_080,
                 resets_at: ^resets_at
               } = limited.usage_limit
      end

      # A later request that succeeds on the route, from any session, lifts the limit for both.
      assert :ok = Session.send_prompt(other, "try again", :infinity)
      assert_receive {:other_request, 0}, @durable_workflow_timeout
      assert_receive {:agent_event, ^other, {:status_changed, :idle}}, @durable_workflow_timeout

      for owner <- [session, other] do
        assert {:ok, candidates, _notice, _validity} = Session.discover_available_models(owner)
        assert [lifted] = remote_candidates(candidates)
        assert lifted.usage_limit == nil
      end
    end

    test "turn outcomes wait for the shared route revision, in both directions" do
      dir = Minga.Test.TempDir.create!()
      parent = self()
      resets_at = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second)
      registry = :"ordered_usage_routes_#{System.unique_integer([:positive])}"
      registry_pid = start_supervised!({InferenceRouteRegistry, name: registry})

      inventory = fn conn ->
        Req.Test.json(conn, %{"models" => [%{"slug" => "gpt-6.1-sol", "visibility" => "list"}]})
      end

      limited =
        start_failing_native_session(
          Path.join(dir, "limited"),
          fn _ ->
            send(parent, {:limited_request, self()})

            receive do
              :respond -> {:error, usage_limit_error(resets_at)}
            end
          end,
          [plug: inventory],
          inference_routes: registry
        )

      recovered =
        start_failing_native_session(
          Path.join(dir, "recovered"),
          fn _ ->
            send(parent, {:recovery_request, self()})

            receive do
              :respond ->
                build_stream_response([
                  ReqLLM.StreamChunk.text("back again"),
                  ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
                ])
            end
          end,
          [plug: inventory],
          inference_routes: registry
        )

      # Same provider, different account: neither of these turn outcomes may change its limit.
      unrelated =
        ModelSelectionFixture.selection(
          request_provider: :openai_codex,
          credential: OAuth.new("different-account", Path.join(dir, "unrelated.json"))
        )

      unrelated_limit = UsageLimit.unknown("ChatGPT")
      :ok = InferenceRouteRegistry.usage_limit_observed(registry, unrelated, unrelated_limit)

      owners = [limited, recovered]
      before_observation = discovery_tokens(owners, nil)
      revision = InferenceRouteRegistry.discovery_revision(registry)
      before = InferenceRouteRegistry.revision_value(revision)
      assert :ok = Session.send_prompt(limited, "hello", :infinity)
      assert_receive {:limited_request, request}, @durable_workflow_timeout
      selection = Session.model_selection(limited)

      limit = %UsageLimit{
        service: "ChatGPT",
        plan: "pro",
        window_minutes: 10_080,
        resets_at: resets_at
      }

      hold_usage_commit(registry_pid, limited, request, {:usage_limit_observed, selection, limit})

      assert_receive {:agent_event, ^limited, {:error, _message}}, @durable_workflow_timeout
      assert InferenceRouteRegistry.revision_value(revision) == before + 1
      refute_old_discovery(before_observation)
      before_lift = discovery_tokens(owners, limit)
      assert_unrelated_limit(registry, unrelated, unrelated_limit)

      assert :ok = Session.send_prompt(recovered, "try again", :infinity)
      assert_receive {:recovery_request, request}, @durable_workflow_timeout
      selection = Session.model_selection(recovered)

      hold_usage_commit(registry_pid, recovered, request, {:usage_limit_lifted, selection})

      assert_receive {:agent_event, ^recovered, {:status_changed, :idle}},
                     @durable_workflow_timeout

      assert InferenceRouteRegistry.revision_value(revision) == before + 2
      refute_old_discovery(before_lift)
      discovery_tokens(owners, nil)
      assert_unrelated_limit(registry, unrelated, unrelated_limit)
    end

    test "losing the registry during a request does not lose the terminal provider outcome" do
      dir = Minga.Test.TempDir.create!()
      parent = self()
      registry = :"lost_usage_routes_#{System.unique_integer([:positive])}"
      start_supervised!({InferenceRouteRegistry, name: registry})
      resets_at = DateTime.add(DateTime.utc_now(), 86_400)

      sessions =
        for outcome <- [:error, :idle] do
          session =
            start_failing_native_session(
              Path.join(dir, Atom.to_string(outcome)),
              fn _ ->
                send(parent, {outcome, self()})

                receive do
                  :respond ->
                    case outcome do
                      :error ->
                        {:error, usage_limit_error(resets_at)}

                      :idle ->
                        build_stream_response([
                          ReqLLM.StreamChunk.text("done"),
                          ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
                        ])
                    end
                end
              end,
              [],
              inference_routes: registry
            )

          assert :ok = Session.send_prompt(session, "hello", :infinity)
          assert_receive {^outcome, request}, @durable_workflow_timeout
          {session, outcome, request}
        end

      :ok = stop_supervised(registry)

      for {session, outcome, request} <- sessions do
        send(request, :respond)

        assert_receive {:agent_event, ^session, {:status_changed, ^outcome}},
                       @durable_workflow_timeout

        assert Session.status(session) == outcome
      end
    end
  end

  # Hold the owner until the Session attempts its write, forcing the old reverse ordering.
  # Matching the call rather than a cast proves there is an acknowledgement to wait for.
  defp hold_usage_commit(registry, session, request, mutation) do
    :ok = :sys.suspend(registry)
    :erlang.trace(session, true, [:send])

    try do
      send(request, :respond)

      assert_receive {:trace, ^session, :send, message, ^registry}
                     when (tuple_size(message) == 2 and elem(message, 1) == mutation) or
                            (tuple_size(message) == 3 and elem(message, 2) == mutation),
                     @durable_workflow_timeout

      assert {:"$gen_call", _, ^mutation} = message
      refute_received {:agent_event, ^session, {:error, _}}
      refute_received {:agent_event, ^session, {:status_changed, :error}}
      refute_received {:agent_event, ^session, {:status_changed, :idle}}
    after
      :erlang.trace(session, false, [:send])
      :ok = :sys.resume(registry)
    end
  end

  defp discovery_tokens(owners, limit) do
    for owner <- owners do
      assert {:ok, candidates, _notice, token} = Session.discover_available_models(owner)
      assert [candidate] = remote_candidates(candidates)
      assert candidate.usage_limit == limit
      assert ModelDiscovery.current?(owner, token)
      {owner, token}
    end
  end

  defp refute_old_discovery(tokens) do
    for {owner, token} <- tokens, do: refute(ModelDiscovery.current?(owner, token))
  end

  defp assert_unrelated_limit(registry, selection, limit) do
    candidates = [ModelCandidate.new(selection, [], nil)]
    usage = InferenceRouteRegistry.usage_limits(registry)
    assert [%{usage_limit: ^limit}] = UsageLimits.annotate(usage, candidates, DateTime.utc_now())
  end

  describe "provider error presentation" do
    test "provider errors preserve running tools until matching completion" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "run command")
      send_provider_event(session, %Event.AgentStart{})

      send_provider_event(session, %Event.ToolStart{
        tool_call_id: "tc-running",
        name: "shell",
        args: %{"command" => "sleep 10"}
      })

      send_provider_event(session, %Event.Error{
        kind: :provider_error,
        provider: "test",
        message: "hook rejected"
      })

      assert Session.status(session) == :error
      assert Session.editor_snapshot(session).active_tool_name == "shell"

      send_provider_event(session, %Event.ToolEnd{
        tool_call_id: "tc-running",
        name: "shell",
        outcome: :error,
        result: "blocked by hook",
        is_error: true
      })

      assert_receive {:agent_event, ^session,
                      {:tool_ended,
                       %Event.ToolEnd{name: "shell", result: "blocked by hook", outcome: :error}}}

      assert {:tool_call, %{status: :error, result: "blocked by hook", is_error: true}} =
               Enum.find(Session.messages(session), &match?({:tool_call, _}, &1))

      assert Session.editor_snapshot(session).active_tool_name == nil
    end

    test "provider errors reject approval requests that arrive after failure" do
      session =
        start_subscribed_session(
          Minga.Test.SessionContinuationProvider,
          test_pid: self()
        )

      assert :ok = Session.send_prompt(session, "start a turn", :infinity)
      assert_receive {:continuation_request, _request}

      send_provider_event(session, %Event.Error{
        kind: :provider_error,
        provider: "test",
        message: "crashed"
      })

      send_provider_event(session, %Event.ToolApproval{
        tool_call_id: "tc-late",
        name: "shell",
        args: %{"command" => "pwd"},
        reply_to: self()
      })

      assert_receive {:tool_approval_response, "tc-late", :reject}
    end

    test "repeated structured provider errors append one transcript row" do
      session = start_subscribed_session()
      event = %Event.Error{kind: :rate_limited, provider: "anthropic", message: "rate limited"}

      send_provider_event(session, event)
      send_provider_event(session, event)

      expected = "The model provider is rate limiting requests. Wait a moment, then try again."

      assert Enum.count(Session.messages(session), fn
               {:system, text, :error} -> text == expected
               _ -> false
             end) == 1
    end
  end

  @spec await_durable_mcp_turn(GenServer.server(), String.t(), non_neg_integer(), String.t()) ::
          :ok
  defp await_durable_mcp_turn(session, tool_name, response_call, phase) do
    receive do
      {:agent_event, ^session,
       {:tool_ended, %Event.ToolEnd{name: ^tool_name, outcome: :complete}}} ->
        :ok

      {:agent_event, ^session,
       {:tool_ended, %Event.ToolEnd{name: ^tool_name, result: result, outcome: status}}} ->
        flunk("#{phase} tool ended with #{inspect(status)}: #{inspect(result)}")

      {:agent_event, ^session, {:approval_pending, approval}} ->
        flunk("#{phase} unexpectedly needs approval: #{inspect(approval)}")

      {:agent_event, ^session, {:error, message}} ->
        flunk("#{phase} failed before its tool completed: #{message}")

      {:agent_event, ^session, {:status_changed, :error}} ->
        flunk("#{phase} entered error before its tool completed")
    after
      @durable_workflow_timeout ->
        flunk(
          "#{phase} tool did not complete; mailbox: " <>
            inspect(Process.info(self(), :messages), limit: :infinity)
        )
    end

    # Final-response completion starts after the public tool/persistence completion event.
    receive do
      {:mcp_response_stream_exhausted, ^response_call} ->
        :ok

      {:agent_event, ^session, {:approval_pending, approval}} ->
        flunk("#{phase} unexpectedly needs approval: #{inspect(approval)}")

      {:agent_event, ^session, {:error, message}} ->
        flunk("#{phase} failed before its response stream was exhausted: #{message}")

      {:agent_event, ^session, {:status_changed, :error}} ->
        flunk("#{phase} entered error before its response stream was exhausted")
    after
      @durable_workflow_timeout ->
        flunk(
          "#{phase} response stream was not exhausted; mailbox: " <>
            inspect(Process.info(self(), :messages), limit: :infinity)
        )
    end

    receive do
      {:agent_event, ^session, {:resumable_boundary, _revision}} ->
        :ok

      {:agent_event, ^session, {:approval_pending, approval}} ->
        flunk("#{phase} unexpectedly needs approval: #{inspect(approval)}")

      {:agent_event, ^session, {:error, message}} ->
        flunk("#{phase} failed before durable completion: #{message}")

      {:agent_event, ^session, {:status_changed, :error}} ->
        flunk("#{phase} entered error before durable completion")
    after
      @durable_workflow_timeout ->
        flunk(
          "#{phase} did not publish a durable boundary; mailbox: " <>
            inspect(Process.info(self(), :messages), limit: :infinity)
        )
    end

    receive do
      {:agent_event, ^session, {:status_changed, :idle}} ->
        :ok

      {:agent_event, ^session, {:approval_pending, approval}} ->
        flunk("#{phase} unexpectedly needs approval: #{inspect(approval)}")

      {:agent_event, ^session, {:error, message}} ->
        flunk("#{phase} failed after its durable boundary: #{message}")

      {:agent_event, ^session, {:status_changed, :error}} ->
        flunk("#{phase} entered error after its durable boundary")
    after
      @durable_workflow_timeout ->
        flunk(
          "#{phase} did not become idle after its durable boundary; mailbox: " <>
            inspect(Process.info(self(), :messages), limit: :infinity)
        )
    end
  end

  @spec start_failing_native_session(
          Path.t(),
          (non_neg_integer() -> term()),
          keyword(),
          keyword()
        ) :: pid()
  defp start_failing_native_session(
         dir,
         respond,
         extra_credential_opts \\ [],
         extra_resolver_opts \\ []
       ) do
    call_count = :counters.new(1, [:atomics])
    oauth_path = Path.join(dir, "credentials/oauth.json")

    assert :ok =
             MingaAgent.OAuth.write_oauth_file(
               %{
                 access: "fixture-access",
                 refresh: "fixture-refresh",
                 account_id: "fixture-account",
                 expires: System.system_time(:millisecond) + 3_600_000
               },
               oauth_path
             )

    credential_opts =
      [
        config_dir: Path.join(dir, "credentials"),
        env: %{},
        oauth_path: oauth_path
      ] ++ extra_credential_opts

    resolver_opts =
      MingaAgent.Test.ModelSelectionFixture.resolver_opts(model_id: "gpt-6.1-sol")
      |> Keyword.delete(:credential_snapshot)
      |> Keyword.merge(extra_resolver_opts)

    suffix = System.unique_integer([:positive])

    # Keep tool-effect admission on this case's own durability queue.
    event_log =
      start_supervised!(
        {MingaAgent.EventLog,
         name: nil, db_dir: Path.join(dir, "events"), retention_sweep?: false, health_check: :none},
        id: {:failed_turn_event_log, suffix}
      )

    artifact_opts = [
      name: nil,
      root: Path.join(dir, "artifacts"),
      quota: Module.concat(__MODULE__, "FailedTurnArtifactQuota#{suffix}"),
      registry: Module.concat(__MODULE__, "FailedTurnArtifactRegistry#{suffix}"),
      store_supervisor: Module.concat(__MODULE__, "FailedTurnArtifactStores#{suffix}")
    ]

    start_supervised!({MingaAgent.ArtifactSupervisor, artifact_opts},
      id: {:failed_turn_artifacts, suffix}
    )

    {:ok, artifact_runtime} = MingaAgent.ArtifactSupervisor.runtime(artifact_opts)

    llm_client = fn model, messages, opts ->
      count = :counters.get(call_count, 1)
      :counters.add(call_count, 1, 1)

      # A four-argument responder also receives the prepared SDK call, so it can run the real ReqLLM build.
      dispatch_mock_responder(respond, count, model, messages, opts)
    end

    session =
      start_test_session(
        provider: Native,
        persist?: true,
        session_store_dir: Path.join(dir, "sessions"),
        event_log_server: event_log,
        artifact_runtime: artifact_runtime,
        credentials_snapshot_fn: fn -> MingaAgent.Credentials.snapshot(credential_opts) end,
        provider_opts: [
          model: "openai:gpt-6.1-sol",
          model_resolver_opts: resolver_opts,
          credential_opts: credential_opts,
          project_root: dir,
          llm_client: llm_client,
          tools: MingaAgent.Tools.all(project_root: dir),
          config: agent_config([])
        ]
      )

    assert :ok = Session.subscribe(session)
    session
  end

  @spec await_failed_turn(pid()) :: String.t()
  defp await_failed_turn(session) do
    assert_receive {:agent_event, ^session, {:error, message}}, @durable_workflow_timeout

    # The error event and the turn's completion each announce the error status. Wait for both so the
    # transcript includes everything completion writes.
    assert_receive {:agent_event, ^session, {:status_changed, :error}}, @durable_workflow_timeout
    assert_receive {:agent_event, ^session, {:status_changed, :error}}, @durable_workflow_timeout

    # The reply follows every broadcast completion sent, so a second failure report would already be here.
    assert Session.status(session) == :error
    refute_received {:agent_event, ^session, {:error, _duplicate}}
    message
  end

  @spec error_messages(pid()) :: [String.t()]
  defp error_messages(session) do
    for {:system, text, :error} <- Session.messages(session), do: text
  end

  # A Mac with the Apple Intelligence helper built also discovers the local on-device
  # route; these assertions are about the stubbed remote route only.
  defp remote_candidates(candidates),
    do: Enum.reject(candidates, &(&1.selection.route.request_provider == :apple))

  defp dispatch_mock_responder(respond, count, model, messages, opts)
       when is_function(respond, 4) do
    respond.(count, model, messages, opts)
  end

  defp dispatch_mock_responder(respond, count, _model, messages, opts) do
    with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, opts),
         do: respond.(count)
  end
end
