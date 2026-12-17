defmodule MingaAgent.SessionBlockedSaveTest do
  use Minga.Test.SessionCase, async: true

  alias Minga.Test.Call
  alias MingaAgent.Tool.Spec, as: ToolSpec

  # Issue #5866. A debounced save that comes due while a tool checkpoint blocks saving
  # must not keep the save lock, so the next synchronous commit still works.
  test "a debounced save that comes due after a tool storage failure leaves later commits working" do
    dir = Minga.Test.TempDir.create!()
    test_pid = self()

    gate = fn name ->
      ToolSpec.new!(
        name: name,
        description: "Waits for the test",
        parameter_schema: %{"type" => "object", "properties" => %{}},
        effect: :read_only,
        callback: fn _args ->
          send(test_pid, {:gate, name, self()})

          receive do
            {:release, action} -> action.()
          end
        end
      )
    end

    session =
      start_native_session(dir, [gate.("gate_a"), gate.("gate_b"), gate.("gate_c")], fn
        0 ->
          build_stream_response([
            ReqLLM.StreamChunk.tool_call("gate_a", %{}, %{id: "tc_a", index: 0}),
            ReqLLM.StreamChunk.tool_call("gate_b", %{}, %{id: "tc_b", index: 1}),
            ReqLLM.StreamChunk.tool_call("gate_c", %{}, %{id: "tc_c", index: 2}),
            ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
          ])

        _after_tools ->
          build_stream_response([
            ReqLLM.StreamChunk.text("done"),
            ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
          ])
      end)

    assert :ok = Session.send_prompt(session, "run three reads", :infinity)

    assert_receive {:gate, "gate_a", worker_a}
    assert_receive {:gate, "gate_b", _worker_b}
    assert_receive {:gate, "gate_c", worker_c}

    # C finishes normally. Its ToolEnd changes the transcript, which installs the debounce timer.
    send(worker_c, {:release, fn -> {:ok, "c done"} end})

    assert_receive {:agent_event, ^session, {:tool_ended, %{tool_call_id: "tc_c"}}}

    assert {token, _timer_ref} = Call.state(session).persistence.timer

    # A's output cannot be retained: the artifact store is gone when A returns, so the
    # executor reports `{:tool_storage_failed, ...}` and the Session records the failure.
    {:ok, store} = Session.artifact_store(session)
    store_ref = Process.monitor(store)
    Process.exit(store, :kill)
    assert_receive {:DOWN, ^store_ref, :process, ^store, :killed}

    worker_ref = Process.monitor(worker_a)
    send(worker_a, {:release, fn -> {:ok, "a done"} end})
    assert_receive {:DOWN, ^worker_ref, :process, ^worker_a, _reason}

    state = Call.state(session)

    assert [{:retention_unavailable, _exit}] =
             for(
               {_key, %{failure: failure}} <- state.tool_authority.invocations,
               failure,
               do: failure
             )

    assert {^token, _timer_ref} = state.persistence.timer

    # B is still running, so nothing else touches the transcript before the debounce timer fires.
    send(session, {:save_session, token})
    Call.state(session)

    # The user queues a follow-up while B runs. That is a synchronous durable commit.
    session_ref = Process.monitor(session)
    assert {:queued, _kind} = Session.send_prompt(session, "after the reads")
    refute_received {:DOWN, ^session_ref, :process, ^session, _reason}
  end

  defp start_native_session(dir, tools, respond) do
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

    suffix = System.unique_integer([:positive])

    event_log =
      start_supervised!(
        {MingaAgent.EventLog,
         name: nil, db_dir: Path.join(dir, "events"), retention_sweep?: false, health_check: :none},
        id: {:blocked_save_event_log, suffix}
      )

    artifact_opts = [
      name: nil,
      root: Path.join(dir, "artifacts"),
      quota: Module.concat(__MODULE__, "Quota#{suffix}"),
      registry: Module.concat(__MODULE__, "Registry#{suffix}"),
      store_supervisor: Module.concat(__MODULE__, "Stores#{suffix}")
    ]

    start_supervised!({MingaAgent.ArtifactSupervisor, artifact_opts},
      id: {:blocked_save_artifacts, suffix}
    )

    {:ok, artifact_runtime} = MingaAgent.ArtifactSupervisor.runtime(artifact_opts)

    llm_client = fn _model, messages, opts ->
      count = :counters.get(call_count, 1)
      :counters.add(call_count, 1, 1)

      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, opts),
           do: respond.(count)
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
          tools: tools,
          config: agent_config([])
        ]
      )

    assert :ok = Session.subscribe(session)
    session
  end
end
