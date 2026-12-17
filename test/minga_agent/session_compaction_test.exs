defmodule MingaAgent.SessionCompactionTest do
  @moduledoc "Session-owned compaction: install before success, restart, and overflow recovery."

  use Minga.Test.SessionCase, async: true

  alias Minga.Test.Call
  alias MingaAgent.Compaction
  alias MingaAgent.Session.Outcome
  alias ReqLLM.Context

  # About 100 estimated tokens per message, so a 150-token keep budget keeps the newest turn.
  @padding String.duplicate("context ", 45)

  setup do
    options = start_supervised!({Minga.Config.Options, name: nil})
    {:ok, 150} = Minga.Config.Options.set(options, :agent_compaction_keep_recent_tokens, 150)
    %{tmp_dir: Minga.Test.TempDir.create!(), options: options}
  end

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
    record = Session.session_id(session)
    reopened = start_session(ctx)
    assert :ok = Session.load_session(reopened, record)
    assert continuation_messages(reopened) == compacted

    assert :ok = Session.send_prompt(reopened, "after restart")
    assert_receive {:continuation_request, request}
    assert request.messages == compacted ++ [Context.user("after restart")]
  end

  test "an overflowed request compacts once and retries once", ctx do
    session = start_session(ctx)
    for n <- 1..3, do: run_turn(session, "task #{n} #{@padding}", "done #{n} #{@padding}")

    assert :ok = Session.send_prompt(session, "overflowing #{@padding}")
    assert_receive {:continuation_request, _request}
    overflow(session)

    assert_receive {:summary_request, _messages}
    assert_receive {:continuation_request, retry}
    assert [summary | _rest] = retry.messages
    assert Compaction.entry(summary)
    assert text(List.last(retry.messages)) =~ "did not fit the context window"
    assert Enum.member?(retry.messages, Context.user("overflowing #{@padding}"))

    # The retry overflows too: it is reported, and nothing is compacted or retried again.
    flush_summary_requests()
    overflow(session)
    assert_receive {:agent_event, _, {:status_changed, :error}}
    Call.state(session)
    refute_received {:summary_request, _messages}
    refute_received {:continuation_request, _request}

    assert Enum.any?(Session.messages(session), fn
             {:system, "The conversation still does not fit" <> rest, :error} ->
               rest =~ "Completed tool results are kept"

             _other ->
               false
           end)
  end

  test "after a stopped overflow retry, the next request's first overflow is compacted and retried",
       ctx do
    session = start_session(ctx)
    for n <- 1..3, do: run_turn(session, "task #{n} #{@padding}", "done #{n} #{@padding}")

    assert :ok = Session.send_prompt(session, "overflowing #{@padding}")
    assert_receive {:continuation_request, _request}
    overflow(session)

    assert_receive {:summary_request, _messages}
    assert_receive {:continuation_request, _retry}
    flush_summary_requests()

    # The user stops the retried request.
    assert :ok = Session.abort(session)
    refute Session.active?(session)

    # A new request overflows for the first time. It gets its own compaction and retry.
    assert :ok = Session.send_prompt(session, "next #{@padding}")
    assert_receive {:continuation_request, _next}
    overflow(session)
    Call.state(session)

    refute Enum.any?(Session.messages(session), fn
             {:system, "The conversation still does not fit" <> _rest, :error} -> true
             _other -> false
           end)

    assert_receive {:summary_request, _messages}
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
    Call.state(session)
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

  test "a compaction that finishes after a new conversation started installs nothing", ctx do
    session = start_session(ctx, summary: :hold)
    for n <- 1..3, do: run_turn(session, "task #{n} #{@padding}", "done #{n} #{@padding}")

    assert :ok = Session.compact(session, await: false)
    assert_receive {:summary_held, worker}
    assert :ok = Session.new_session(session)
    fresh = continuation_messages(session)

    # The worker answers the Session before it exits, so the answer is queued once it is gone.
    monitor = Process.monitor(worker)
    send(worker, {:release_summary, "late summary"})
    assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}
    Call.state(session)
    assert continuation_messages(session) == fresh
    refute Enum.any?(continuation_messages(session), &Compaction.entry/1)
  end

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
    record = Session.session_id(session)
    reopened = start_session(ctx)
    assert :ok = Session.load_session(reopened, record)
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
    assert_receive {:continuation_request, request}
    send_provider_event(session, %Event.AgentStart{})
    outcome = Outcome.new(request, request.messages ++ [Context.assistant(answer)])
    send_provider_event(session, %Event.AgentEnd{outcome: outcome})
    await_turn_complete()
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
