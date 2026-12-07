defmodule MingaAgent.SessionBranchSwitchHookTest do
  @moduledoc "The PreBranchSwitch hook, Minga's form of pi's `session_before_tree`."

  # Serial: these tests set the global `:agent_hooks` option.
  use Minga.Test.SessionCase, async: false

  alias Minga.Config.Options
  alias MingaAgent.Compaction.BranchSummary
  alias MingaAgent.Session.Outcome
  alias ReqLLM.Context

  defmodule Policy do
    @moduledoc false

    @spec check(map()) :: :allow | {:veto, String.t()} | {:summary, String.t()}
    def check(payload) do
      send(:branch_switch_hook_test, {:hook_payload, payload})
      :persistent_term.get({__MODULE__, :answer})
    end
  end

  setup do
    Process.register(self(), :branch_switch_hook_test)
    previous = Options.get(:agent_hooks)

    {:ok, _hooks} =
      Options.set(:agent_hooks, [%{event: "PreBranchSwitch", module: Policy, function: :check}])

    on_exit(fn ->
      Options.set(:agent_hooks, previous)
      :persistent_term.erase({Policy, :answer})
    end)

    options = start_supervised!({Minga.Config.Options, name: nil})
    %{tmp_dir: Minga.Test.TempDir.create!(), options: options}
  end

  test "a veto cancels the move, with or without a summary", ctx do
    :persistent_term.put({Policy, :answer}, {:veto, "keep this branch"})
    session = start_session(ctx)
    for n <- 1..2, do: run_turn(session, "task #{n}")
    before = continuation_messages(session)

    assert {:ok, :started} = Session.branch_at(session, turn_index(session, "task 1"))
    assert_receive {:hook_payload, payload}, @event_timeout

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
    :persistent_term.put({Policy, :answer}, {:summary, "## Goal\nFrom the hook"})
    session = start_session(ctx)
    for n <- 1..2, do: run_turn(session, "task #{n}")

    assert {:ok, :started} =
             Session.branch_at(session, turn_index(session, "task 1"), summarize: true)

    assert_receive {:hook_payload, %{"summarize" => true, "messages_to_summarize" => 2}},
                   @event_timeout

    await_settled(session)
    refute_received {:summary_request, _messages}

    assert [_t1, _d1, summary] = continuation_messages(session)

    assert %{"summary" => "## Goal\nFrom the hook", "from_hook" => true} =
             BranchSummary.entry(summary)
  end

  defp start_session(ctx) do
    session =
      start_test_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        persist?: true,
        session_store_dir: ctx.tmp_dir,
        options_server: ctx.options
      )

    :ok = Session.subscribe(session)
    session
  end

  defp run_turn(session, prompt) do
    assert :ok = Session.send_prompt(session, prompt)
    assert_receive {:continuation_request, request}, @event_timeout
    outcome = Outcome.new(request, request.messages ++ [Context.assistant("done")])
    send_provider_event(session, %Event.AgentEnd{outcome: outcome})
    await_turn_complete()
  end

  defp turn_index(session, prompt),
    do: Enum.find_index(Session.messages(session), &match?({:user, ^prompt}, &1))

  defp await_settled(session, attempts \\ 200) do
    case :sys.get_state(session) do
      %{compaction: nil} ->
        :ok

      _running when attempts > 0 ->
        receive do
        after
          10 -> await_settled(session, attempts - 1)
        end

      _running ->
        flunk("the branch move did not settle")
    end
  end

  defp continuation_messages(session), do: :sys.get_state(session).continuation.messages
end
