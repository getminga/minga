defmodule MingaAgent.SessionBranchSummaryTest do
  @moduledoc "Session-owned branch summaries: the offer's count, the summarized move, and a failed summary."

  use Minga.Test.SessionCase, async: true

  alias MingaAgent.Compaction.BranchSummary
  alias MingaAgent.Session.Outcome
  alias ReqLLM.Context

  setup do
    options = start_supervised!({Minga.Config.Options, name: nil})
    %{tmp_dir: Minga.Test.TempDir.create!(), options: options}
  end

  test "switching back with a summary carries the abandoned work into the branch moved to", ctx do
    session = start_session(ctx)
    for n <- 1..3, do: run_turn(session, "task #{n}", "done #{n}")
    first_answer = turn_index(session, "task 1")

    # Branching without a summary moves at once and saves the whole conversation as branch 1.
    assert {:ok, 0} =
             Session.branch_leaving(session, {:turn, length(Session.messages(session)) - 1})

    assert {:ok, 4} = Session.branch_leaving(session, {:turn, first_answer})
    assert {:ok, "Branched at turn " <> _} = Session.branch_at(session, first_answer)
    refute_received {:summary_request, _messages}

    run_turn(session, "try another way", "tried")
    assert {:ok, 2} = Session.branch_leaving(session, {:branch, 1})

    assert {:ok, :started} =
             Session.switch_branch(session, 1, summarize: true, instructions: "the approach")

    assert_receive {:summary_request, [_system, request]}, @event_timeout
    prompt = text(request)
    assert prompt =~ "[User]: try another way"
    assert prompt =~ "[Assistant]: tried"
    refute prompt =~ "task 2"
    assert prompt =~ "Additional focus: the approach"
    await_settled(session)

    # The branch moved to is the saved one, with the summary appended at its end.
    model = continuation_messages(session)
    assert [_t1, _d1, _t2, _d2, _t3, _d3, summary] = model
    assert %{"summary" => text, "from_hook" => false} = BranchSummary.entry(summary)
    assert text =~ "The user explored a different conversation branch"
    assert text =~ "test summary"

    messages = Session.messages(session)
    assert Enum.any?(messages, &match?({:user, "task 3"}, &1))
    refute Enum.any?(messages, &match?({:user, "try another way"}, &1))
    refute Enum.any?(messages, &match?({:system, "Summarizing the branch" <> _, _}, &1))
    assert {:system, "Summary of the branch you left:" <> shown, :info} = List.last(messages)
    assert shown =~ "test summary"

    # The next request reads the summary.
    assert :ok = Session.send_prompt(session, "continue")
    assert_receive {:continuation_request, request}, @event_timeout
    assert request.messages == model ++ [Context.user("continue")]
  end

  test "branching back with a summary appends it at the turn", ctx do
    session = start_session(ctx)
    for n <- 1..3, do: run_turn(session, "task #{n}", "done #{n}")
    first_answer = turn_index(session, "task 1")

    assert {:ok, :started} = Session.branch_at(session, first_answer, summarize: true)
    assert_receive {:summary_request, [_system, request]}, @event_timeout
    assert text(request) =~ "[User]: task 3"
    await_settled(session)

    assert [t1, d1, summary] = continuation_messages(session)
    assert t1 == Context.user("task 1")
    assert d1 == Context.assistant("done 1")
    assert BranchSummary.entry(summary)

    assert {:ok, listing} = Session.list_branches(session)
    assert listing =~ "branch-1"
  end

  test "a failed summary leaves the conversation on its branch", ctx do
    session = start_session(ctx, summary: {:error, :boom})
    for n <- 1..2, do: run_turn(session, "task #{n}", "done #{n}")
    before = continuation_messages(session)
    first_answer = turn_index(session, "task 1")

    assert {:ok, :started} = Session.branch_at(session, first_answer, summarize: true)
    assert_receive {:summary_request, _messages}, @event_timeout
    await_settled(session)

    assert continuation_messages(session) == before
    assert {:ok, "No branches." <> _} = Session.list_branches(session)

    assert {:system, "Branch summary failed:" <> rest, :error} =
             List.last(Session.messages(session))

    assert rest =~ "still on the same branch"
  end

  test "nothing to summarize moves at once without asking the model", ctx do
    session = start_session(ctx)
    run_turn(session, "task 1", "done 1")
    last = length(Session.messages(session)) - 1

    assert {:ok, "Branched at turn " <> _} = Session.branch_at(session, last, summarize: true)
    refute_received {:summary_request, _messages}
  end

  defp start_session(ctx, provider_opts \\ []) do
    session =
      start_test_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()] ++ provider_opts,
        persist?: true,
        session_store_dir: ctx.tmp_dir,
        options_server: ctx.options
      )

    :ok = Session.subscribe(session)
    session
  end

  defp run_turn(session, prompt, answer) do
    assert :ok = Session.send_prompt(session, prompt)
    assert_receive {:continuation_request, request}, @event_timeout
    outcome = Outcome.new(request, request.messages ++ [Context.assistant(answer)])
    send_provider_event(session, %Event.AgentEnd{outcome: outcome})
    await_turn_complete()
  end

  # The test provider's answers are not displayed, so a turn is found by its prompt.
  defp turn_index(session, prompt),
    do: Enum.find_index(Session.messages(session), &match?({:user, ^prompt}, &1))

  # The summary task answers the Session once it has replied to the provider's summarizer.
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
        flunk("the branch summary did not settle")
    end
  end

  defp continuation_messages(session), do: :sys.get_state(session).continuation.messages

  defp text(%ReqLLM.Message{content: parts}),
    do: Enum.map_join(parts, "", fn part -> part.text || "" end)
end
