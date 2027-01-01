defmodule MingaAgent.SessionBranchSwitchHookTest do
  @moduledoc "The PreBranchSwitch hook, Minga's form of pi's `session_before_tree`."

  use Minga.Test.SessionCase, async: true

  alias Minga.Config.Options
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias MingaAgent.Compaction.BranchSummary
  alias MingaAgent.Credentials.Snapshot
  alias MingaAgent.Hooks.Registry, as: HookRegistry
  alias MingaAgent.Session.Outcome
  alias ReqLLM.Context

  @moduletag :tmp_dir

  defmodule Policy do
    @moduledoc false

    @spec veto(map()) :: {:veto, String.t()}
    def veto(payload) do
      report_payload(payload)
      {:veto, "keep this branch"}
    end

    @spec summarize(map()) :: {:summary, String.t()}
    def summarize(payload) do
      report_payload(payload)
      {:summary, "## Goal\nFrom the hook"}
    end

    @spec wait(map()) :: :allow
    def wait(%{"target" => "turn"}), do: :allow

    def wait(%{"target" => "branch", "session_id" => receiver}) do
      Process.flag(:trap_exit, true)
      gate = make_ref()

      send(
        receiver |> String.to_charlist() |> :erlang.list_to_pid(),
        {:branch_waiting, self(), gate}
      )

      receive do
        ^gate -> :allow
      after
        Call.timeout() -> raise "branch switch was not released"
      end
    end

    @spec report_payload(map()) :: :ok
    defp report_payload(%{"session_id" => receiver} = payload) do
      # Route the observation to the test that owns this session.
      send(receiver |> String.to_charlist() |> :erlang.list_to_pid(), {:hook_payload, payload})
      :ok
    end
  end

  test "a veto cancels the move", ctx do
    session = start_session(ctx, :veto)
    for n <- 1..2, do: run_turn(session, "task #{n}")
    before = continuation_messages(session)

    assert {:ok, :started} = Session.branch_at(session, turn_index(session, "task 1"))
    assert_receive {:hook_payload, payload}

    assert %{"event" => "PreBranchSwitch", "target" => "turn", "summarize" => false} = payload
    await_settled(session)

    assert continuation_messages(session) == before
    assert {:ok, "No branches." <> _} = Session.list_branches(session)

    assert {:system, "The move to another branch was cancelled: " <> rest, :error} =
             List.last(Session.messages(session))

    assert rest =~ "keep this branch. You are still on the same branch."

    refute_received {:summary_request, _messages}
  end

  test "a module hook supplies the summary the user asked for", ctx do
    session = start_session(ctx, :summarize)
    for n <- 1..2, do: run_turn(session, "task #{n}")

    assert {:ok, :started} =
             Session.branch_at(session, turn_index(session, "task 1"), summarize: true)

    assert_receive {:hook_payload, %{"summarize" => true, "messages_to_summarize" => 2}}

    await_settled(session)
    refute_received {:summary_request, _messages}

    assert [_t1, _d1, summary] = continuation_messages(session)

    assert %{"summary" => "## Goal\nFrom the hook", "from_hook" => true} =
             BranchSummary.entry(summary)
  end

  test "a deferred switch is refused after selecting a registered external provider", ctx do
    events = :"branch_events_#{System.unique_integer([:positive])}"
    registry = :"branch_providers_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: events})
    start_supervised!({ProviderRegistry, name: registry, events: events})

    {:ok, reporter} =
      ProviderRegistry.register_with_reporter(registry,
        id: "branch_external",
        source: :config,
        module: Minga.Test.SessionMockProvider,
        display_name: "External"
      )

    :ok = ProviderRegistry.report_status(registry, reporter, {:ready, "signed in"})
    session = start_diverged_branch(ctx, provider_registry: registry)

    assert {:ok, :started} = Session.switch_branch(session, 1)
    assert_receive {:branch_waiting, hook, gate}
    assert :ok = Session.set_provider(session, "branch_external")
    send(hook, gate)
    await_settled(session)

    assert {:user, "Do not leave this branch"} in Session.messages(session)

    assert {:system, "Could not move: This provider can't switch to a saved branch." <> _, :error} =
             List.last(Session.messages(session))
  end

  test "a conversation replacement cancels a summary held by a branch hook", ctx do
    session = start_diverged_branch(ctx)
    original = Session.session_id(session)
    assert {:ok, :started} = Session.switch_branch(session, 1, summarize: true)
    assert_receive {:branch_waiting, hook, _gate}
    monitor = Process.monitor(hook)

    assert :ok = Session.new_session(session)
    assert Session.session_id(session) != original
    assert_receive {:DOWN, ^monitor, :process, ^hook, :killed}
    refute_received {:summary_request, _messages}
    refute {:user, "Do not leave this branch"} in Session.messages(session)
  end

  defp start_diverged_branch(ctx, extra \\ []) do
    session = start_session(ctx, :wait, extra)

    for prompt <- ["First branch", "Saved branch only"], do: run_turn(session, prompt)
    first = turn_index(session, "First branch")
    assert {:ok, :started} = Session.branch_at(session, first)
    await_settled(session)
    refute {:user, "Saved branch only"} in Session.messages(session)
    run_turn(session, "Do not leave this branch")
    session
  end

  defp start_session(ctx, hook_function, extra \\ []) do
    options = start_supervised!({Options, name: nil, events_registry: nil})
    hook_registry = start_supervised!({HookRegistry, name: nil})
    hook_tasks = start_supervised!(Task.Supervisor)

    # The cancellation test must see the hook exit before the hook's deadline.
    assert {:ok, _hooks} =
             Options.set(options, :agent_hooks, [
               %{
                 event: :pre_branch_switch,
                 module: Policy,
                 function: hook_function,
                 timeout_ms: 2 * Call.timeout()
               }
             ])

    session =
      start_test_session(
        extra ++
          [
            provider: Minga.Test.SessionContinuationProvider,
            provider_opts: [test_pid: self()],
            credentials_snapshot_fn: fn -> Snapshot.new(%{}, nil) end,
            events_registry: nil,
            idle_gc_timeout_ms: 0,
            start_job_owner?: false,
            persist?: true,
            session_store_dir: ctx.tmp_dir,
            options_server: options,
            hook_registry: hook_registry,
            hook_task_supervisor: hook_tasks,
            session_id: self() |> :erlang.pid_to_list() |> List.to_string()
          ]
      )

    :ok = Session.subscribe(session)
    session
  end

  defp run_turn(session, prompt) do
    assert :ok = Session.send_prompt(session, prompt)
    assert_receive {:continuation_request, request}
    send_provider_event(session, %Event.AgentStart{})
    outcome = Outcome.new(request, request.messages ++ [Context.assistant("done")])
    send_provider_event(session, %Event.AgentEnd{outcome: outcome})
    await_turn_complete()
  end

  defp turn_index(session, prompt),
    do: Enum.find_index(Session.messages(session), &match?({:user, ^prompt}, &1))

  # Waits on the Session's handled messages until the branch move has finished.
  defp await_settled(session) do
    HandledObserver.await(session, &match?(%{compaction: nil}, &1))
    :ok
  end

  defp continuation_messages(session), do: Call.state(session).continuation.messages
end
