defmodule MingaAgent.Session.RemoteWorkerPrefixTest do
  # Mutates the global ConnectionManager singleton briefly to prove Native ignores live cluster topology.
  use MingaAgent.Test.PrefixSessionCase, async: false

  alias Minga.Distribution.ConnectionManager
  alias Minga.Test.Call
  alias MingaAgent.Session
  alias MingaAgent.Session.Continuation
  alias MingaAgent.Session.Outcome
  alias MingaAgent.Session.Prefix
  alias MingaAgent.Session.PrefixStore
  alias MingaAgent.SessionStore
  alias MingaAgent.Subagent.Router
  alias MingaAgent.Tools.ChildAgents
  alias MingaAgent.Tools.Introspection

  @worker_name "basement"
  @worker_node :minga@basement

  @linux_caps %{
    node: @worker_node,
    os: :linux,
    arch: "x86_64",
    schedulers_online: 16,
    toolchains: [:elixir, :git],
    repo_roots: ["/srv/code"],
    repos: [
      %{
        path: "/srv/code/minga",
        basename: "minga",
        remote_url: "github.com/getminga/minga"
      }
    ],
    draining?: false
  }

  setup do
    original = Call.state(ConnectionManager)
    on_exit(fn -> Call.replace_state(ConnectionManager, fn _ -> original end) end)
    :ok
  end

  test "connecting, draining, and disconnecting a remote worker preserves prefix epoch and prompt cache",
       context do
    session = start_session(context, tool_call?: false)
    record = Session.session_id(session)

    # Turn 1: no remote workers connected.
    assert :ok = Session.send_prompt(session, "first turn")
    assert_receive {:transport_request, 1, req1_messages, req1_opts}
    await_idle(session)

    assert {:ok, saved_after_1} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    epoch1 = prefix_ids(saved_after_1)
    system1 = system_text(req1_messages)
    tools1 = Keyword.get(req1_opts, :tools, [])

    refute system1 =~ @worker_name

    # Connect a remote Linux worker between Turn 1 and Turn 2.
    connect_worker(@worker_name, @worker_node, @linux_caps)

    assert [%{server_name: @worker_name, status: :connected}] =
             ConnectionManager.all_worker_capabilities()

    {:ok, runtime_connected} = Introspection.describe_runtime(%{})
    assert runtime_connected =~ "#{@worker_name} (linux, x86_64, 16 CPUs)"
    refute runtime_connected =~ "draining"

    # Turn 2: must continue cleanly with identical system prompt, schemas, and prefix epoch.
    assert :ok = Session.send_prompt(session, "second turn after connect")
    assert_receive {:transport_request, 2, req2_messages, req2_opts}
    await_idle(session)

    assert {:ok, saved_after_2} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert prefix_ids(saved_after_2) == epoch1
    assert system_text(req2_messages) == system1
    assert Keyword.get(req2_opts, :tools, []) == tools1

    # Put the connected worker into drain mode between Turn 2 and Turn 3.
    ConnectionManager.mark_draining(@worker_node)
    await_draining(@worker_name)

    assert [] = ConnectionManager.available_workers(platform: :linux)
    {:ok, runtime_draining} = Introspection.describe_runtime(%{})
    assert runtime_draining =~ "#{@worker_name} (linux, x86_64, 16 CPUs, draining)"

    # Turn 3: must continue cleanly with identical system prompt, schemas, and prefix epoch.
    assert :ok = Session.send_prompt(session, "third turn while draining")
    assert_receive {:transport_request, 3, req3_messages, req3_opts}
    await_idle(session)

    assert {:ok, saved_after_3} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert prefix_ids(saved_after_3) == epoch1
    assert system_text(req3_messages) == system1
    assert Keyword.get(req3_opts, :tools, []) == tools1

    # Disconnect the remote worker between Turn 3 and Turn 4.
    disconnect_worker(@worker_name, @worker_node)

    assert [] =
             Enum.filter(
               ConnectionManager.all_worker_capabilities(),
               &(&1.server_name == @worker_name and &1.status == :connected)
             )

    {:ok, runtime_disconnected} = Introspection.describe_runtime(%{})
    refute runtime_disconnected =~ @worker_name

    # Turn 4: must continue cleanly with identical system prompt, schemas, and prefix epoch.
    assert :ok = Session.send_prompt(session, "fourth turn after disconnect")
    assert_receive {:transport_request, 4, req4_messages, req4_opts}
    await_idle(session)

    assert {:ok, saved_after_4} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert prefix_ids(saved_after_4) == epoch1
    assert system_text(req4_messages) == system1
    assert Keyword.get(req4_opts, :tools, []) == tools1

    # Static task schema must never enumerate live worker names or capabilities.
    task_spec = Enum.find(ChildAgents.specs(), &(&1.name == "task"))
    encoded_schema = JSON.encode!(task_spec.parameter_schema)
    refute encoded_schema =~ @worker_name
    refute encoded_schema =~ "x86_64"
    refute encoded_schema =~ "16 CPUs"
  end

  test "restoring a saved conversation with a pre-#6788 worker-bearing prefix continues without /new",
       context do
    [legacy_line] =
      Router.environment_lines(fn ->
        [
          %{
            server_name: @worker_name,
            node: @worker_node,
            status: :connected,
            capabilities: @linux_caps
          }
        ]
      end)

    # First produce a real saved session record on this project.
    seed_session = start_session(context, tool_call?: false)
    record = Session.session_id(seed_session)

    assert :ok = Session.send_prompt(seed_session, "first")
    assert_receive {:transport_request, 1, seed_messages, _opts}
    await_idle(seed_session)
    stop_supervised!({:session, context.suffix})

    legacy_instructions = insert_legacy_worker_line(system_text(seed_messages), legacy_line)
    legacy_epoch = resave_with_legacy_prefix(context, record, legacy_instructions)

    # Restore into a fresh session with no matching workers connected and send a follow-up.
    restored = start_session(context, tool_call?: false)
    assert :ok = Session.load_session(restored, record)

    assert :ok = Session.send_prompt(restored, "follow up after upgrade")
    assert_receive {:transport_request, 1, follow_up_messages, _opts}
    await_idle(restored)

    assert {:ok, saved_after_follow_up} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert prefix_ids(saved_after_follow_up) == legacy_epoch
    assert system_text(follow_up_messages) == legacy_instructions

    # Also continues after live topology changes mid-conversation.
    connect_worker(@worker_name, @worker_node, %{@linux_caps | draining?: true})
    assert :ok = Session.send_prompt(restored, "another turn while draining")
    assert_receive {:transport_request, 2, third_messages, _opts}
    await_idle(restored)

    assert system_text(third_messages) == legacy_instructions
  end

  test "matches_without_legacy_remote_workers?/2 rejects any extra change beyond the legacy line",
       context do
    [legacy_line] =
      Router.environment_lines(fn ->
        [
          %{
            server_name: @worker_name,
            node: @worker_node,
            status: :connected,
            capabilities: @linux_caps
          }
        ]
      end)

    base =
      "You are Minga.\n\n## Environment\n\n- Project root: #{context.project}\n\n## Guidance\n\nKeep changes minimal."

    legacy = insert_legacy_worker_line(base, legacy_line)

    selection =
      MingaAgent.Test.ModelSelectionFixture.selection(
        request_provider: :openai_codex,
        model_id: "gpt-6.1-sol"
      )

    identity =
      MingaAgent.ModelSelection.replay_identity(
        selection,
        %{kind: :oauth, account_id: "fixture-account", source_id: String.duplicate("a", 64)}
      )

    {:ok, captured} = PrefixStore.candidate(legacy, [], identity)
    {:ok, current} = PrefixStore.candidate(base, [], identity)

    {:ok, changed_root} =
      PrefixStore.candidate(String.replace(base, context.project, "/other"), [], identity)

    {:ok, changed_body} = PrefixStore.candidate(base <> "\nextra", [], identity)

    # Exact upgrade matches (both trailing section and end-of-prompt variants).
    assert Prefix.matches_without_legacy_remote_workers?(captured, current)

    eof_base = "You are Minga.\n\n## Environment\n\n- Project root: #{context.project}"
    eof_legacy = eof_base <> "\n" <> legacy_line
    {:ok, eof_captured} = PrefixStore.candidate(eof_legacy, [], identity)
    {:ok, eof_current} = PrefixStore.candidate(eof_base, [], identity)
    assert Prefix.matches_without_legacy_remote_workers?(eof_captured, eof_current)

    # Any other difference, identical strings, or a forged line outside ## Environment is rejected.
    refute Prefix.matches_without_legacy_remote_workers?(current, current)
    refute Prefix.matches_without_legacy_remote_workers?(current, captured)
    refute Prefix.matches_without_legacy_remote_workers?(captured, changed_root)
    refute Prefix.matches_without_legacy_remote_workers?(captured, changed_body)

    forged = base <> "\n\n" <> legacy_line
    {:ok, forged_captured} = PrefixStore.candidate(forged, [], identity)
    refute Prefix.matches_without_legacy_remote_workers?(forged_captured, current)

    # Continuation rejects mismatched captured/current pairs with portable_context_transition_required.
    {:ok, :applied, initial} = Continuation.change_prefix(Continuation.new(), captured)
    {:ok, request, active} = Continuation.begin_request(initial, "req-1", 1, "first")
    outcome = Outcome.new(request, request.messages ++ [ReqLLM.Context.assistant("ok")])
    {:ok, completed} = Continuation.complete(active, outcome, 2)

    assert {:ok, :unchanged, ^completed} = Continuation.change_prefix(completed, current)

    assert {:error, {:portable_context_transition_required, _}} =
             Continuation.change_prefix(completed, changed_body)
  end

  defp insert_legacy_worker_line(instructions, legacy_line) do
    Regex.replace(
      ~r/(\n## Environment\n\n(?:- Project root: [^\n]*|- No working folder\. [^\n]*))(?=\n\n|\z)/,
      instructions,
      fn _match, environment -> environment <> "\n" <> legacy_line end,
      global: false
    )
    |> tap(fn updated -> assert updated != instructions end)
  end

  defp resave_with_legacy_prefix(context, record, legacy_instructions) do
    assert {:ok, saved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    captured =
      PrefixStore.resolve(saved.continuation.prefixes, saved.continuation.prefixes.selected)

    assert {:ok, legacy_prefix} =
             PrefixStore.candidate(
               :unknown,
               legacy_instructions,
               captured.schemas,
               captured.identity,
               captured.skills
             )

    {:ok, :applied, initial} = Continuation.change_prefix(Continuation.new(), legacy_prefix)

    user_id =
      Enum.zip(saved.message_ids, saved.messages)
      |> Enum.find_value(fn
        {id, {:user, "first"}} -> id
        _other -> nil
      end)

    {:ok, request, active} =
      Continuation.begin_request(initial, "pre-6788-request", user_id, "first")

    [_system | turns] = saved.continuation.messages
    outcome = Outcome.new(request, [ReqLLM.Context.system(legacy_instructions) | turns])
    boundary = List.last(saved.continuation.boundaries)
    {:ok, legacy_continuation} = Continuation.complete(active, outcome, boundary.transcript_id)

    legacy_record = Map.put(saved, :continuation, Continuation.mark_durable(legacy_continuation))

    assert :ok =
             SessionStore.save(legacy_record, context.store_dir,
               artifact_runtime: context.runtime
             )

    {legacy_prefix.instructions_id, legacy_prefix.schemas_id, legacy_prefix.epoch_id}
  end

  defp connect_worker(name, node, caps) do
    host = %{
      node: node,
      cookie: :secret,
      revision: make_ref(),
      previous_attempt: nil,
      attempt: make_ref(),
      status: :connected,
      error: nil,
      lease: nil,
      timer: nil,
      retry_timer: nil,
      retry_count: 0,
      capabilities: caps,
      confirmed?: true,
      pending: MapSet.new(),
      waiting: []
    }

    Call.replace_state(ConnectionManager, fn state ->
      %{
        state
        | servers: Map.put(state.servers, name, host),
          node_to_server: Map.put(state.node_to_server, node, name)
      }
    end)
  end

  defp disconnect_worker(name, node) do
    Call.replace_state(ConnectionManager, fn state ->
      %{
        state
        | servers: Map.delete(state.servers, name),
          node_to_server: Map.delete(state.node_to_server, node)
      }
    end)
  end

  defp await_draining(name) do
    summary =
      Enum.find(ConnectionManager.all_worker_capabilities(), &(&1.server_name == name))

    assert match?(%{status: :connected, capabilities: %{draining?: true}}, summary)
  end

  defp prefix_ids(saved) do
    prefixes = saved.continuation.prefixes
    selected = prefixes.selected
    prefix = MingaAgent.Session.PrefixStore.resolve(prefixes, selected)
    {prefix.instructions_id, prefix.schemas_id, prefix.epoch_id}
  end

  defp system_text(messages) do
    messages
    |> hd()
    |> Map.fetch!(:content)
    |> Enum.map_join("", &(&1.text || ""))
  end
end
