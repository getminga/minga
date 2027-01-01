defmodule MingaAgent.SessionCompactionTest do
  @moduledoc "Session-owned compaction: install before success, restart, and overflow recovery."

  use Minga.Test.SessionCase, async: true

  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias MingaAgent.Compaction
  alias MingaAgent.Session.Outcome
  alias ReqLLM.Context

  # About 100 estimated tokens per message, so a 150-token keep budget keeps the newest turn.
  @padding String.duplicate("context ", 45)

  setup context do
    options = start_supervised!({Minga.Config.Options, name: nil})
    {:ok, 150} = Minga.Config.Options.set(options, :agent_compaction_keep_recent_tokens, 150)

    persistence =
      if context[:durable] do
        [persist?: true, session_store_dir: Minga.Test.TempDir.create!()]
      else
        []
      end

    %{options: options, persistence: persistence}
  end

  @tag :durable
  test "compacts twice, survives a restart, and sends the same rebuilt context", ctx do
    session = start_session(ctx)

    for n <- 1..3, do: run_turn(session, "task #{n} #{@padding}", "done #{n} #{@padding}")

    assert {:ok, "test summary"} = Session.compact(session)
    assert_received {:summary_request, [_system, first_request]}
    first_prompt = text(first_request)
    assert first_prompt =~ "[User]: task 1"
    refute first_prompt =~ "<previous-summary>"

    first = continuation_messages(session)
    assert [summary | kept] = first
    assert %{"summary" => "test summary", "tokens_before" => before} = Compaction.entry(summary)
    assert before > 0
    assert List.last(kept) == Context.assistant("done 3 #{@padding}")

    # The running line became the summary in the transcript, and the originals stay displayed.
    messages = Session.messages(session)
    assert Enum.any?(messages, &match?({:user, "task 1" <> _}, &1))

    assert Enum.any?(messages, fn
             {:system, "Context compacted" <> rest, :info} -> rest =~ "test summary"
             _other -> false
           end)

    for n <- 4..5, do: run_turn(session, "task #{n} #{@padding}", "done #{n} #{@padding}")

    assert {:ok, "test summary"} = Session.compact(session)
    assert_received {:summary_request, [_system, second_request]}
    second_prompt = text(second_request)
    assert second_prompt =~ "<previous-summary>\ntest summary"
    refute second_prompt =~ "task 1"
    assert second_prompt =~ "[User]: task 4"

    compacted = continuation_messages(session)
    assert [summary | _kept] = compacted
    assert %{"summary" => "test summary"} = Compaction.entry(summary)
    assert length(Enum.filter(compacted, &Compaction.entry/1)) == 1

    # A restarted session rebuilds the same context and sends it.
    reopened = reopen_after_crash(ctx, session)
    assert continuation_messages(reopened) == compacted

    assert :ok = Session.send_prompt(reopened, "after restart")
    assert_receive {:continuation_request, request}
    assert request.messages == compacted ++ [Context.user("after restart")]
  end

  test "the same request exhausts its recovery after one retry, even with a follow-up queued",
       ctx do
    {session, _retry} = start_overflow_retry(ctx)
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "follow up later")

    assert_overflow_exhausted(session)
  end

  test "after Stop, a new prompt can compact and retry once", ctx do
    {session, retry} = start_overflow_retry(ctx)
    assert :ok = Session.stop_turn(session, {Session.session_id(session), retry.request_id})
    assert Session.status(session) == :stopped

    prompt = "after Stop #{@padding}#{@padding}"
    assert :ok = Session.send_prompt(session, prompt)

    assert_overflow_retry(session, prompt)
    assert_overflow_exhausted(session)
  end

  test "after Stop, explicit Continue can compact and retry once", ctx do
    {session, retry} = start_overflow_retry(ctx)
    target = {Session.session_id(session), retry.request_id}
    assert :ok = Session.stop_turn(session, target)

    # Leave history to compact even though Continue's prompt is short.
    assert {:ok, 1} =
             Minga.Config.Options.set(ctx.options, :agent_compaction_keep_recent_tokens, 1)

    assert :ok = Session.continue_stopped(session, target)
    assert_receive {:continuation_request, continued}
    prompt = text(List.last(continued.messages))
    assert prompt =~ "previous response was interrupted"

    assert_compacts_and_retries(session, prompt)
    assert_overflow_exhausted(session)
  end

  for {outcome, summary} <- [failure: {:error, :boom}, success: "tool round summary"] do
    test "an overflow retry stays spent after tool-round compaction #{outcome}", ctx do
      {session, retry} = start_overflow_retry(ctx)
      Call.replace_state(Session.get_provider(session), &%{&1 | summary: unquote(summary)})
      result = yield_tool_round_for_compaction(session, retry, ctx.options)

      assert_receive {:summary_request, _messages}
      assert_receive {:continuation_request, resumed}
      assert result in resumed.messages
      assert text(List.last(resumed.messages)) =~ "Continue the work from where it stopped"
      flush_summary_requests()

      assert_overflow_exhausted(session)
    end
  end

  test "after a provider crash, a new prompt can compact and retry once", ctx do
    {session, _retry} = start_overflow_retry(ctx)
    Process.exit(Session.get_provider(session), :kill)

    assert_receive {:agent_event, ^session, {:error, "Agent provider crashed. Retrying in " <> _}}
    assert :ok = Session.restart_provider(session)

    prompt = "after provider restart #{@padding}#{@padding}"
    assert :ok = Session.send_prompt(session, prompt)

    assert_overflow_retry(session, prompt)
    assert_overflow_exhausted(session)
  end

  @tag :durable
  test "Send Now starts a queued prompt with its own recovery attempt", ctx do
    {session, _retry} = start_overflow_retry(ctx)
    prompt = "send this now #{@padding}#{@padding}"
    assert {:queued, :follow_up} = Session.queue_follow_up(session, prompt)

    record = Session.session_id(session)
    assert {:ok, [%{identity: identity}]} = Session.queued_input_summaries(session, record)
    assert :ok = Session.send_queued_input_now(session, record, identity)

    assert_overflow_retry(session, prompt)
    assert_overflow_exhausted(session)
  end

  test "the hosted gate's single-item refusal is not an overflow, so it is not compacted" do
    refute Compaction.overflow?({:request_admission_refused, {:item_exceeded, %{}}})
  end

  test "context_usage/1 reports the reported and estimated parts against the window", ctx do
    session = start_session(ctx)
    run_turn(session, "task #{@padding}", "done #{@padding}")

    usage = Session.context_usage(session)
    assert usage.context_window == nil
    assert usage.compacts_above == nil
    assert usage.reported? == false
    assert usage.tokens == usage.estimated_tokens
    assert usage.messages == 2

    with_context_window(session, 1_200, ctx.options)
    usage = Session.context_usage(session)
    assert usage.context_window == 1_200
    assert usage.compacts_above == 1_000
  end

  test "a failed overflow compaction appends nothing and does not retry", ctx do
    session = start_session(ctx, summary: {:error, :boom})
    for n <- 1..3, do: run_turn(session, "task #{n} #{@padding}", "done #{n} #{@padding}")
    before = continuation_messages(session)

    assert :ok = Session.send_prompt(session, "overflowing #{@padding}")
    assert_receive {:continuation_request, _request}
    overflow(session)

    assert_receive {:summary_request, _messages}
    assert HandledObserver.await(session, &match?(%{compaction: nil}, &1))
    refute_received {:continuation_request, _request}

    assert continuation_messages(session) == before ++ [Context.user("overflowing #{@padding}")]
    refute Enum.any?(continuation_messages(session), &Compaction.entry/1)

    assert Enum.any?(Session.messages(session), fn
             {:system, "Compaction failed" <> rest, :error} -> rest =~ "unchanged"
             _other -> false
           end)
  end

  test "/compact refuses while a turn runs and when there is nothing older to summarize", ctx do
    session = start_session(ctx)
    run_turn(session, "only task", "only answer")

    assert {:error, "Nothing to compact yet" <> _} = Session.compact(session)

    assert :ok = Session.send_prompt(session, "still running")
    assert_receive {:continuation_request, _request}
    assert {:error, "Compaction waits for the current turn" <> _} = Session.compact(session)
  end

  test "/compact instructions reach the summary request", ctx do
    session = start_session(ctx)
    for n <- 1..3, do: run_turn(session, "task #{n} #{@padding}", "done #{n} #{@padding}")

    assert {:ok, _summary} = Session.compact(session, focus: "the database migration")
    assert_received {:summary_request, [_system, request]}
    assert text(request) =~ "Additional focus: the database migration"
  end

  test "an editor send waits for a running compaction and goes out on the compacted history",
       ctx do
    session = start_session(ctx, summary: :hold)
    for n <- 1..3, do: run_turn(session, "task #{n} #{@padding}", "done #{n} #{@padding}")

    assert :ok = Session.compact(session, await: false)
    assert_receive {:summary_held, worker}

    pending = Session.request_composer_send(session, :prompt, "while compacting")

    # A synchronous caller with a short timeout is refused at once, with its draft kept.
    assert {:error, "Not sent: the conversation is being compacted" <> _} =
             Session.send_prompt(session, "impatient")

    refute_received {:continuation_request, _request}

    send(worker, {:release_summary, "held summary"})
    assert {:reply, {:sent, _target}} = :gen_server.receive_response(pending, wait_timeout())
    assert_receive {:continuation_request, request}
    assert [summary | _rest] = request.messages
    assert %{"summary" => "held summary"} = Compaction.entry(summary)
    assert List.last(request.messages) == Context.user("while compacting")
  end

  test "Stop cancels a running compaction: nothing changes and waiting sends are not sent",
       ctx do
    session = start_session(ctx, summary: :hold)
    for n <- 1..3, do: run_turn(session, "task #{n} #{@padding}", "done #{n} #{@padding}")
    before = continuation_messages(session)

    assert :ok = Session.compact(session, await: false)
    assert_receive {:summary_held, _worker}
    pending = Session.request_composer_send(session, :prompt, "while compacting")

    assert :ok = Session.abort(session)

    assert {:reply, {:error, "Stopped before the message was sent" <> _}} =
             :gen_server.receive_response(pending, wait_timeout())

    assert continuation_messages(session) == before
    refute_received {:continuation_request, _request}

    assert Enum.any?(Session.messages(session), fn
             {:system, "Compaction was cancelled." <> _, :error} -> true
             _other -> false
           end)
  end

  test "a new conversation compacts its history after cancelling automatic compaction", ctx do
    session = start_session(ctx, summary: :hold)

    replace_during_auto_compaction(session, ctx.options, fn ->
      assert :ok = Session.new_session(session)
      assert Session.context_usage(session).messages == 0
    end)

    run_compactable_history(session, "replacement")
    assert_compacts_replacement(session, ctx.options)
  end

  @tag :durable
  test "a loaded conversation compacts its history after cancelling automatic compaction", ctx do
    session = start_session(ctx, summary: :hold)
    run_compactable_history(session, "replacement")
    saved = Session.session_id(session)
    assert :ok = Session.new_session(session)

    replace_during_auto_compaction(session, ctx.options, fn ->
      assert :ok = Session.load_session(session, saved)
    end)

    assert_compacts_replacement(session, ctx.options)
  end

  @tag :durable
  test "a route with server compaction keeps the provider's compaction after the raw history",
       ctx do
    selection = MingaAgent.Test.ModelSelectionFixture.selection(request_provider: :openai_codex)
    provider_compaction = provider_compaction(selection)
    session = start_session(ctx, server_compaction: {:ok, provider_compaction})
    Call.replace_state(session, &%{&1 | model_selection: selection})
    for n <- 1..3, do: run_turn(session, "task #{n} #{@padding}", "done #{n} #{@padding}")
    before = continuation_messages(session)
    estimate_before = Session.context_usage(session).tokens

    assert {:ok, summary} = Session.compact(session)
    assert summary =~ "The provider compacted the conversation history"
    assert_received {:server_compaction_request, ^before}
    refute_received {:summary_request, _messages}

    # The raw history stays for models that cannot read the provider's payload.
    assert [_ | _] = after_compaction = continuation_messages(session)
    assert Enum.drop(after_compaction, -1) == before
    installed = List.last(after_compaction)
    assert installed.content == provider_compaction.content

    assert %{"native" => true, "tokens_after" => 25, "kept_messages" => 0} =
             Compaction.entry(installed)

    # The current model reads only the compaction, so the estimate drops to what it replays.
    assert Session.context_usage(session).tokens < estimate_before

    assert Enum.any?(Session.messages(session), fn
             {:system, "Context compacted on the provider's server" <> _, :info} -> true
             _other -> false
           end)

    # A restarted session restores the stored history, payload included.
    reopened = reopen_after_crash(ctx, session)
    assert continuation_messages(reopened) == after_compaction
  end

  test "a failed server compaction falls back to the portable summary", ctx do
    session = start_session(ctx, server_compaction: {:error, :not_supported_here})
    for n <- 1..3, do: run_turn(session, "task #{n} #{@padding}", "done #{n} #{@padding}")

    assert {:ok, "test summary"} = Session.compact(session)
    assert_received {:server_compaction_request, _messages}
    assert_received {:summary_request, _messages}
    assert [summary | _kept] = continuation_messages(session)
    assert %{"summary" => "test summary"} = Compaction.entry(summary)
  end

  test "/compact instructions skip the server compaction, which takes none", ctx do
    selection = MingaAgent.Test.ModelSelectionFixture.selection(request_provider: :openai_codex)
    session = start_session(ctx, server_compaction: {:ok, provider_compaction(selection)})
    for n <- 1..3, do: run_turn(session, "task #{n} #{@padding}", "done #{n} #{@padding}")

    assert {:ok, "test summary"} = Session.compact(session, focus: "keep the parser notes")
    refute_received {:server_compaction_request, _messages}
  end

  # Gives the test session a known context window and a 200-token reserve.
  defp with_context_window(session, window, options) do
    {:ok, 200} = Minga.Config.Options.set(options, :agent_compaction_reserve_tokens, 200)

    selection =
      MingaAgent.Test.ModelSelectionFixture.selection(
        limits: %{context: window, input: nil, output: 1_000, request_output: 1_000}
      )

    Call.replace_state(session, &%{&1 | model_selection: selection})
  end

  defp start_session(ctx, provider_opts \\ []) do
    session =
      start_test_session(
        [
          provider: Minga.Test.SessionContinuationProvider,
          provider_opts: [test_pid: self()] ++ provider_opts,
          options_server: ctx.options
        ] ++ ctx.persistence
      )

    :ok = Session.subscribe(session)
    session
  end

  defp reopen_after_crash(ctx, session) do
    record = Session.session_id(session)
    :ok = HandledObserver.kill_and_await_restart(session)

    reopened = start_session(ctx)
    assert :ok = Session.load_session(reopened, record)
    reopened
  end

  defp run_turn(session, prompt, answer) do
    assert :ok = Session.send_prompt(session, prompt)
    assert_receive {:continuation_request, request}
    send_provider_event(session, %Event.AgentStart{})
    outcome = Outcome.new(request, request.messages ++ [Context.assistant(answer)])
    send_provider_event(session, %Event.AgentEnd{outcome: outcome})
    await_turn_complete()
  end

  defp run_compactable_history(session, label) do
    # This provider has no system prefix, so three completed turns reach revision 3.
    for n <- 1..3 do
      run_turn(session, "#{label} task #{n} #{@padding}", "done #{n} #{@padding}")
    end
  end

  defp replace_during_auto_compaction(session, options, replace) do
    run_compactable_history(session, "old")
    with_context_window(session, 500, options)

    pending = Session.request_composer_send(session, :prompt, "cancelled draft")
    assert_receive {:summary_request, [_system, prompt]}
    assert text(prompt) =~ "[User]: old task 1"
    assert_receive {:summary_held, worker}
    monitor = Process.monitor(worker)

    replace.()

    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}

    assert {:reply, {:error, "Stopped before the message was sent" <> _}} =
             :gen_server.receive_response(pending, wait_timeout())
  end

  defp assert_compacts_replacement(session, options) do
    with_context_window(session, 500, options)
    pending = Session.request_composer_send(session, :prompt, "use replacement history")

    assert_receive {kind, _} = observation when kind in [:summary_request, :continuation_request]
    assert {:summary_request, [_system, prompt]} = observation
    assert text(prompt) =~ "[User]: replacement task 1"
    refute text(prompt) =~ "[User]: old task 1"

    assert_receive {:summary_held, worker}
    send(worker, {:release_summary, "replacement summary"})
    assert {:reply, {:sent, _target}} = :gen_server.receive_response(pending, wait_timeout())
    assert_receive {:continuation_request, request}
    assert [summary | _rest] = request.messages
    assert %{"summary" => "replacement summary"} = Compaction.entry(summary)
    assert List.last(request.messages) == Context.user("use replacement history")
  end

  defp start_overflow_retry(ctx) do
    session = start_session(ctx)
    for n <- 1..3, do: run_turn(session, "task #{n} #{@padding}", "done #{n} #{@padding}")

    prompt = "overflowing #{@padding}"
    assert :ok = Session.send_prompt(session, prompt)
    retry = assert_overflow_retry(session, prompt)
    {session, retry}
  end

  defp assert_overflow_retry(session, prompt) do
    assert_receive {:continuation_request, request}
    assert text(List.last(request.messages)) == prompt
    assert_compacts_and_retries(session, prompt)
  end

  defp assert_compacts_and_retries(session, prompt) do
    overflow(session)
    assert_receive {:summary_request, _messages}
    assert_receive {:continuation_request, retry}
    assert [summary | _rest] = retry.messages
    assert Compaction.entry(summary)
    assert text(List.last(retry.messages)) =~ "did not fit the context window"
    assert Context.user(prompt) in retry.messages
    flush_summary_requests()

    retry
  end

  defp assert_overflow_exhausted(session) do
    overflow(session)
    assert Session.status(session) == :error
    refute_received {:summary_request, _messages}
    refute_received {:continuation_request, _request}

    assert Enum.any?(Session.messages(session), fn
             {:system, "The conversation still does not fit" <> rest, :error} ->
               rest =~ "Completed tool results are kept"

             _other ->
               false
           end)
  end

  defp yield_tool_round_for_compaction(session, request, options) do
    :ok = admit_stub_dispatch!(session, request.request_id)
    send_provider_event(session, %Event.AgentStart{})

    args = %{"path" => "example.txt"}
    calls = [%{tool_call_id: "read", name: "read_file", arguments: args}]

    assistant =
      Context.assistant("",
        tool_calls: [ReqLLM.ToolCall.new("read", "read_file", JSON.encode!(args))]
      )

    assert {:ok, checkpoint} =
             Call.call(
               session,
               {:checkpoint_tool_group, request.request_id, request.messages ++ [assistant],
                calls}
             )

    assert {:ok, _store} =
             Call.call(
               session,
               {:admit_tool_effect, request.request_id, checkpoint, "read", "read_file", args}
             )

    result =
      Context.tool_result_message("read_file", "read", "file contents", %{
        tool_outcome: :complete,
        is_error: false
      })

    assert :ok =
             Call.call(
               session,
               {:complete_tool_effect, request.request_id, checkpoint, "read", result, nil, nil}
             )

    with_context_window(session, 250, options)
    assert {:ok, 1} = Minga.Config.Options.set(options, :agent_compaction_keep_recent_tokens, 1)

    assert {:yield, messages} =
             Call.call(
               session,
               {:begin_native_dispatch, request.request_id, {:checkpoint, checkpoint}}
             )

    send_provider_event(session, %Event.AgentEnd{outcome: Outcome.yielded(request, messages)})
    result
  end

  defp overflow(session) do
    send_provider_event(session, %Event.Error{
      message: "prompt is too long",
      kind: :provider_error,
      recovery: :compact
    })

    send_provider_event(session, %Event.AgentEnd{})
  end

  # A split turn asks for two summaries, the history and the turn prefix.
  defp flush_summary_requests do
    receive do
      {:summary_request, _messages} -> flush_summary_requests()
    after
      0 -> :ok
    end
  end

  defp continuation_messages(session), do: Call.state(session).continuation.messages

  defp provider_compaction(selection) do
    part =
      ReqLLM.Message.ContentPart.provider_block(:openai_codex, %{
        "type" => "compaction",
        "encrypted_content" => "opaque"
      })

    MingaAgent.Session.PortableHistory.stamp(
      %ReqLLM.Message{
        role: :assistant,
        content: [part],
        metadata: %{responses_replay: %{provider: :openai_codex, items: [part.data]}}
      },
      selection
    )
  end

  defp text(%ReqLLM.Message{content: parts}),
    do: Enum.map_join(parts, "", fn part -> part.text || "" end)

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
