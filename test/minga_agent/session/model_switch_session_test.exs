defmodule MingaAgent.Session.ModelSwitchSessionTest do
  @moduledoc "A native session switches models at any time and carries the conversation over."

  use MingaAgent.Test.PrefixSessionCase, async: true

  alias Minga.Config.Options
  alias Minga.Test.Call
  alias MingaAgent.Compaction
  alias MingaAgent.EventLog
  alias MingaAgent.Session
  alias MingaAgent.Session.PortableHistory
  alias MingaAgent.SessionStore
  alias MingaAgent.Test.ModelSelectionFixture

  test "a switch mid-stream lets the request in flight finish on its model, then the task continues on the new model with nothing added",
       context do
    install_write_tool(context)
    session = start_session(context, provider_opts: [llm_client: client(hold: 1)])

    assert :ok = Session.send_prompt(session, "write the file")
    assert_receive {:transport_request, 1, "gpt-6.1-sol", _messages}

    # The switch is accepted while the response streams and waits for the next model request.
    assert :ok = Session.set_model(session, "openai:other-model", Call.timeout())
    assert Session.model_selection(session).route.model_id == "gpt-6.1-sol"

    assert Enum.any?(Session.messages(session), fn
             {:system, "Switching to " <> _rest, :info} -> true
             _other -> false
           end)

    send_release(session)

    # The tool round ran, then the next model request went to the new model, carrying the
    # completed tool result and no new message.
    assert_receive {:transport_request, 2, "other-model", resumed}
    assert [%ReqLLM.Message{role: :tool, tool_call_id: "prefix-call"}] = Enum.take(resumed, -1)
    assert Enum.count(resumed, &(&1.role == :user)) == 1
    await_finished(session)

    assert Session.model_selection(session).route.model_id == "other-model"
    assert File.read!(target(context)) == "written\n"

    # Each response is recorded against the model that produced it.
    assert {:ok, saved} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    assert [first, second] =
             for(
               %ReqLLM.Message{role: :assistant} = message <- saved.continuation.messages,
               do: PortableHistory.origin_of(message)["model"]
             )

    assert first =~ "gpt-6.1-sol"
    assert second =~ "other-model"
  end

  for compact? <- [false, true] do
    @tag compact_before_resume: compact?
    test "finished reads stay live across a model switch (compaction: #{compact?})", context do
      compact? = context.compact_before_resume

      if compact? do
        assert {:ok, _} =
                 Options.set(context.options_name, :agent_compaction_reserve_tokens, 49_950)

        assert {:ok, _} =
                 Options.set(context.options_name, :agent_compaction_keep_recent_tokens, 1)
      end

      paths = ["a.ex", "b.ex"]
      Enum.each(paths, &File.write!(Path.join(context.project, &1), "# fixture\n"))
      calls = Enum.map(paths, &{"read_file", %{"path" => &1}, &1})
      context = if compact?, do: with_small_model(context), else: context
      next_model = if compact?, do: "small-model", else: "other-model"

      session =
        start_session(context,
          provider_opts: [llm_client: client(hold: [1, 2, 3], tool_calls: calls)]
        )

      assert :ok = Session.send_prompt(session, "read both files")
      assert_receive {:transport_request, 1, "gpt-6.1-sol", _messages}
      {start, {:replace, _, _, _}} = Session.editor_transcript(session, :snapshot)
      assert is_integer(start)

      assert :ok = Session.set_model(session, "openai:#{next_model}", Call.timeout())
      release_request(1)

      assert_receive {:transport_request, 2, ^next_model, messages}
      {^start, {:replace, _, snapshot, _}} = Session.editor_transcript(session, :snapshot)

      assert for(
               %{
                 ordinal: ordinal,
                 message: {:tool_call, %{name: "read_file", id: id, status: :complete}}
               } <- snapshot.entries,
               ordinal >= start,
               do: id
             ) == paths

      release_request(2)

      if compact? do
        assert hd(hd(messages).content).text =~ "context summarization assistant"
        assert_receive {:transport_request, 3, ^next_model, _messages}
        {^start, {:replace, _, _, _}} = Session.editor_transcript(session, :snapshot)
        release_request(3)
      end

      await_finished(session)
      assert {nil, {:replace, _, _, _}} = Session.editor_transcript(session, :snapshot)
    end
  end

  test "a switch while the final response streams applies when that response finishes", context do
    session =
      start_session(context, provider_opts: [llm_client: client(hold: 1, tool_call?: false)])

    assert :ok = Session.send_prompt(session, "answer")
    assert_receive {:transport_request, 1, "gpt-6.1-sol", _messages}
    assert :ok = Session.set_model(session, "openai:other-model", Call.timeout())
    assert Session.model_selection(session).route.model_id == "gpt-6.1-sol"

    send_release(session)
    await_idle(session)
    assert Session.model_selection(session).route.model_id == "other-model"

    assert :ok = Session.send_prompt(session, "next")
    assert_receive {:transport_request, 2, "other-model", _messages}
    await_idle(session)
  end

  test "a thinking level picked mid-turn waits for the next model request, which the task continues with",
       context do
    install_write_tool(context)
    session = start_session(context, provider_opts: [llm_client: client(hold: 1)])
    current = Session.model_selection(session).policy.reasoning.effort
    level = "low"
    refute current == level

    assert :ok = Session.send_prompt(session, "write the file")
    assert_receive {:transport_request, 1, "gpt-6.1-sol", _messages}
    assert_receive {:transport_options, 1, first}
    refute first[:reasoning_effort] == :low

    # The pick is accepted while the response streams; the request in flight keeps its level.
    assert :queued = Session.set_thinking_level(session, level)
    assert Session.model_selection(session).policy.reasoning.effort == current

    # The connection names the level that waits, so the header can say what comes next.
    assert_receive {:agent_event, ^session,
                    {:connection_changed, %{queued_model_selection: %{policy: queued}}}}

    assert queued.reasoning.effort == level

    assert Enum.any?(Session.messages(session), fn
             {:system, "Thinking level " <> _rest, :info} -> true
             _other -> false
           end)

    # Cycling starts from the waiting level rather than skipping it.
    assert {:queued, %{"level" => cycled}} = Session.cycle_thinking_level(session)
    assert cycled != level
    assert :queued = Session.set_thinking_level(session, level)

    send_release(session)

    # The tool round ran, then the next request went out at the picked level.
    assert_receive {:transport_request, 2, "gpt-6.1-sol", _messages}
    assert_receive {:transport_options, 2, resumed}
    assert resumed[:reasoning_effort] == :low
    await_finished(session)

    assert Session.model_selection(session).policy.reasoning.effort == level
    assert File.read!(target(context)) == "written\n"

    # The applied level clears the waiting one.
    assert_receive {:agent_event, ^session,
                    {:connection_changed,
                     %{
                       queued_model_selection: nil,
                       model_selection: %{policy: %{reasoning: %{effort: "low"}}}
                     }}}
  end

  test "a model switch and a thinking level picked during one turn apply together", context do
    install_write_tool(context)
    session = start_session(context, provider_opts: [llm_client: client(hold: 1)])

    assert :ok = Session.send_prompt(session, "write the file")
    assert_receive {:transport_request, 1, "gpt-6.1-sol", _messages}
    assert :ok = Session.set_model(session, "openai:other-model", Call.timeout())
    assert :queued = Session.set_thinking_level(session, "low")
    send_release(session)

    assert_receive {:transport_request, 2, "other-model", _messages}
    assert_receive {:transport_options, 2, resumed}
    assert resumed[:reasoning_effort] == :low
    await_finished(session)

    selection = Session.model_selection(session)
    assert {selection.route.model_id, selection.policy.reasoning.effort} == {"other-model", "low"}
  end

  test "an on-device model picked mid-turn waits like any other, and a later pick replaces it",
       context do
    install_write_tool(context)
    ready = fn -> {:ok, 4_096} end

    context = %{
      context
      | resolver_opts: Keyword.put(context.resolver_opts, :apple_availability_fn, ready)
    }

    session = start_session(context, provider_opts: [llm_client: client(hold: 1)])
    assert :ok = Session.send_prompt(session, "write the file")
    assert_receive {:transport_request, 1, "gpt-6.1-sol", _messages}

    assert :ok = Session.set_model(session, "apple:system", Call.timeout())
    assert Session.model_selection(session).route.model_id == "gpt-6.1-sol"

    assert_receive {:agent_event, ^session,
                    {:connection_changed,
                     %{queued_model_selection: %{route: %{request_provider: :apple}}}}}

    assert :ok = Session.set_model(session, "openai:other-model", Call.timeout())
    send_release(session)

    assert_receive {:transport_request, 2, "other-model", _messages}
    await_finished(session)
    assert Session.model_selection(session).route.model_id == "other-model"
  end

  test "a task that moves to an Anthropic model between tool rounds continues that loop without thinking",
       context do
    install_write_tool(context)
    context = with_anthropic(context)

    overrides = %{"anthropic/target-model" => "high"}

    assert {:ok, _} =
             Options.set(context.options_name, :agent_thinking_level_model_overrides, overrides)

    session = start_session(context, provider_opts: [llm_client: client(hold: 1)])
    assert :ok = Session.send_prompt(session, "write the file")
    assert_receive {:transport_request, 1, "gpt-6.1-sol", _messages}
    assert :ok = Session.set_model(session, "anthropic:target-model", Call.timeout())
    send_release(session)

    # The loop's assistant message came from another model and lost its thinking block, which
    # Anthropic requires when thinking is on, so this one request goes without thinking.
    assert_receive {:transport_request, 2, "target-model", _messages}
    assert_receive {:transport_options, 2, resumed}
    refute Keyword.has_key?(resumed, :reasoning_effort)
    await_finished(session)

    # The next prompt starts a new loop, so thinking is back on.
    assert :ok = Session.send_prompt(session, "and again")
    assert_receive {:transport_options, 3, next}
    assert Keyword.has_key?(next, :reasoning_effort)
    await_finished(session)
  end

  test "after a server compaction the OpenAI route replays it, and an Anthropic switch reads the raw history",
       context do
    context = with_anthropic(context)
    owner = self()
    attempts = :atomics.new(1, [])
    item = %{"type" => "compaction", "encrypted_content" => "opaque"}

    client = fn model, messages, options ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
        if server_compaction_request?(messages) do
          send(owner, {:server_compaction_request, messages})
          part = ReqLLM.Message.ContentPart.provider_block(:openai, item)
          stream_response(model, [ReqLLM.StreamChunk.content_part(part)])
        else
          count = :atomics.add_get(attempts, 1, 1)
          send(owner, {:transport_request, count, messages, options})
          stream_response(model, response_chunks(false, count, []))
        end
      end
    end

    assert {:ok, _} = Options.set(context.options_name, :agent_compaction_keep_recent_tokens, 1)
    session = start_session(context, provider_opts: [llm_client: client])

    for {prompt, count} <- [{"first task", 1}, {"second task", 2}] do
      assert :ok = Session.send_prompt(session, prompt)
      await_idle(session)
      assert_receive {:transport_request, ^count, _messages, _options}
    end

    assert {:ok, _summary} = Session.compact(session)
    assert_received {:server_compaction_request, _messages}
    # The saved compaction is a resumable boundary of its own.
    assert_receive {:agent_event, ^session, {:resumable_boundary, _boundary}}

    # The same route reads the compaction: the item is replayed in place of the history before it.
    assert :ok = Session.send_prompt(session, "third task")
    await_idle(session)
    assert_receive {:transport_request, 3, sent, _options}
    assert [%{role: :system}, compaction, %{role: :user}] = sent
    assert compaction.metadata.responses_replay.items |> List.last() == item
    refute Enum.any?(sent, &(text_of(&1) == "first task"))

    # Another provider cannot read it, so the switch is allowed and sends the raw history.
    assert :ok = Session.set_model(session, "anthropic:target-model", Call.timeout())
    assert :ok = Session.send_prompt(session, "fourth task")
    await_idle(session)
    assert_receive {:transport_request, 4, sent, _options}
    refute Enum.any?(sent, &MingaAgent.Session.PortableHistory.native_compaction?/1)
    assert Enum.any?(sent, &(text_of(&1) == "first task"))
    assert Enum.any?(sent, &(text_of(&1) == "second task"))
  end

  test "a cross-provider switch sends converted history while the stored history keeps its replay state",
       context do
    install_write_tool(context)
    context = with_anthropic(context)
    owner = self()
    attempts = :atomics.new(1, [])

    client = fn model, messages, options ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
        count = :atomics.add_get(attempts, 1, 1)
        send(owner, {:transport_request, count, messages, options})
        call? = count == 1
        stream_response(model, response_chunks(call?, count, opaque?: true))
      end
    end

    session = start_session(context, provider_opts: [llm_client: client])
    assert :ok = Session.send_prompt(session, "inspect the project")
    await_done(session)
    assert_receive {:transport_request, 1, _messages, _options}
    assert_receive {:transport_request, 2, _messages, _options}

    assert :ok = Session.set_model(session, "anthropic:target-model", Call.timeout())
    assert :ok = Session.send_prompt(session, "continue with Anthropic")
    await_idle(session)
    assert_receive {:transport_request, 3, sent, _options}

    assert Enum.any?(sent, &(&1.role == :tool and &1.tool_call_id == "prefix-call"))
    assert Enum.all?(sent, &(&1.reasoning_details == nil))
    refute Enum.any?(sent, fn message -> Enum.any?(message.content, &(&1.type == :thinking)) end)

    assert {:ok, saved} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    assert Enum.any?(saved.continuation.messages, &(&1.reasoning_details not in [nil, []]))
  end

  test "a switch to a smaller window compacts before the next request and shows the new usage",
       context do
    context = with_small_model(context)

    # Under 200,000 tokens the history fits; under 50,000 it is past the threshold.
    assert {:ok, _} = Options.set(context.options_name, :agent_compaction_reserve_tokens, 49_950)
    assert {:ok, _} = Options.set(context.options_name, :agent_compaction_keep_recent_tokens, 1)

    session = start_session(context, provider_opts: [llm_client: client(tool_call?: false)])
    assert :ok = Session.send_prompt(session, "first task")
    await_idle(session)
    assert_receive {:transport_request, 1, "gpt-6.1-sol", _messages}

    assert :ok = Session.set_model(session, "openai:small-model", Call.timeout())

    assert_receive {:agent_event, ^session, {:context_usage, _tokens, 50_000, _reported, _method}}

    # An editor send, which waits behind the compaction that makes room for it.
    send_request = Session.request_composer_send(session, :prompt, "second task")

    assert_receive {:transport_request, 2, "small-model", summary_request}
    assert hd(hd(summary_request).content).text =~ "context summarization assistant"

    assert_receive {:transport_request, 3, "small-model", next}
    assert Enum.any?(next, &Compaction.entry/1)
    assert Enum.take(next, -1) == [ReqLLM.Context.user("second task")]
    assert {:reply, {:sent, _target}} = :gen_server.wait_response(send_request, wait_timeout())
    await_finished(session)
  end

  @tag :with_event_log
  test "resuming restores the switched model, records the change, and leaves the default for new sessions alone",
       context do
    session = start_session(context, tool_call?: false)
    assert :ok = Session.send_prompt(session, "first")
    await_idle(session)

    assert :ok = Session.set_model(session, "openai:other-model", Call.timeout())
    record = Session.session_id(session)
    assert :ok = stop_supervised!({:session, context.suffix})

    assert {:ok, _} = Options.set(context.options_name, :agent_model, "openai:gpt-6.1-sol")
    resumed = start_session(context, tool_call?: false)
    assert Session.model_selection(resumed).route.model_id == "gpt-6.1-sol"
    assert :ok = Session.load_session(resumed, record)
    assert Session.model_selection(resumed).route.model_id == "other-model"
    assert Options.get(context.options_name, :agent_model) == "openai:gpt-6.1-sol"

    assert :ok = EventLog.await_idle(context.journal)
    assert {:ok, db} = EventLog.open_read_connection(db_dir: Path.join(context.dir, "events"))
    assert {:ok, events} = EventLog.events_after(db, record, 0, 1_000)

    assert [%{payload: %{"model" => "other-model"}}] =
             Enum.filter(events, &(&1.event_type == :model_changed))
  end

  test "a switch starts the model at its own thinking level, limited to the levels it supports",
       context do
    session = start_session(context, tool_call?: false)

    overrides = %{"openai/other-model" => "xhigh"}

    assert {:ok, _} =
             Options.set(context.options_name, :agent_thinking_level_model_overrides, overrides)

    assert :ok = Session.set_model(session, "openai:other-model", Call.timeout())
    # The fixture models stop at "high", so "xhigh" is limited to it.
    assert Session.model_selection(session).policy.reasoning.effort == "high"

    assert {:ok, _} = Options.set(context.options_name, :agent_thinking_level, "low")
    assert :ok = Session.set_model(session, "openai:gpt-6.1-sol", Call.timeout())
    assert Session.model_selection(session).policy.reasoning.effort == "low"
  end

  test "choosing a model and a level sets both, and the next switch to that model starts at the level",
       context do
    writer =
      start_supervised!(
        {Minga.Config.Writer, name: nil, path: Path.join(context.dir, "gui_settings.exs")}
      )

    session =
      start_session(context,
        tool_call?: false,
        session_opts: [model_defaults: {context.options_name, writer}]
      )

    target = Session.editor_snapshot(session).connection.target

    assert :ok =
             Session.set_model_and_level_for_target(
               session,
               target,
               "openai:other-model",
               "low",
               Call.timeout()
             )

    assert Session.model_selection(session).route.model_id == "other-model"
    assert Session.model_selection(session).policy.reasoning.effort == "low"

    assert %{"openai/other-model" => "low"} =
             Options.get(context.options_name, :agent_thinking_level_model_overrides)

    # Away and back again: the remembered level wins over the default.
    assert {:ok, _} = Options.set(context.options_name, :agent_thinking_level, "high")
    assert :ok = Session.set_model(session, "openai:gpt-6.1-sol", Call.timeout())
    assert :ok = Session.set_model(session, "openai:other-model", Call.timeout())
    assert Session.model_selection(session).policy.reasoning.effort == "low"
  end

  test "switching from an external provider to a native model applies and remembers the chosen or remembered thinking level",
       context do
    events = Module.concat(__MODULE__, "SwitchRegistryEvents#{context.suffix}")
    registry = Module.concat(__MODULE__, "SwitchRegistry#{context.suffix}")

    start_supervised!({Registry, keys: :duplicate, name: events},
      id: {:ext_events, context.suffix}
    )

    start_supervised!({MingaAgent.ProviderRegistry, name: registry, events: events})
    :ok = MingaAgent.ProviderPacks.Native.register(registry)

    {:ok, reporter} =
      MingaAgent.ProviderRegistry.register_with_reporter(registry,
        id: "levels_ext",
        source: :config,
        module: MingaAgent.Test.LevelProvider,
        display_name: "Levels"
      )

    :ok = MingaAgent.ProviderRegistry.report_status(registry, reporter, {:ready, "signed in"})

    :ok =
      MingaAgent.ProviderRegistry.report_models(registry, reporter, [
        %{
          id: "carbon",
          name: "Gemini 4 Carbon",
          thinking_levels: ["low", "medium", "high"],
          default_thinking_level: "medium"
        }
      ])

    writer =
      start_supervised!(
        {Minga.Config.Writer, name: nil, path: Path.join(context.dir, "gui_settings.exs")}
      )

    session =
      start_session(context,
        tool_call?: false,
        session_opts: [
          provider_registry: registry,
          events_registry: events,
          model_defaults: {context.options_name, writer}
        ]
      )

    assert :ok = Session.set_provider(session, "levels_ext", model: "carbon")
    target = Session.editor_snapshot(session).connection.target

    assert :ok =
             Session.set_model_and_level_for_target(
               session,
               target,
               "openai:other-model",
               "low",
               Call.timeout()
             )

    assert Call.state(session).provider.id == "native"
    assert Session.model_selection(session).route.model_id == "other-model"
    assert Session.model_selection(session).policy.reasoning.effort == "low"

    assert %{"openai/other-model" => "low"} =
             Options.get(context.options_name, :agent_thinking_level_model_overrides)

    assert Options.get(context.options_name, :agent_thinking_level) == "low"

    # Switching from the extension provider without an explicit level also respects remembered overrides.
    assert :ok = Session.set_provider(session, "levels_ext", model: "carbon")
    assert :ok = Session.set_thinking_level(session, "high")
    assert {:ok, _} = Options.set(context.options_name, :agent_thinking_level, "medium")

    ext_target = Session.editor_snapshot(session).connection.target

    assert :ok =
             Session.set_model_for_target(
               session,
               ext_target,
               "openai:other-model",
               Call.timeout()
             )

    assert Session.model_selection(session).policy.reasoning.effort == "low"

    # When no override or default is set, switching to a native model carries the extension's level in use.
    assert :ok = Session.set_provider(session, "levels_ext", model: "carbon")
    assert :ok = Session.set_thinking_level(session, "high")
    assert {:ok, _} = Options.set(context.options_name, :agent_thinking_level, nil)
    ext_target2 = Session.editor_snapshot(session).connection.target

    assert :ok =
             Session.set_model_for_target(
               session,
               ext_target2,
               "openai:gpt-6.1-sol",
               Call.timeout()
             )

    assert Session.model_selection(session).policy.reasoning.effort == "high"
  end

  @tag :private_oauth
  test "a model without usable credentials is refused and the current model stays", context do
    session = start_session(context, tool_call?: false)
    before = Session.model_selection(session)

    # Signing out leaves no usable credential for any route, so cycling has nowhere to go.
    File.rm!(Keyword.fetch!(context.credential_opts, :oauth_path))

    assert {:error, _reason} = Session.cycle_model(session)
    assert {:error, _reason} = Session.set_model(session, "openai:other-model", Call.timeout())
    assert Session.model_selection(session) == before
  end

  # A task that resumes after a yielded request saves a boundary for each request.
  defp await_finished(session) do
    assert_receive {:agent_event, ^session, {:resumable_boundary, _boundary}}
    if Session.editor_snapshot(session).status != :idle, do: await_finished(session)
  end

  # The fixture transport waits in the provider's task for this message.
  defp send_release(session) do
    %{execution: %{task: task}} = Call.state(Session.get_provider(session))
    send(task.pid, :release_transport)
  end

  defp release_request(count) do
    assert_receive {:held_request, ^count, pid}
    send(pid, :release_transport)
  end

  # Reports each model request with the model it went to. The request numbered `hold` waits
  # for `send_release/1`; the first response calls the write tool unless `tool_call?: false`.
  defp client(opts) do
    owner = self()
    calls = :atomics.new(1, [])

    fn model, messages, options ->
      if server_compaction_request?(messages),
        do: server_compaction_reply(owner, messages),
        else: numbered_reply(owner, calls, opts, model, messages, options)
    end
  end

  defp numbered_reply(owner, calls, opts, model, messages, options) do
    count = :atomics.add_get(calls, 1, 1)
    send(owner, {:transport_request, count, model.id, messages})
    send(owner, {:transport_options, count, options})

    if count in List.wrap(Keyword.get(opts, :hold)) do
      send(owner, {:held_request, count, self()})

      receive do
        :release_transport -> :ok
      after
        wait_timeout() -> raise "test did not release Native transport"
      end
    end

    with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
      call? = Keyword.get(opts, :tool_call?, true) and count == 1
      stream_response(model, response_chunks(call?, count, Keyword.take(opts, [:tool_calls])))
    end
  end

  test "send now refuses a queued image when a text-only model is queued, leaving the active turn running",
       context do
    vision =
      ModelSelectionFixture.resolver_opts(model_id: "vision-model")[:models]
      |> Enum.map(&%{&1 | modalities: %{"input" => ["text", "image"], "output" => ["text"]}})

    text_only =
      ModelSelectionFixture.resolver_opts(model_id: "text-only-model")[:models]
      |> Enum.map(&%{&1 | modalities: %{"input" => ["text"], "output" => ["text"]}})

    context = %{
      context
      | resolver_opts:
          Keyword.update!(context.resolver_opts, :models, &Enum.concat(&1, vision ++ text_only))
    }

    session =
      start_session(context,
        model: "openai:vision-model",
        provider_opts: [llm_client: client(hold: 1)]
      )

    id = Session.session_id(session)
    assert :ok = Session.send_prompt(session, "inspect first")
    assert_receive {:transport_request, 1, "vision-model", _messages}

    image_parts = [
      ReqLLM.Message.ContentPart.text("Check this screenshot"),
      ReqLLM.Message.ContentPart.image(<<137, 80, 78, 71>>, "image/png")
    ]

    assert {:queued, :follow_up} = Session.queue_follow_up(session, image_parts)
    assert :ok = Session.set_model(session, "openai:text-only-model", Call.timeout())

    assert_receive {:agent_event, ^session,
                    {:connection_changed,
                     %{queued_model_selection: %{route: %{model_id: "text-only-model"}}}}}

    # Preflight uses the pending text-only model, refusing Send now without stopping the active turn.
    assert {:error, {:images_unsupported, 1}} =
             Session.send_queued_input_now(session, id, {1, 1})

    assert Session.status(session) == :thinking
    assert Session.model_selection(session).route.model_id == "vision-model"
    assert Session.get_queued_messages(session) == {[], [image_parts]}

    # Letting the active turn finish applies the queued model switch and keeps the unsupported image queued.
    send_release(session)
    assert_receive {:agent_event, ^session, {:error, message}}
    assert message =~ "images_unsupported"
    assert Session.model_selection(session).route.model_id == "text-only-model"
    assert Session.get_queued_messages(session) == {[], [image_parts]}
  end

  # Adds "openai:small-model", which has a 50,000-token window.
  defp with_small_model(context) do
    small =
      ModelSelectionFixture.resolver_opts(model_id: "small-model")[:models]
      |> Enum.map(&%{&1 | limits: %{"context" => 50_000, "input" => nil, "output" => 8_192}})

    %{
      context
      | resolver_opts: Keyword.update!(context.resolver_opts, :models, &Enum.concat(&1, small))
    }
  end

  defp text_of(message), do: Enum.map_join(message.content, "", &(&1.text || ""))

  defp with_anthropic(context) do
    template = hd(context.resolver_opts[:models])

    anthropic = %{
      template
      | id: "anthropic/target-model",
        provider: :anthropic,
        provider_model_id: "target-model",
        execution: %{
          text: %{
            supported: true,
            family: "anthropic_messages",
            wire_protocol: "anthropic_messages",
            transport: "http",
            provider_model_id: "target-model",
            base_url: "https://api.anthropic.com",
            path: "/v1/messages"
          }
        }
    }

    resolver_opts =
      context.resolver_opts
      |> Keyword.update!(:models, &Enum.concat(&1, [anthropic]))
      |> Keyword.update!(
        :providers,
        &Enum.concat(&1, [
          %{id: :anthropic, runtime: %{"base_url" => "https://api.anthropic.com"}}
        ])
      )

    credential_opts =
      Keyword.update!(
        context.credential_opts,
        :env,
        &Map.put(&1, "ANTHROPIC_API_KEY", "fixture-key")
      )

    %{context | resolver_opts: resolver_opts, credential_opts: credential_opts}
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
