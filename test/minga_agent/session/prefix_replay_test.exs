defmodule MingaAgent.Session.PrefixReplayTest do
  use MingaAgent.Test.PrefixSessionCase, async: true

  alias Minga.Config.Options
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias MingaAgent.Checklist
  alias MingaAgent.Compaction
  alias MingaAgent.Compaction.BranchSummary
  alias MingaAgent.Credentials
  alias MingaAgent.DraftAttachment
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.InferenceRoute.Message, as: RouteMessage
  alias MingaAgent.InferenceRoute.Request, as: RouteRequest
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ModelGateway
  alias MingaAgent.Providers.Native
  alias MingaAgent.Session
  alias MingaAgent.Session.Continuation
  alias MingaAgent.Session.Outcome
  alias MingaAgent.Session.PrefixStore
  alias MingaAgent.SessionStore
  alias MingaAgent.Test.FixtureInferenceRoute
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.Tool.Registry, as: ToolRegistry
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target
  alias ReqLLM.Context
  alias ReqLLM.StreamChunk

  for model_id <- ["gpt-6.1-sol", "gpt-5.6-luna", "gpt-5.6-terra"] do
    test "#{model_id} preserves its actual wire prefix and opaque reasoning through restart",
         context do
      model_id = unquote(model_id)
      install_write_tool(context)

      resolver_opts =
        ModelSelectionFixture.resolver_opts(model_id: model_id)
        |> Keyword.delete(:credential_snapshot)

      opts = [
        model: "openai:#{model_id}",
        tool_call?: false,
        wire?: true,
        opaque?: true,
        provider_opts: [model_resolver_opts: resolver_opts]
      ]

      session = start_session(context, opts)
      assert :ok = Session.send_prompt(session, "first")
      assert_receive {:transport_request, 1, _messages, _options}
      assert_receive {:wire_request, 1, first_wire}
      await_idle(session)
      record = Session.session_id(session)

      assert {:ok, saved} =
               SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

      captured =
        PrefixStore.resolve(saved.continuation.prefixes, saved.continuation.prefixes.selected)

      {instructions, tools} = wire_prefix(first_wire)
      assert instructions == captured.instructions
      assert Enum.any?(tools, &(&1["name"] == "prefix_write"))

      # Reproduce records written before these routes were qualified without rewriting their evidence.
      restored =
        if model_id == "gpt-6.1-sol" do
          saved
        else
          assert {:ok, historical_prefix} =
                   PrefixStore.candidate(
                     :unknown,
                     captured.instructions,
                     captured.schemas,
                     Map.put(captured.identity, :native_contract, :unknown),
                     captured.skills
                   )

          assert {:ok, :applied, initial} =
                   Continuation.change_prefix(Continuation.new(), historical_prefix)

          user_id =
            Enum.zip(saved.message_ids, saved.messages)
            |> Enum.find_value(fn
              {id, {:user, "first"}} -> id
              _other -> nil
            end)

          assert {:ok, request, active} =
                   Continuation.begin_request(initial, "historical-request", user_id, "first")

          outcome = Outcome.new(request, saved.continuation.messages)
          boundary = List.last(saved.continuation.boundaries)

          assert {:ok, historical} =
                   Continuation.complete(active, outcome, boundary.transcript_id)

          Map.put(saved, :continuation, Continuation.mark_durable(historical))
        end

      restored = Map.put(restored, :model_selection, Call.call(session, :model_selection))

      assert :ok =
               SessionStore.save(restored, context.store_dir, artifact_runtime: context.runtime)

      assert :ok = stop_supervised!({:session, context.suffix})
      restarted = start_session(context, opts)
      assert :ok = Session.load_session(restarted, record)
      assert :ok = Session.send_prompt(restarted, "second")
      assert_receive {:transport_request, 1, second_messages, _options}
      assert_receive {:wire_request, 1, second_wire}
      await_idle(restarted)

      assert Enum.take(second_messages, length(restored.continuation.messages)) ==
               restored.continuation.messages

      assert wire_prefix(second_wire) == {instructions, tools}

      assert Enum.any?(second_wire["input"], fn item ->
               item["type"] == "reasoning" and item["id"] == "rs_fixture_1" and
                 item["encrypted_content"] == "fixture-opaque-1"
             end)

      assert {:ok, final} =
               SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

      assert final.continuation.prefixes == restored.continuation.prefixes

      assert Enum.filter(Session.messages(restarted), &match?({:user, _text}, &1)) ==
               [{:user, "first"}, {:user, "second"}]

      refute_received :callback_built
    end
  end

  test "replacing a gateway installation requires a fresh conversation even after a model handoff",
       context do
    {context, gateway_model, other_gateway_model, replace_installation} =
      gateway_replay_fixture(context)

    session = start_session(context, model: gateway_model, tool_call?: false)
    original_session = Session.session_id(session)
    assert :ok = Session.send_prompt(session, "first synthetic prompt")
    assert_gateway_prompt("first synthetic prompt")
    await_idle(session)

    assert :ok = Session.set_model(session, other_gateway_model, Call.timeout())
    assert :ok = Session.set_model(session, "openai:other-model", Call.timeout())
    assert :ok = Session.send_prompt(session, "portable handoff prompt")
    assert_receive {:transport_request, 1, portable, _options}
    assert Context.user("first synthetic prompt") in portable
    await_idle(session)

    # Returning through another model is allowed when the original installation is still live.
    assert :ok = Session.set_model(session, gateway_model, Call.timeout())
    replace_installation.()

    assert {:error, {:portable_context_transition_required, %{message: message}}} =
             Session.send_prompt(session, "do not send")

    assert message =~ "/new"
    assert_gateway_switch_rejected(session, gateway_model)
    assert_gateway_switch_rejected(session, other_gateway_model)

    assert :ok = Session.set_model(session, "openai:other-model", Call.timeout())

    # The gateway's older response and its provenance survive both the portable handoff and reload.
    assert :ok = stop_supervised!({:session, context.suffix})
    session = start_session(context, tool_call?: false)
    assert :ok = Session.load_session(session, original_session)
    assert_gateway_switch_rejected(session, gateway_model)
    assert_gateway_switch_rejected(session, other_gateway_model)
    refute_received {:fixture_route_request, _, _}

    assert :ok = Session.new_session(session)
    refute Session.session_id(session) == original_session
    assert :ok = Session.set_model(session, gateway_model, Call.timeout())
    assert :ok = Session.send_prompt(session, "fresh synthetic prompt")
    assert_gateway_prompt("fresh synthetic prompt")
    await_idle(session)
  end

  test "portable compaction retains gateway installation evidence through a second compaction and reload",
       context do
    {context, gateway_model, _other_model, replace_installation} = gateway_replay_fixture(context)
    assert {:ok, 1} = Options.set(context.options_name, :agent_compaction_keep_recent_tokens, 1)

    session = start_session(context, model: gateway_model, tool_call?: false)
    record = Session.session_id(session)
    assert :ok = Session.send_prompt(session, "gateway context")
    assert_gateway_prompt("gateway context")
    await_idle(session)

    assert :ok = Session.set_model(session, "openai:gpt-6.1-sol", Call.timeout())

    for prompt <- ["new context", "more new context"] do
      assert {:ok, before} =
               SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

      assert :ok = Session.send_prompt(session, prompt)
      await_boundary_after(session, before.continuation.revision)
      assert {:ok, _summary} = Session.compact(session, focus: "keep the synthetic context")
    end

    assert_receive {:transport_request, 1, _before_compaction, _options}

    assert {:ok, saved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    [_system, summary | kept] = saved.continuation.messages
    assert %{"summary" => summary_text} = Compaction.entry(summary)
    assert summary_text =~ "finished"
    gateway_reply = Context.assistant("synthetic gateway response")
    refute Enum.any?(kept, &(&1.content == gateway_reply.content))

    assert :ok = stop_supervised!({:session, context.suffix})
    reopened = start_session(context, tool_call?: false)
    assert :ok = Session.load_session(reopened, record)

    assert :ok = Session.send_prompt(reopened, "read the compacted history")
    assert_receive {:transport_request, 1, outbound, _options}

    assert %ReqLLM.Message{} =
             sent_summary = Enum.find(outbound, &(&1.content == summary.content))

    refute inspect(sent_summary.metadata) =~ gateway_connection_id(1)
    await_boundary_after(reopened, saved.continuation.revision)

    assert :ok = Session.set_model(reopened, gateway_model, Call.timeout())
    assert :ok = Session.set_model(reopened, "openai:gpt-6.1-sol", Call.timeout())

    replace_installation.()
    assert_gateway_switch_rejected(reopened, gateway_model)
  end

  test "branch summarization refuses a historical prefix different from Native's binding",
       context do
    {context, gateway_model, _other_model, replace_installation} = gateway_replay_fixture(context)
    {session, shared_turn} = seed_gateway_summary_history(context, gateway_model)

    assert {:ok, _message} = Session.branch_at(session, shared_turn)
    assert :ok = Session.set_model(session, "openai:gpt-6.1-sol", Call.timeout())
    replace_installation.()
    assert :ok = Session.set_model(session, gateway_model, Call.timeout())
    assert :ok = Session.switch_branch(session, 1)
    assert {:user, "abandoned synthetic work"} in Session.messages(session)

    assert {:ok, :started} = Session.branch_at(session, shared_turn, summarize: true)
    HandledObserver.await(session, &is_nil(&1.compaction))

    assert {:system, "Branch summary failed:" <> message, :error} =
             Enum.find(
               Session.messages(session),
               &match?({:system, "Branch summary failed:" <> _, :error}, &1)
             )

    assert message =~ "gateway work"
    assert message =~ "/new"
    assert {:user, "abandoned synthetic work"} in Session.messages(session)
    refute_received {:fixture_route_request, _, _}
  end

  for kind <- [:portable, :branch] do
    test "#{kind} summaries retain their producing gateway even without gateway source evidence",
         context do
      {context, gateway_model, _other_model, replace_installation} =
        gateway_replay_fixture(context)

      {session, shared_turn} = seed_gateway_summary_history(context, gateway_model)

      {entry, source_text} =
        summarize_gateway_history(unquote(kind), session, shared_turn, context.options_name)

      assert_receive {:fixture_route_request, _model,
                      %RouteRequest{
                        conversation: %{purpose: :summary},
                        messages: [%RouteMessage{content: [{:text, prompt}]}]
                      }}

      assert prompt =~ source_text

      assert {:ok, saved} =
               SessionStore.load(Session.session_id(session), context.store_dir,
                 artifact_runtime: context.runtime
               )

      assert %ReqLLM.Message{} =
               summary =
               Enum.find(saved.continuation.messages, &(entry.(&1) != nil))

      assert :ok = Session.set_model(session, "openai:gpt-6.1-sol", Call.timeout())

      assert {:ok, switched} =
               SessionStore.load(Session.session_id(session), context.store_dir,
                 artifact_runtime: context.runtime
               )

      assert :ok = Session.send_prompt(session, "Read the synthetic summary")
      assert_receive {:transport_request, 1, outbound, _options}
      assert %ReqLLM.Message{} = sent = Enum.find(outbound, &(&1.content == summary.content))
      refute inspect(sent.metadata) =~ gateway_connection_id(1)
      await_boundary_after(session, switched.continuation.revision)

      replace_installation.()
      assert_gateway_switch_rejected(session, gateway_model)
      refute_received {:fixture_route_request, _, _}
    end
  end

  test "the selected gateway rejects a branch summary from a replaced installation", context do
    {context, gateway_model, _other_model, replace_installation} = gateway_replay_fixture(context)
    session = start_session(context, model: gateway_model, tool_call?: false)

    assert :ok = Session.send_prompt(session, "old branch work")
    assert_gateway_prompt("old branch work")
    await_idle(session)

    assert {:ok, old} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    assert {:ok, prepared} = BranchSummary.prepare(old.continuation.messages, nil)
    summary = BranchSummary.message("A synthetic summary of the old branch", prepared)

    replace_installation.()
    assert :ok = Session.new_session(session)
    assert :ok = Session.set_model(session, gateway_model, Call.timeout())
    assert :ok = Session.send_prompt(session, "work on the replacement gateway")
    assert_gateway_prompt("work on the replacement gateway")
    await_idle(session)

    assert {:ok, current} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    # The current prefix matches Native's binding, but the actual source history does not.
    prefixes = current.continuation.prefixes
    prefix = PrefixStore.resolve(prefixes, prefixes.selected)
    provider = Session.get_provider(session)
    assert {:ok, admit} = Native.compaction_summarizer(provider, prefix)
    assert {:error, reason} = admit.([summary])
    assert reason =~ "gateway work"
    assert reason =~ "/new"

    # Model selection is already settled when a branch summary is added to its continuation.
    id = Continuation.next_boundary_floor(current.continuation)
    assert {:ok, branched} = Continuation.seed_messages(current.continuation, [summary], id)

    assert {:ok, request, _active} =
             Continuation.begin_request(branched, "branch-replay", id + 1, "continue")

    assert {:error, reason} = Native.send_prompt(provider, request)
    assert reason =~ "gateway work"
    assert reason =~ "/new"
    refute_received {:fixture_route_request, _, _}
  end

  defp summarize_gateway_history(:portable, session, _turn, options) do
    assert {:ok, 1} = Options.set(options, :agent_compaction_keep_recent_tokens, 1)

    assert {:ok, "synthetic gateway response"} =
             Session.compact(session, focus: "Summarize the synthetic history")

    {&Compaction.entry/1, "shared synthetic work"}
  end

  defp summarize_gateway_history(:branch, session, turn, _options) do
    assert {:ok, :started} = Session.branch_at(session, turn, summarize: true)
    HandledObserver.await(session, &is_nil(&1.compaction))
    {&BranchSummary.entry/1, "abandoned synthetic work"}
  end

  defp seed_gateway_summary_history(context, gateway_model) do
    session = start_session(context, tool_call?: false)
    assert :ok = Session.set_model(session, gateway_model, Call.timeout())
    assert :ok = Session.seed_messages(session, [{:user, "shared synthetic work"}])
    assert :ok = Session.seed_messages(session, [{:user, "abandoned synthetic work"}])

    turn =
      Enum.find_index(Session.messages(session), &match?({:user, "shared synthetic work"}, &1))

    {session, turn}
  end

  test "retained stopped input pins the original gateway before any assistant response",
       context do
    {context, gateway_model, _other_model, replace_installation} =
      gateway_replay_fixture(context, [{:block_after, []}])

    session = start_session(context, model: gateway_model, tool_call?: false)
    record = Session.session_id(session)
    assert :ok = Session.send_prompt(session, "pending gateway input")
    assert_gateway_prompt("pending gateway input")
    assert_receive {:fixture_route_blocked, _model}

    %{stop_target: stop_target} = Session.editor_snapshot(session)
    assert :ok = Session.stop_turn(session, stop_target)
    assert_receive {:fixture_route_cancelled, _model}
    assert :ok = Session.set_model(session, "openai:other-model", Call.timeout())

    assert :ok = stop_supervised!({:session, context.suffix})
    reopened = start_session(context, tool_call?: false)
    assert :ok = Session.load_session(reopened, record)
    assert {:user, "pending gateway input"} in Session.messages(reopened)

    replace_installation.()
    assert_gateway_switch_rejected(reopened, gateway_model)
  end

  defp gateway_replay_fixture(context, steps \\ nil) do
    registry = :"replay_gateway_routes_#{context.suffix}"
    start_supervised!({InferenceRouteRegistry, name: registry})

    {:ok, gateway} = ModelGateway.new(:work, base_url: "https://owned-fixture.example.invalid/v1")
    route_id = ModelGateway.route_id(gateway)
    model_id = "gateway-replay-#{context.suffix}"
    other_id = "other-#{model_id}"
    models = Enum.map([model_id, other_id], &FixtureInferenceRoute.model(id: &1))

    {:ok, reporter} =
      InferenceRouteRegistry.register(
        registry,
        [
          source: {:bundle, :model_gateways},
          id: route_id,
          module: FixtureInferenceRoute,
          display_name: gateway.name
        ],
        config: [models: models]
      )

    :ok = InferenceRouteRegistry.report_status(registry, reporter, {:ready, gateway.base_url})

    reply = {:events, [{:text, "synthetic gateway response"}, {:finish, :stop}]}
    {:ok, _script} = FixtureInferenceRoute.script(model_id, steps || [reply, reply])

    installation = fn generation ->
      %{
        "routes" => %{
          route_id => %{
            "env" => %{
              "MINGA_GATEWAY_URL" => gateway.base_url,
              "MINGA_GATEWAY_TOKEN" => "synthetic-token-#{generation}",
              "MINGA_GATEWAY_CONNECTION" => gateway_connection_id(generation),
              "FIXTURE_ACCOUNT" => gateway.base_url
            }
          }
        }
      }
    end

    credentials = start_supervised!({Agent, fn -> installation.(1) end})

    credential_opts =
      context.credential_opts
      |> Keyword.delete(:config_dir)
      |> Keyword.put(:credentials_reader, fn _path -> {:ok, Agent.get(credentials, & &1)} end)

    resolver_opts = Keyword.put(context.resolver_opts, :inference_routes, registry)
    context = %{context | credential_opts: credential_opts, resolver_opts: resolver_opts}
    replace_installation = fn -> Agent.update(credentials, fn _old -> installation.(2) end) end
    {context, "#{route_id}:#{model_id}", "#{route_id}:#{other_id}", replace_installation}
  end

  defp gateway_connection_id(generation),
    do: Base.url_encode64(<<generation::128>>, padding: false)

  defp await_boundary_after(session, previous_revision) do
    assert_receive {:agent_event, ^session, {:resumable_boundary, revision}}
                   when revision > previous_revision

    assert Session.editor_snapshot(session).status == :idle
  end

  defp assert_gateway_prompt(text) do
    assert_receive {:fixture_route_request, _model,
                    %RouteRequest{
                      messages: [%RouteMessage{role: :user, content: [{:text, ^text}]}]
                    }}
  end

  defp assert_gateway_switch_rejected(session, target) do
    unchanged_selection = Session.model_selection(session)
    unchanged_messages = Session.messages(session)

    assert {:error, reason} = Session.set_model(session, target, Call.timeout())
    assert reason =~ "gateway work"
    assert reason =~ "/new"
    assert Session.model_selection(session) == unchanged_selection
    assert Session.messages(session) == unchanged_messages
  end

  defp wire_prefix(%{"instructions" => instructions, "tools" => tools}),
    do: {instructions, tools}

  defp wire_prefix(%{"input" => input, "reasoning" => %{"context" => "all_turns"}} = wire) do
    refute Map.has_key?(wire, "instructions")
    refute Map.has_key?(wire, "tools")

    assert [
             %{"type" => "additional_tools", "role" => "developer", "tools" => tools},
             %{
               "type" => "message",
               "role" => "developer",
               "content" => [%{"type" => "input_text", "text" => instructions}]
             }
             | _
           ] = input

    {instructions, tools}
  end

  test "reopening at Native's tool handoff restores steering once and leaves Queue Next pending",
       context do
    install_write_tool(context)

    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{"prefix_write" => :ask})

    session = start_session(context, hold_transport: 2)
    assert :ok = Session.send_prompt(session, "write once")

    assert_receive {:agent_event, ^session,
                    {:approval_pending, %Public{target: %Target{} = approval_target}}}

    assert {:queued, :steering} = Session.send_prompt(session, "steer now")
    record = Session.session_id(session)
    opts = [artifact_runtime: context.runtime]

    draft = %DraftSnapshot{
      text: "after this turn",
      cursor: {0, 0},
      paste_blocks: [],
      attachments: []
    }

    assert {:ok, 1, attachment} =
             SessionStore.attach_text(
               record,
               0,
               draft,
               {:selection, "note.ex", "note.ex", "original bytes"},
               context.store_dir,
               opts
             )

    assert {:ok, target} = Session.queue_target(session, record)
    token = "queue-submission-token01"
    shown = [DraftAttachment.identity(attachment)]

    assert {:ok, {2, ^token, :follow_up, 2}} =
             Session.submit_queued_draft(
               session,
               target,
               :follow_up,
               {1, token, shown, draft.text},
               draft.text
             )

    assert {:ok, 2, nil} = SessionStore.read_presentation(record, context.store_dir, opts)
    refute_received {:agent_event, ^session, :queues_recalled}
    assert :ok = Session.respond_to_approval(session, approval_target, :approve)

    assert_receive {:transport_request, 2, messages, _options}

    assert %ReqLLM.Message{role: :user, content: [%{text: "steer now"}]} = List.last(messages)

    # The steering message left the queue in the middle of the turn: its viewers are told.
    assert_receive {:agent_event, ^session, :queues_recalled}

    refute Enum.any?(messages, fn message ->
             Enum.any?(message.content || [], &match?(%{text: "after this turn"}, &1))
           end)

    assert :ok = stop_supervised!({:session, context.suffix})
    restored = start_session(context, tool_call?: false)
    assert :ok = Session.load_session(restored, record)

    assert {[], [[%{text: "after this turn"}, %{text: retained}]]} =
             Session.get_queued_messages(restored)

    assert retained =~ "original bytes"

    assert {:ok, saved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert saved.continuation.tool_checkpoint == nil

    assert Enum.count(saved.continuation.messages, fn
             %ReqLLM.Message{role: :user, content: [%{text: "steer now"}]} -> true
             _ -> false
           end) == 1

    refute_receive {:transport_request, 3, _, _}, 0

    newer = %DraftSnapshot{draft | text: "new composer text", cursor: {0, 4}}
    assert {:ok, 3} = SessionStore.save_presentation(record, 2, newer, context.store_dir, opts)
    stale_recall = make_ref()

    assert :ok =
             Session.request_composer_draft(
               restored,
               record,
               stale_recall,
               {:recall, 2, newer, :keep_running}
             )

    assert_receive {:composer_draft_result, ^restored, ^record, ^stale_recall,
                    {:error, {:stale_draft_revision, 3}}}

    current = %DraftSnapshot{newer | text: "not yet autosaved"}
    recall = make_ref()

    assert :ok =
             Session.request_composer_draft(
               restored,
               record,
               recall,
               {:recall, 3, current, :keep_running}
             )

    assert_receive {:composer_draft_result, ^restored, ^record, ^recall, {:ok, 4, recalled}}

    assert recalled.text == "after this turn\n\nnot yet autosaved"
    assert recalled.cursor == {2, 4}
    assert recalled.attachments == [attachment]
    assert Session.get_queued_messages(restored) == {[], []}
    assert {:ok, 4, ^recalled} = SessionStore.read_presentation(record, context.store_dir, opts)

    assert {:ok, ^attachment, "original bytes"} =
             SessionStore.read_draft_attachment(record, hd(shown), context.store_dir, opts)
  end

  test "failed prefix persistence retains the previous record and effective skills", context do
    write_skill(context, "first")
    write_skill(context, "second")
    session = start_session(context)
    assert {:ok, _skill} = Session.activate_skill(session, "first")
    record = Session.session_id(session)

    assert {:ok, original} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    directory = SessionStore.sessions_dir(context.store_dir)
    backup = directory <> ".saved"
    assert :ok = File.rename(directory, backup)
    File.write!(directory, "blocked fixture directory")
    assert {:error, {:prefix_persistence_failed, _}} = Session.activate_skill(session, "second")
    assert {:ok, _skills, ["first"]} = Session.list_skills(session)
    assert :ok = File.rm(directory)
    assert :ok = File.rename(backup, directory)

    assert {:ok, saved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert saved.continuation == original.continuation
    assert {:ok, _skill} = Session.activate_skill(session, "second")
    assert {:ok, _skills, ["first", "second"]} = Session.list_skills(session)
    refute_receive {:transport_request, _count, _messages, _options}, 0
  end

  test "an unqualified route keeps active tool signatures but projects retained history on the next turn",
       context do
    install_write_tool(context)

    resolver_opts =
      ModelSelectionFixture.resolver_opts(
        model_id: "gpt-6.1-sol",
        provider_model_id: "unqualified-native-route"
      )
      |> Keyword.delete(:credential_snapshot)

    session =
      start_session(context, opaque?: true, provider_opts: [model_resolver_opts: resolver_opts])

    assert :ok = Session.send_prompt(session, "first")
    await_done(session)
    assert_receive {:transport_request, 1, _messages, _options}
    assert_receive {:transport_request, 2, _messages, _options}
    assert :ok = Session.send_prompt(session, "second")
    await_idle(session)
    assert_receive {:transport_request, 3, messages, _options}
    assert Enum.any?(messages, &(&1.role == :tool and &1.tool_call_id == "prefix-call"))
    assert Enum.all?(messages, &(&1.reasoning_details == nil))

    assert Enum.filter(Session.messages(session), &match?({:user, _}, &1)) == [
             {:user, "first"},
             {:user, "second"}
           ]

    assert File.read!(target(context)) == "written\n"
  end

  test "a rejected first request can recover by selecting another model without clearing its prompt",
       context do
    attempts = :atomics.new(1, [])
    owner = self()

    client = fn model, messages, options ->
      case :atomics.add_get(attempts, 1, 1) do
        1 ->
          {:error, :model_not_found}

        _ ->
          with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
            send(owner, {:recovered_request, model, messages})

            stream_response(model, [
              StreamChunk.text("recovered"),
              StreamChunk.meta(%{finish_reason: :stop})
            ])
          end
      end
    end

    session = start_session(context, provider_opts: [llm_client: client])
    assert :ok = Session.send_prompt(session, "first rejected prompt")
    assert_receive {:agent_event, ^session, {:error, _message}}
    assert_receive {:agent_event, ^session, {:resumable_boundary, _boundary}}
    record = Session.session_id(session)
    assert :ok = Session.set_model(session, "openai:other-model", Call.timeout())
    assert Session.editor_snapshot(session).model_selection.route.model_id == "other-model"
    assert :ok = Session.send_prompt(session, "try again")
    await_idle(session)
    assert_receive {:recovered_request, model, messages}
    assert model.id == "other-model"

    assert Enum.filter(messages, &(&1.role == :user)) == [
             ReqLLM.Context.user("first rejected prompt"),
             ReqLLM.Context.user("try again")
           ]

    assert Session.session_id(session) == record
  end

  test "a PDF handoff rejects an image-only transport without saving and preserves bytes on a compatible route",
       context do
    credential_opts =
      Keyword.update!(
        context.credential_opts,
        :env,
        &Map.merge(&1, %{
          "OPENAI_API_KEY" => "fixture-openai-key",
          "OPENROUTER_API_KEY" => "fixture-openrouter-key"
        })
      )

    template = hd(context.resolver_opts[:models])

    router_model = %{
      template
      | id: "openrouter/router-document",
        provider: :openrouter,
        provider_model_id: "router-document",
        execution: %{
          text: %{
            supported: true,
            family: "openai_chat_compatible",
            wire_protocol: "openai_chat",
            transport: "http",
            provider_model_id: "router-document",
            base_url: "https://openrouter.ai/api/v1",
            path: "/chat/completions"
          }
        }
    }

    resolver_opts =
      context.resolver_opts
      |> Keyword.update!(:models, &(&1 ++ [router_model]))
      |> Keyword.update!(
        :providers,
        &(&1 ++ [%{id: :openrouter, runtime: %{"base_url" => "https://openrouter.ai/api/v1"}}])
      )

    context = %{context | credential_opts: credential_opts, resolver_opts: resolver_opts}

    candidates =
      MingaAgent.ModelResolver.candidates(
        Keyword.put(
          context.resolver_opts,
          :credential_snapshot,
          Credentials.snapshot(credential_opts)
        )
      )

    source =
      Enum.find(
        candidates,
        &(&1.selection.route.request_provider == :openai_codex and
            &1.selection.route.model_id == "gpt-6.1-sol")
      )

    incompatible = Enum.find(candidates, &(&1.selection.route.request_provider == :openai))

    compatible =
      Enum.find(
        candidates,
        &(&1.selection.route.request_provider == :openai_codex and
            &1.selection.route.model_id == "other-model")
      )

    router = Enum.find(candidates, &(&1.selection.route.request_provider == :openrouter))
    owner = self()
    attempts = :atomics.new(1, [])

    client = fn model, messages, options ->
      count = :atomics.add_get(attempts, 1, 1)
      send(owner, {:transport_request, count, messages, options})

      if model.provider == :openrouter do
        {:ok, request} =
          ReqLLM.Providers.OpenRouter.prepare_request(
            :chat,
            model,
            messages,
            Keyword.delete(options, :on_finch_request)
          )

        wire =
          request
          |> ReqLLM.Providers.OpenRouter.encode_body()
          |> Req.Steps.encode_body()
          |> Map.fetch!(:body)
          |> IO.iodata_to_binary()
          |> JSON.decode!()

        send(owner, {:openrouter_request, wire})
      end

      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options),
           do: stream_response(model, response_chunks(false, count, []))
    end

    session =
      start_session(context,
        model: MingaAgent.ModelSelection.id(source.selection),
        tool_call?: false,
        provider_opts: [llm_client: client]
      )

    assert :ok = Session.set_model(session, source.selection, Call.timeout())
    file = ReqLLM.Message.ContentPart.file("%PDF-1.7\nfixture", "notes.pdf", "application/pdf")

    assert :ok =
             Session.send_prompt(session, [
               ReqLLM.Message.ContentPart.text("read this document"),
               file
             ])

    await_idle(session)
    assert_receive {:transport_request, 1, _messages, _options}
    record = Session.session_id(session)
    before_selection = Session.editor_snapshot(session).model_selection
    before_messages = Session.messages(session)

    assert {:ok, before_record} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert {:error, reason} = Session.set_model(session, incompatible.selection, Call.timeout())
    assert reason =~ "application/pdf"
    assert Session.editor_snapshot(session).model_selection == before_selection
    assert Session.messages(session) == before_messages

    assert {:ok, rejected_record} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert rejected_record.model_selection == before_record.model_selection
    assert rejected_record.continuation == before_record.continuation

    assert :ok = Session.set_model(session, compatible.selection, Call.timeout())
    assert :ok = Session.send_prompt(session, "continue on the compatible model")
    await_idle(session)
    assert_receive {:transport_request, 2, messages, _options}
    assert Enum.any?(messages, &(file in &1.content))

    assert {:ok, saved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert Enum.any?(saved.continuation.messages, &(file in &1.content))

    assert :ok = Session.set_model(session, router.selection, Call.timeout())

    for prompt <- ["continue with OpenRouter", "keep the document on the next turn"] do
      assert :ok = Session.send_prompt(session, prompt)
      await_idle(session)
      assert_receive {:openrouter_request, wire}

      content =
        Enum.flat_map(wire["messages"], fn message ->
          Enum.filter(List.wrap(message["content"]), &is_map/1)
        end)

      expected_data = "data:application/pdf;base64," <> Base.encode64(file.data)

      assert Enum.any?(
               content,
               &match?(
                 %{
                   "type" => "file",
                   "file" => %{"filename" => "notes.pdf", "file_data" => ^expected_data}
                 },
                 &1
               )
             )
    end
  end

  test "a timed-out model preview cannot leave a late reservation blocking future selections",
       context do
    session = start_session(context, tool_call?: false)
    provider = Session.get_provider(session)
    %{prefix_preview_timeout: timeout} = Call.state(session)
    Call.replace_state(session, &%{&1 | prefix_preview_timeout: 0})
    :ok = :sys.suspend(provider)

    try do
      assert {:error, {:provider_unavailable, {:timeout, _call}}} =
               Session.set_model(session, "openai:other-model", 10_000)
    after
      :sys.resume(provider)
    end

    Call.replace_state(session, &%{&1 | prefix_preview_timeout: timeout})
    assert :ok = Session.set_model(session, "openai:other-model", Call.timeout())
    assert Session.editor_snapshot(session).model_selection.route.model_id == "other-model"
    assert Session.get_provider(session) == provider
  end

  test "a historical branch rejects a mismatched model without changing history, then resumes exactly",
       context do
    session = start_session(context, tool_call?: false, opaque?: true)
    assert :ok = Session.send_prompt(session, "first")
    await_idle(session)
    assert :ok = Session.send_prompt(session, "second")
    await_idle(session)
    assert_receive {:transport_request, 1, _messages, _options}
    assert_receive {:transport_request, 2, _messages, _options}

    first_answer =
      Enum.find_index(Session.messages(session), &match?({:assistant, "finished"}, &1))

    assert {:ok, _message} = Session.branch_at(session, first_answer)
    assert :ok = Session.set_model(session, "openai:other-model", Call.timeout())
    current = Session.messages(session)
    assert {:error, message} = Session.switch_branch(session, 0)
    assert message =~ "another model"
    assert Session.messages(session) == current
    assert Session.editor_snapshot(session).model_selection.route.model_id == "other-model"
    assert :ok = Session.set_model(session, "openai:gpt-6.1-sol", Call.timeout())
    assert :ok = Session.switch_branch(session, 0)
    assert :ok = Session.send_prompt(session, "third")
    await_idle(session)
    assert_receive {:transport_request, 3, messages, _options}

    assert Enum.any?(messages, fn message ->
             Enum.any?(message.reasoning_details || [], &(&1.signature == "fixture-opaque-2"))
           end)
  end

  test "a fork before a follow-up prompt restores its own checklist through restart",
       context do
    requests = :atomics.new(1, [])
    task = %{"id" => "verify", "description" => "Verify the build"}

    client = fn model, messages, options ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
        chunks =
          case :atomics.add_get(requests, 1, 1) do
            1 ->
              args = %{"expected_revision" => 0, "tasks" => [Map.put(task, "status", "done")]}
              response_chunks(true, 1, tool_calls: [{"todo_write", args, "branch-initial"}])

            3 ->
              args = %{"expected_revision" => 1, "tasks" => [Map.put(task, "status", "blocked")]}
              response_chunks(true, 3, tool_calls: [{"todo_write", args, "branch-later"}])

            count ->
              response_chunks(false, count, [])
          end

        stream_response(model, chunks)
      end
    end

    session = start_session(context, provider_opts: [llm_client: client])
    assert :ok = Session.send_prompt(session, "Finish the task")
    await_done(session, "todo_write")

    first_answer =
      Enum.find_index(Session.messages(session), &match?({:assistant, "finished"}, &1))

    assert :ok = Session.send_prompt(session, "Update the checklist")
    await_done(session, "todo_write")

    assert [{:user, "Finish the task"}, {:user, "Update the checklist"}] =
             Enum.filter(Session.messages(session), &match?({:user, _}, &1))

    assert {2, [%{id: "verify", status: :blocked}]} =
             Checklist.snapshot(Session.editor_snapshot(session).checklist)

    assert {:ok, _message} = Session.branch_at(session, first_answer)

    assert {1, [%{id: "verify", status: :done}]} =
             Checklist.snapshot(Session.editor_snapshot(session).checklist)

    record = Session.session_id(session)
    assert :ok = stop_supervised!({:session, context.suffix})

    session = start_session(context, tool_call?: false)
    assert :ok = Session.load_session(session, record)

    assert {1, [%{id: "verify", status: :done}]} =
             Checklist.snapshot(Session.editor_snapshot(session).checklist)

    assert :ok = Session.switch_branch(session, 0)

    assert {2, [%{id: "verify", status: :blocked}]} =
             Checklist.snapshot(Session.editor_snapshot(session).checklist)
  end

  test "a rejected model change during provider backoff preserves the scheduled restart",
       context do
    session =
      start_session(context,
        tool_call?: false,
        session_opts: [
          provider_restart_backoff_base_ms: 30_000,
          provider_restart_backoff_max_ms: 30_000
        ]
      )

    provider = Session.get_provider(session)
    monitor = Process.monitor(provider)
    Process.exit(provider, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^provider, :killed}
    assert_receive {:agent_event, ^session, {:error, _message}}
    # This assertion checks the provider lifecycle's owned timer, not editor presentation state.
    {timer, token} =
      Call.state(session).provider |> MingaAgent.Session.ProviderLifecycle.retry_timer()

    directory = SessionStore.sessions_dir(context.store_dir)
    File.mkdir_p!(Path.dirname(directory))
    File.write!(directory, "blocked fixture directory")
    assert {:error, _reason} = Session.set_model(session, "openai:other-model", Call.timeout())
    assert is_integer(Process.read_timer(timer))
    assert Session.editor_snapshot(session).model_selection.route.model_id == "gpt-6.1-sol"
    assert :ok = File.rm(directory)
    send(session, {:start_provider, token})
    assert is_pid(Session.get_provider(session))
    assert :ok = Session.set_model(session, "openai:other-model", Call.timeout())
    assert Session.editor_snapshot(session).model_selection.route.model_id == "other-model"
  end

  test "switching from Codex to Anthropic sends completed tools but no foreign replay state",
       context do
    install_write_tool(context)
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
      |> Keyword.update!(:models, &(&1 ++ [anthropic]))
      |> Keyword.update!(
        :providers,
        &(&1 ++ [%{id: :anthropic, runtime: %{"base_url" => "https://api.anthropic.com"}}])
      )

    credential_opts =
      Keyword.update!(
        context.credential_opts,
        :env,
        &Map.put(&1, "ANTHROPIC_API_KEY", "fixture-key")
      )

    context = %{context | resolver_opts: resolver_opts, credential_opts: credential_opts}
    owner = self()
    attempts = :atomics.new(1, [])

    client = fn model, messages, options ->
      count = :atomics.add_get(attempts, 1, 1)

      if model.provider == :anthropic do
        {:ok, request} =
          ReqLLM.Providers.Anthropic.prepare_request(
            :chat,
            model,
            messages,
            Keyword.delete(options, :on_finch_request)
          )

        wire =
          request
          |> ReqLLM.Providers.Anthropic.encode_body()
          |> Req.Steps.encode_body()
          |> Map.fetch!(:body)
          |> IO.iodata_to_binary()
          |> JSON.decode!()

        send(owner, {:anthropic_request, wire})
      end

      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options),
           do: stream_response(model, response_chunks(count == 1, count, opaque?: true))
    end

    session = start_session(context, provider_opts: [llm_client: client])
    assert :ok = Session.send_prompt(session, "inspect the project")
    await_done(session)
    assert :ok = Session.set_model(session, "anthropic:target-model", Call.timeout())
    assert Session.editor_snapshot(session).model_selection.route.request_provider == :anthropic
    assert :ok = Session.send_prompt(session, "continue with Anthropic")
    await_idle(session)
    assert_receive {:anthropic_request, wire}
    assert wire["model"] == "target-model"

    content =
      Enum.flat_map(wire["messages"], fn message ->
        Enum.filter(List.wrap(message["content"]), &is_map/1)
      end)

    assert Enum.any?(content, &(&1["type"] == "tool_use" and &1["name"] == "prefix_write"))

    assert Enum.any?(
             content,
             &(&1["type"] == "tool_result" and &1["tool_use_id"] == "prefix-call")
           )

    refute JSON.encode!(wire) =~ "fixture-opaque"
    refute Enum.any?(content, &(&1["type"] == "thinking"))
    assert File.read!(target(context)) == "written\n"
  end

  test "model switching preserves completed tools and resumes the same conversation after restart",
       context do
    write_skill(context, "selected")
    install_write_tool(context)
    session = start_session(context, opaque?: true)
    assert :ok = Session.send_prompt(session, "first turn")
    await_done(session)
    assert_receive {:transport_request, 1, _messages, _options}
    assert_receive {:transport_request, 2, _messages, _options}
    record = Session.session_id(session)

    assert {:ok, saved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert :ok = Session.set_model(session, "openai:other-model", Call.timeout())
    assert Session.editor_snapshot(session).model_selection.route.model_id == "other-model"
    assert Session.session_id(session) == record

    assert {:ok, switched} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert Enum.any?(
             switched.continuation.messages,
             &(&1.role == :tool and &1.tool_call_id == "prefix-call")
           )

    # The stored history is not rewritten; each request converts it for its own model.
    assert tl(switched.continuation.messages) == tl(saved.continuation.messages)
    assert Enum.any?(switched.continuation.messages, &(&1.reasoning_details not in [nil, []]))

    assert :ok = stop_supervised!({:session, context.suffix})
    session = start_session(context, model: "openai:other-model", tool_call?: false)
    assert :ok = Session.load_session(session, record)
    assert :ok = Session.send_prompt(session, "continue on the selected model")
    await_idle(session)
    assert_receive {:transport_request, 1, messages, _options}

    assert Enum.any?(messages, &(&1.role == :tool and &1.tool_call_id == "prefix-call"))
    assert Enum.all?(messages, &(&1.reasoning_details == nil))

    refute Enum.any?(messages, fn message ->
             Enum.any?(message.content, &(&1.type == :thinking))
           end)

    assert List.last(messages) == ReqLLM.Context.user("continue on the selected model")
    assert File.read!(target(context)) == "written\n"

    assert {:error, {:portable_context_transition_required, _}} =
             Session.activate_skill(session, "selected")

    assert {:ok, before_new} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert :ok = Session.new_session(session)
    refute Session.session_id(session) == record

    assert {:ok, preserved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert preserved.continuation == before_new.continuation
    assert {:ok, _skill} = Session.activate_skill(session, "selected")
  end

  test "outgoing requests freeze schema order and selected instructions without optional default tools",
       context do
    File.write!(
      Path.join(context.project, "AGENTS.md"),
      "Selected project instructions for this fixture."
    )

    install_write_tool(context)
    session = start_session(context, wire?: true)
    assert :ok = Session.send_prompt(session, "write once")
    assert_receive {:transport_request, 1, messages, options}
    names = Enum.map(options[:tools], & &1.name)
    assert names == Enum.sort(names)
    assert "todo_read" in names
    assert "todo_write" in names

    refute Enum.any?(
             names,
             &(&1 in [
                 "memory_write",
                 "memory_read",
                 "describe_runtime",
                 "describe_tools",
                 "cycle_model",
                 "notebook_read",
                 "notebook_write"
               ])
           )

    assert Enum.map_join(hd(messages).content, "", &(&1.text || "")) =~
             "Selected project instructions for this fixture."

    assert_receive {:transport_request, 2, next_messages, next_options}
    assert next_options[:tools] == options[:tools]
    assert Enum.take(next_messages, length(messages)) == messages
    await_done(session)
    assert_receive {:wire_request, 1, first_wire}
    assert_receive {:wire_request, 2, next_wire}
    assert Enum.map(first_wire["tools"], & &1["name"]) == names
    assert next_wire["tools"] == first_wire["tools"]
    assert next_wire["instructions"] == first_wire["instructions"]
    assert first_wire["instructions"] =~ "Selected project instructions for this fixture."
    refute first_wire["instructions"] =~ "notebook_write"
    assert Enum.take(next_wire["input"], length(first_wire["input"])) == first_wire["input"]
  end

  test "the model reads the checklist after compaction and restart and rejects a stale write",
       context do
    items = [
      %{
        "id" => "build",
        "description" => "Build the editor",
        "status" => "done",
        "note" => "Build passed"
      },
      %{
        "id" => "verify",
        "description" => "Verify on hardware",
        "status" => "blocked",
        "note" => "Hardware unavailable"
      }
    ]

    session =
      start_session(context,
        tool_calls: [
          {"todo_write", %{"expected_revision" => 0, "tasks" => items}, "checklist-first"}
        ]
      )

    assert :ok = Session.send_prompt(session, "Save the task state")
    await_done(session, "todo_write")
    assert_receive {:transport_request, 2, written, _options}

    assert %{"revision" => 1, "durable" => true, "task_count" => 2} =
             tool_json(written, "checklist-first")

    Enum.each(1..3, fn turn ->
      assert :ok = Session.send_prompt(session, "Ordinary turn #{turn}")
      await_idle(session)
    end)

    # A tiny keep budget summarizes everything older, the checklist tool exchange included.
    assert {:ok, 1} =
             Options.set(context.options_name, :agent_compaction_keep_recent_tokens, 1)

    assert {:ok, _summary} = Session.compact(session)

    record = Session.session_id(session)

    assert :ok = stop_supervised!({:session, context.suffix})

    session =
      start_session(context,
        tool_calls: [
          {"todo_write", %{"expected_revision" => 0, "tasks" => []}, "checklist-stale"},
          {"todo_read", %{}, "checklist-read"}
        ]
      )

    assert :ok = Session.load_session(session, record)
    assert :ok = Session.send_prompt(session, "Continue the restored task list")
    await_done(session, "todo_read")
    assert_receive {:transport_request, 2, restored, _options}
    refute Enum.any?(restored, &(&1.role == :tool and &1.tool_call_id == "checklist-first"))

    assert %{"revision" => 1, "durable" => true, "tasks" => restored_tasks, "next_offset" => nil} =
             tool_json(restored, "checklist-read")

    assert Enum.map(restored_tasks, &Map.drop(&1, ["result_ref"])) == items

    assert tool_text(restored, "checklist-stale") =~ "stale_revision"

    assert {:ok, saved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert {1, [%{id: "build", status: :done}, %{id: "verify", status: :blocked}]} =
             Checklist.snapshot(saved.checklist)
  end

  test "failed checklist publication never replaces in-memory or durable state", context do
    args = %{
      "expected_revision" => 0,
      "tasks" => [%{"id" => "verify", "description" => "Run checks", "status" => "in_progress"}]
    }

    session =
      start_session(context,
        tool_calls: [{"todo_write", args, "checklist-denied-write"}]
      )

    backup = Path.join(context.dir, "records-before-checklist-write")

    restore_store = fn ->
      if File.dir?(backup) do
        File.rm!(context.store_dir)
        File.rename!(backup, context.store_dir)
      end
    end

    on_exit(restore_store)

    debug = fn
      :ready,
      {:in, {:"$gen_call", _worker, {:checklist_invocation, %{name: "todo_write"}}}},
      _metadata ->
        File.rename!(context.store_dir, backup)
        File.write!(context.store_dir, "snapshot storage unavailable")
        :denied

      phase, _event, _metadata ->
        phase
    end

    assert :ok = :sys.install(session, {debug, :ready})
    assert :ok = Session.send_prompt(session, "Save a task while storage is unavailable")

    assert_receive {:agent_event, ^session,
                    {:error, "Tool state could not be saved." <> _recovery}}

    restore_store.()

    assert Checklist.snapshot(Session.editor_snapshot(session).checklist) == {0, []}
    refute_received {:agent_event, ^session, {:todo_plan_updated, [_ | _]}}
    refute_received {:transport_request, 2, _messages, _options}

    record = Session.session_id(session)

    assert {:ok, saved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert Checklist.snapshot(saved.checklist) == {0, []}
  end

  defp tool_json(messages, id), do: messages |> tool_text(id) |> JSON.decode!()

  defp tool_text(messages, id) do
    message = Enum.find(messages, &(&1.role == :tool and &1.tool_call_id == id))
    Enum.map_join(message.content, "", & &1.text)
  end

  test "attached send rejects stale revisions and preserves each distinct snapshot kind",
       context do
    session = start_session(context, tool_call?: false)
    id = Session.session_id(session)
    opts = [artifact_runtime: context.runtime]

    draft = %DraftSnapshot{
      text: "Explain this",
      cursor: {0, 12},
      paste_blocks: [],
      attachments: []
    }

    text = "αβ\ntrailing spaces  \n"
    selection = {:selection, "example.ex", "example.ex", text}

    assert {:ok, 1, attachment} =
             SessionStore.attach_text(id, 0, draft, selection, context.store_dir, opts)

    {token, _digest} = identity = DraftAttachment.identity(attachment)
    unsaved_text = "Unsaved edit\n" <> text
    buffer = {:buffer, "example.ex", "example.ex", unsaved_text}

    assert {:ok, 2, whole_buffer} =
             SessionStore.attach_text(
               id,
               1,
               %{draft | attachments: [attachment]},
               buffer,
               context.store_dir,
               opts
             )

    buffer_identity = DraftAttachment.identity(whole_buffer)
    saved_text = "Saved on disk\n" <> text
    file = {:file, "/project/example.ex", "example.ex", saved_text}

    assert {:ok, 3, saved_file} =
             SessionStore.attach_text(
               id,
               2,
               %{draft | attachments: [whole_buffer, attachment]},
               file,
               context.store_dir,
               opts
             )

    file_identity = DraftAttachment.identity(saved_file)
    diagnostic_text = "warning line 2, column 1 (utf8) [fixture linter]: Check this expression\n"
    diagnostics = {:diagnostics, "/project/example.ex", "example.ex", diagnostic_text}

    assert {:ok, 4, retained_diagnostics} =
             SessionStore.attach_text(
               id,
               3,
               %{draft | attachments: [saved_file, whole_buffer, attachment]},
               diagnostics,
               context.store_dir,
               opts
             )

    diagnostic_identity = DraftAttachment.identity(retained_diagnostics)
    messages_before = Session.messages(session)

    assert {:error, :draft_attachments_changed} =
             Session.send_attached_prompt(
               session,
               id,
               [diagnostic_identity, file_identity, buffer_identity, {token, "wrong revision"}],
               draft.text
             )

    refute_received {:transport_request, _, _, _}
    assert Session.messages(session) == messages_before

    assert {:ok, 5} =
             Session.send_attached_prompt(
               session,
               id,
               [diagnostic_identity, file_identity, buffer_identity, identity],
               draft.text
             )

    assert_receive {:transport_request, 1, messages, _options}

    assert [
             %{type: :text, text: "Explain this"},
             %{type: :text, text: diagnostic_snapshot},
             %{type: :text, text: file_snapshot},
             %{type: :text, text: buffer_snapshot},
             %{type: :text, text: selection_snapshot}
           ] =
             List.last(messages).content

    assert diagnostic_snapshot == "\n\nDiagnostics snapshot: example.ex\n" <> diagnostic_text
    assert file_snapshot == "\n\nFile snapshot: example.ex\n" <> saved_text
    assert buffer_snapshot == "\n\nBuffer snapshot: example.ex\n" <> unsaved_text
    assert selection_snapshot == "\n\nSelection snapshot: example.ex\n" <> text
    await_idle(session)
    assert {:ok, _conversation} = SessionStore.load(id, context.store_dir, opts)
    assert {:ok, 5, nil} = SessionStore.read_presentation(id, context.store_dir, opts)
  end

  test "new task adopts ordered context once before the real request encoder", context do
    session = start_session(context, tool_call?: false, wire?: true)
    id = Session.session_id(session)
    opts = [artifact_runtime: context.runtime]
    goal = "Explain this"

    snapshots = [
      {:selection, "/project/a.ex", "a.ex", "unsaved α\n"},
      {:file, "/project/b.ex", "b.ex", "captured second\n"}
    ]

    request = Session.request_start_attached_task(session, id, goal, snapshots)
    assert {:reply, {:ok, 1, shown}} = :gen_server.wait_response(request, wait_timeout())
    refute_received {:transport_request, _, _, _}
    request = Session.request_admit_attached_task(session, id, 1, shown)
    assert {:reply, {:ok, 2}} = :gen_server.wait_response(request, wait_timeout())
    assert_receive {:transport_request, 1, messages, _}

    expected = [
      goal,
      "\n\nSelection snapshot: a.ex\nunsaved α\n",
      "\n\nFile snapshot: b.ex\ncaptured second\n"
    ]

    assert Enum.map(List.last(messages).content, & &1.text) == expected
    assert_receive {:wire_request, 1, wire}
    user = Enum.find(wire["input"], &(&1["role"] == "user"))
    assert Enum.map(user["content"], & &1["text"]) == expected
    await_idle(session)
    assert {:ok, 2, nil} = SessionStore.read_presentation(id, context.store_dir, opts)
    retry = Session.request_start_attached_task(session, id, goal, snapshots)

    assert {:reply, {:error, {:stale_draft_revision, 2}}} =
             :gen_server.wait_response(retry, wait_timeout())

    replay = Session.request_admit_attached_task(session, id, 1, shown)

    assert {:reply, {:error, :draft_attachments_changed}} =
             :gen_server.wait_response(replay, wait_timeout())

    refute_received {:transport_request, _, _, _}
  end

  test "a nonpersistent session refuses New Task context without a goal-only request", context do
    session = start_session(context, tool_call?: false, session_opts: [persist?: false])
    id = Session.session_id(session)

    request =
      Session.request_start_attached_task(session, id, "goal", [{:selection, "a", "a", "unsaved"}])

    assert {:reply, {:error, :not_persistent}} =
             :gen_server.wait_response(request, wait_timeout())

    refute_received {:transport_request, _, _, _}

    assert {:ok, 0, nil} =
             SessionStore.read_presentation(id, context.store_dir,
               artifact_runtime: context.runtime
             )
  end

  test "failed New Task adoption does not send a partial request", context do
    session = start_session(context, tool_call?: false)
    id = Session.session_id(session)

    request =
      Session.request_start_attached_task(session, id, "goal", [
        {:selection, "a", "a", "unsaved"},
        {:file, "b", "b", ""}
      ])

    assert {:reply, {:error, :invalid_attachment_text}} =
             :gen_server.wait_response(request, wait_timeout())

    refute_received {:transport_request, _, _, _}

    assert {:ok, 0, nil} =
             SessionStore.read_presentation(id, context.store_dir,
               artifact_runtime: context.runtime
             )
  end

  test "an unresolved model refuses attached New Task and retains the adopted draft", context do
    session =
      start_session(context, model: "openai:missing-model", provider?: false, tool_call?: false)

    id = Session.session_id(session)
    opts = [artifact_runtime: context.runtime]

    request =
      Session.request_start_attached_task(session, id, "goal", [{:selection, "a", "a", "unsaved"}])

    assert {:reply, {:ok, 1, shown}} = :gen_server.wait_response(request, wait_timeout())
    request = Session.request_admit_attached_task(session, id, 1, shown)

    assert {:reply, {:error, :attachment_route_unsupported}} =
             :gen_server.wait_response(request, wait_timeout())

    refute_received {:transport_request, _, _, _}

    assert {:ok, 1, %DraftSnapshot{text: "goal", attachments: [attachment]}} =
             SessionStore.read_presentation(id, context.store_dir, opts)

    assert {:ok, ^attachment, "unsaved"} =
             SessionStore.read_draft_attachment(
               id,
               DraftAttachment.identity(attachment),
               context.store_dir,
               opts
             )
  end

  test "drawer retry preserves frozen input until adoption, then admits the exact saved first draft once",
       context do
    alias Minga.RenderModel.UI.TasksDrawer
    alias MingaEditor.Agent.{SessionFollowUp, TaskWorkflow}
    alias MingaEditor.RenderModel.UI.TasksDrawerBuilder
    alias MingaEditor.RenderPipeline.TestHelpers
    alias MingaEditor.Shell.Traditional.TasksDrawerWorkflow, as: Drawer

    session =
      start_session(context,
        model: "openai:missing-model",
        provider?: false,
        tool_call?: false,
        wire?: true
      )

    id = Session.session_id(session)
    opts = [artifact_runtime: context.runtime]
    goal = "Explain captured context"
    snapshots = [{:selection, "a", "a", "unsaved α"}, {:buffer, "b", "b", "second snapshot"}]
    record = Path.join(SessionStore.sessions_dir(context.store_dir), "#{id}.json")
    File.mkdir_p!(Path.dirname(record))
    # An unavailable record refuses adoption before any transport admission.
    moved = if File.exists?(record), do: File.rename!(record, record <> ".held")
    File.mkdir!(record)

    state = TestHelpers.base_state(rendering: :disabled)
    state = TaskWorkflow.follow(state, session, session_id: id, title: goal)
    state = SessionFollowUp.run(state, id, session, {:attached_task, goal, make_ref(), snapshots})
    failed = first_task_reply(state)

    assert [%{phase: :refused, work: {:attached_task, ^goal, _, ^snapshots}}] =
             Map.values(failed.agent_connection.session_follow_ups)

    assert SessionFollowUp.attached_task_pending?(failed, id)
    refute inspect(failed.agent_connection.session_follow_ups) =~ "unsaved α"
    refute_received {:transport_request, _, _, _}

    File.rmdir!(record)
    if moved == :ok, do: File.rename!(record <> ".held", record)
    assert {:ok, 0, nil} = SessionStore.read_presentation(id, context.store_dir, opts)

    failed = Drawer.open(failed)
    row = failed |> TasksDrawerBuilder.build_for_editor(true) |> TasksDrawer.selected()
    assert {"r", "Retry"} in row.actions
    retrying = Drawer.run(failed, :tasks_retry)

    assert [pending = %{phase: {:awaiting, _}}] =
             Map.values(retrying.agent_connection.session_follow_ups)

    overdue = SessionFollowUp.timeout(retrying, pending.token)
    not_resent = Drawer.run(overdue, :tasks_retry)

    assert not_resent.agent_connection.session_follow_ups ==
             overdue.agent_connection.session_follow_ups

    adopted = first_task_reply(not_resent)
    refused = first_task_reply(adopted)

    assert [%{phase: :refused, work: :first_task}] =
             Map.values(refused.agent_connection.session_follow_ups)

    assert {:ok, 1, %DraftSnapshot{text: ^goal} = saved} =
             SessionStore.read_presentation(id, context.store_dir, opts)

    shown = Enum.map(saved.attachments, &DraftAttachment.identity/1)

    assert {:ok, 1, retained} =
             SessionStore.resolve_draft_attachments(id, shown, context.store_dir, opts)

    assert Enum.map(retained, &elem(&1, 1)) == ["unsaved α", "second snapshot"]
    refute_received {:transport_request, _, _, _}

    # Opening the refused task restores the canonical saved composer. Drawer Retry must
    # also retire that presentation once the exact revision is admitted.
    alias MingaEditor.Agent.{DraftSave, PromptBuffer, UIState}
    alias MingaEditor.State.{Conversation, Conversations}

    assert {:ok, ui} = PromptBuffer.restore_draft(UIState.new(), saved)
    buffer = ui.panel.prompt_buffer
    marker = Minga.Buffer.inspection_marker(buffer)
    draft_save = DraftSave.loading({session, id}, buffer, make_ref(), marker)
    ui = UIState.project_draft_save(ui, DraftSave.loaded(draft_save, 1, marker, saved))
    refused = Conversations.open(refused, Conversation.attach(Conversation.new(id, ui), session))

    assert :ok = Session.set_model(session, "openai:gpt-6.1-sol", Call.timeout())
    output = Drawer.run(refused, :tasks_output)
    model = TasksDrawerBuilder.build_for_editor(output, true)
    assert {"r", "Retry"} in model.hints
    final = output |> Drawer.click("", "r", {model.key_offer, false}) |> first_task_reply()
    assert final.agent_connection.session_follow_ups == %{}
    assert {:ok, %{ui: settled}} = Conversations.fetch(final, id)
    assert PromptBuffer.input_empty?(settled)
    assert settled.draft_save.attachments == []
    assert_receive {:transport_request, 1, messages, _}

    expected = [
      goal,
      "\n\nSelection snapshot: a\nunsaved α",
      "\n\nBuffer snapshot: b\nsecond snapshot"
    ]

    assert Enum.map(List.last(messages).content, & &1.text) == expected
    assert_receive {:wire_request, 1, wire}
    user = Enum.find(wire["input"], &(&1["role"] == "user"))
    assert Enum.map(user["content"], & &1["text"]) == expected
    await_idle(session)
    assert {:ok, 2, nil} = SessionStore.read_presentation(id, context.store_dir, opts)
    refute_received {:transport_request, _, _, _}
  end

  test "a successful composer admission retires the refused first draft before drawer Retry continues the same task",
       context do
    alias MingaEditor.Agent.{
      DraftSave,
      DraftWorkflow,
      PromptBuffer,
      SessionFollowUp,
      TaskWorkflow,
      TurnRequest,
      UIState
    }

    alias MingaEditor.Commands.Agent
    alias MingaEditor.RenderPipeline.TestHelpers
    alias MingaEditor.Shell.Traditional.{TasksDrawerWorkflow, Workflow}
    alias MingaEditor.State.{Conversation, Conversations}

    session =
      start_session(context,
        model: "openai:missing-model",
        provider?: false,
        tool_call?: false,
        wire?: true,
        hold_transport: 1
      )

    id = Session.session_id(session)
    opts = [artifact_runtime: context.runtime]
    goal = "Explain the captured source"
    snapshots = [{:selection, "a", "a", "original unsaved"}, {:file, "b", "b", "original file"}]

    refused =
      TestHelpers.base_state(rendering: :disabled)
      |> TaskWorkflow.follow(session, session_id: id, title: goal)
      |> SessionFollowUp.run(id, session, {:attached_task, goal, make_ref(), snapshots})
      |> first_task_reply()
      |> first_task_reply()

    assert [%{phase: :refused, work: :first_task}] =
             Map.values(refused.agent_connection.session_follow_ups)

    assert {:ok, 1, saved} = SessionStore.read_presentation(id, context.store_dir, opts)
    refute_received {:transport_request, _, _, _}

    assert :ok = Session.set_model(session, "openai:gpt-6.1-sol", Call.timeout())
    assert {:ok, ui} = PromptBuffer.restore_draft(UIState.new(), saved)
    buffer = ui.panel.prompt_buffer
    marker = Minga.Buffer.inspection_marker(buffer)
    save = DraftSave.loading({session, id}, buffer, make_ref(), marker)

    ui =
      ui
      |> UIState.project_connection(Session.editor_snapshot(session).connection)
      |> UIState.project_draft_save(DraftSave.loaded(save, 1, marker, saved))

    opened =
      refused
      |> Conversations.open(Conversation.attach(Conversation.new(id, ui), session))
      |> Conversations.remember(id)
      |> Workflow.install_agent_ui(ui)

    revised_goal = "Explain the revised source"
    revised = PromptBuffer.set_prompt_text(opened.workspace.agent_ui, revised_goal)
    opened = Workflow.install_agent_ui(opened, revised)
    [removed | _] = saved.attachments

    opened =
      opened
      |> DraftWorkflow.remove_attachment(id, {session, id}, DraftAttachment.identity(removed))
      |> first_task_draft_reply(session, id)

    opened =
      opened
      |> DraftWorkflow.attach_text(
        id,
        {session, id},
        {:buffer, "c", "c", "replacement captured bytes"}
      )
      |> first_task_draft_reply(session, id)

    assert {:ok, revision, current} = SessionStore.read_presentation(id, context.store_dir, opts)
    assert revision > 1 and current.text == revised_goal
    shown = Enum.map(current.attachments, &DraftAttachment.identity/1)
    ui = opened.workspace.agent_ui

    opened = %{
      opened
      | frontend: MingaEditor.State.Frontend.composer_input(opened.frontend, ui.draft_save.offer)
    }

    assert {:attached, {^session, ^id}, ^shown} = DraftWorkflow.submission(opened)
    sending = Agent.submit_prompt(opened)

    assert [
             request = %{
               session: ^session,
               work: {:send, {:first_task, ^id, ^revision, ^shown}, _, ^revised_goal}
             }
           ] =
             Map.values(sending.agent_connection.turn_requests)

    assert [%{token: token, phase: {:awaiting, _}, work: :first_task}] =
             Map.values(sending.agent_connection.session_follow_ups)

    assert request.token == token

    for stale <- [
          %{request | token: make_ref()},
          %{request | conversation: "other"},
          %{request | session: self()},
          %{request | work: {:continue, {id, "other"}}},
          %{request | work: {:send, :follow_up, "queued", "queued"}}
        ] do
      assert {^sending, _} =
               SessionFollowUp.composer_answered(sending, stale, {:ok, revision + 1})
    end

    # Retry while the canonical send is in flight cannot arm another first-task request.
    sending = sending |> TasksDrawerWorkflow.open() |> TasksDrawerWorkflow.run(:tasks_retry)

    assert [%{token: ^token, work: :first_task}] =
             Map.values(sending.agent_connection.session_follow_ups)

    # The same claim stays fenced when overdue, lost, or bound to a replaced session.
    sending = SessionFollowUp.timeout(sending, token)
    overdue_retry = TasksDrawerWorkflow.run(sending, :tasks_retry)

    assert overdue_retry.agent_connection.session_follow_ups ==
             sending.agent_connection.session_follow_ups

    {lost, :session_down} = SessionFollowUp.composer_answered(sending, request, :session_down)

    assert [%{phase: :uncertain, work: :first_task}] =
             Map.values(lost.agent_connection.session_follow_ups)

    assert {:handled, blocked} = SessionFollowUp.retry_attached_task(lost, session, id)
    assert blocked.agent_connection.session_follow_ups == lost.agent_connection.session_follow_ups
    replaced = Conversations.update(sending, id, &Conversation.attach(&1, self()))

    {invalidated, :session_down} =
      SessionFollowUp.composer_answered(replaced, request, {:ok, revision + 1})

    assert [%{phase: :uncertain, work: :first_task}] =
             Map.values(invalidated.agent_connection.session_follow_ups)

    # Focus can move while the request is out. Its answer still settles the issuing composer.
    other_ui = UIState.new()

    sending =
      sending
      |> Conversations.open(Conversation.new("other", other_ui))
      |> Conversations.remember("other")
      |> Workflow.install_agent_ui(other_ui)

    settled =
      receive do
        {[:alias | _], _} = reply ->
          assert {:handled, next} = TurnRequest.response(sending, reply)
          next
      after
        wait_timeout() -> flunk("expected canonical composer admission")
      end

    assert settled.agent_connection.session_follow_ups == %{}
    assert {:ok, %{ui: admitted_ui}} = Conversations.fetch(settled, id)
    assert PromptBuffer.input_empty?(admitted_ui)
    assert settled.last_conversation == "other"
    assert {:ok, consumed, nil} = SessionStore.read_presentation(id, context.store_dir, opts)
    assert consumed == revision + 1
    assert_receive {:transport_request, 1, first_messages, _}
    assert_receive {:transport_held, 1, _transport}

    expected = [
      revised_goal,
      "\n\nBuffer snapshot: c\nreplacement captured bytes",
      "\n\nFile snapshot: b\noriginal file"
    ]

    assert Enum.map(List.last(first_messages).content, & &1.text) == expected
    refute_received {:transport_request, _, _, _}

    # Stopping the first actual transport leaves a resumable stopped turn. Retry must
    # continue that history, not adopt or submit the now-consumed saved draft as another user message.
    %{stop_target: {^id, _} = stop_target} = Session.editor_snapshot(session)
    assert :ok = Session.stop_turn(session, stop_target)
    assert_receive {:agent_event, ^session, {:status_changed, :stopped}}
    assert_receive {:agent_event, ^session, {:resumable_boundary, _}}
    assert_receive {:agent_event, ^session, {:continue_target_changed, ^stop_target}}

    stopped =
      settled
      |> TaskWorkflow.observe(session, {:status_changed, :thinking})
      |> TaskWorkflow.observe(session, {:status_changed, :stopped})
      |> TaskWorkflow.observe(session, {:continue_target_changed, stop_target})

    retried = TasksDrawerWorkflow.run(stopped, :tasks_retry)
    assert retried.agent_connection.session_follow_ups == %{}
    assert_receive {:transport_request, 2, _messages, _}
    assert_receive {:wire_request, 2, retry_wire}

    assert [user, %{"content" => [%{"text" => continuation}]}] =
             Enum.filter(retry_wire["input"], &(&1["role"] == "user"))

    assert Enum.map(user["content"], & &1["text"]) == expected
    assert continuation =~ "continue from where you left off"
    await_idle(session)
    admitted_text = Enum.join(expected)

    assert [{:user, ^admitted_text}] =
             Enum.filter(Session.messages(session), &match?({:user, _}, &1))

    assert {:ok, ^consumed, nil} = SessionStore.read_presentation(id, context.store_dir, opts)
    refute_received {:transport_request, _, _, _}
  end

  for send_path <- [:drawer, :composer] do
    @tag send_path: send_path
    test "the revised first turn with its last attachment removed consumes the exact saved revision (#{send_path})",
         %{send_path: send_path} = context do
      alias MingaEditor.Agent.{
        DraftSave,
        DraftWorkflow,
        PromptBuffer,
        SessionFollowUp,
        TaskWorkflow,
        TurnRequest,
        UIState
      }

      alias MingaEditor.Commands.Agent
      alias MingaEditor.RenderPipeline.TestHelpers
      alias MingaEditor.Shell.Traditional.{TasksDrawerWorkflow, Workflow}
      alias MingaEditor.State.{Conversation, Conversations}

      session =
        start_session(context,
          model: "openai:missing-model",
          provider?: false,
          tool_call?: false,
          wire?: true
        )

      id = Session.session_id(session)
      opts = [artifact_runtime: context.runtime]

      refused =
        TestHelpers.base_state(rendering: :disabled)
        |> TaskWorkflow.follow(session, session_id: id, title: "initial goal")
        |> SessionFollowUp.run(
          id,
          session,
          {:attached_task, "initial goal", make_ref(),
           [{:selection, "a", "a", "removed private bytes"}]}
        )
        |> first_task_reply()
        |> first_task_reply()

      assert {:ok, 1, %DraftSnapshot{attachments: [attachment]} = saved} =
               SessionStore.read_presentation(id, context.store_dir, opts)

      assert :ok = Session.set_model(session, "openai:gpt-6.1-sol", Call.timeout())
      assert {:ok, ui} = PromptBuffer.restore_draft(UIState.new(), saved)
      buffer = ui.panel.prompt_buffer
      marker = Minga.Buffer.inspection_marker(buffer)
      save = DraftSave.loading({session, id}, buffer, make_ref(), marker)

      ui =
        ui
        |> UIState.project_connection(Session.editor_snapshot(session).connection)
        |> UIState.project_draft_save(DraftSave.loaded(save, 1, marker, saved))

      opened =
        refused
        |> Conversations.open(Conversation.attach(Conversation.new(id, ui), session))
        |> Conversations.remember(id)
        |> Workflow.install_agent_ui(ui)

      opened =
        opened
        |> DraftWorkflow.remove_attachment(
          id,
          {session, id},
          DraftAttachment.identity(attachment)
        )
        |> first_task_draft_reply(session, id)

      goal = "Revised plain goal"

      opened =
        Workflow.install_agent_ui(
          opened,
          PromptBuffer.set_prompt_text(opened.workspace.agent_ui, goal)
        )

      blocked = opened |> TasksDrawerWorkflow.open() |> TasksDrawerWorkflow.run(:tasks_retry)

      assert [%{work: :first_task, phase: :refused}] =
               Map.values(blocked.agent_connection.session_follow_ups)

      assert blocked.shell_runtime.state.notice.message =~ "unsaved edits"
      refute_received {:transport_request, _, _, _}

      assert {:error, saving} = DraftWorkflow.before_close(blocked, id)
      ready = first_task_draft_reply(saving, session, id)

      assert {:ok, revision, %DraftSnapshot{text: ^goal, attachments: []}} =
               SessionStore.read_presentation(id, context.store_dir, opts)

      settled =
        case send_path do
          :drawer ->
            ready |> TasksDrawerWorkflow.run(:tasks_retry) |> first_task_reply()

          :composer ->
            ui = ready.workspace.agent_ui

            ready = %{
              ready
              | frontend:
                  MingaEditor.State.Frontend.composer_input(ready.frontend, ui.draft_save.offer)
            }

            sending = Agent.submit_prompt(ready)

            assert [%{work: {:send, {:first_task, ^id, ^revision, []}, _, ^goal}}] =
                     Map.values(sending.agent_connection.turn_requests)

            receive do
              {[:alias | _], _} = reply ->
                assert {:handled, next} = TurnRequest.response(sending, reply)
                next
            after
              wait_timeout() -> flunk("expected plain first task admission")
            end
        end

      assert settled.agent_connection.session_follow_ups == %{}
      assert PromptBuffer.input_empty?(settled.workspace.agent_ui)
      assert_receive {:wire_request, 1, wire}

      assert [%{"content" => [%{"text" => ^goal}]}] =
               Enum.filter(wire["input"], &(&1["role"] == "user"))

      assert_receive {:transport_request, 1, _, _}
      await_idle(session)
      assert {:ok, consumed, nil} = SessionStore.read_presentation(id, context.store_dir, opts)
      assert consumed == revision + 1
      refute_received {:transport_request, _, _, _}
    end
  end

  defp first_task_draft_reply(state, session, id) do
    receive do
      {:composer_draft_result, ^session, ^id, {^id, ref}, result} ->
        MingaEditor.Agent.DraftWorkflow.handle_result(state, session, id, id, ref, result)
    after
      wait_timeout() -> flunk("expected saved composer revision")
    end
  end

  test "New Task crash status omits frozen source and goal", _context do
    message =
      {:start_attached_task, "record", "private goal",
       [{:selection, "file", "file", "private source"}]}

    status =
      Session.format_status(%{state: message, log: [message], message: message, reason: message})

    assert status == %{
             state: :redacted,
             log: :redacted,
             message: :start_attached_task,
             reason: :redacted
           }
  end

  test "remote volatile recall and ack crash status omit driver receipts", _context do
    receipt = "secret-driver-receipt-7744"
    conv = make_ref()
    recall_ref = make_ref()

    for op <- [:recall_volatile_as, :ack_volatile_recall_as],
        raw <- [
          {op, {self(), receipt}, conv, recall_ref},
          {:"$gen_call", {self(), make_ref()}, {op, {self(), receipt}, conv, recall_ref}}
        ] do
      status = Session.format_status(%{state: raw, log: [raw], message: raw, reason: raw})

      assert status == %{
               state: :redacted,
               log: :redacted,
               message: op,
               reason: :redacted
             }

      refute inspect(status) =~ receipt
    end
  end

  defp first_task_reply(state) do
    receive do
      {[:alias | _], _} = reply ->
        assert {:handled, state} = MingaEditor.Agent.SessionFollowUp.response(state, reply)
        state
    after
      wait_timeout() -> flunk("expected first task reply")
    end
  end

  test "equal source reloads and OAuth provider restart preserve opaque history and selected skills",
       context do
    write_skill(context, "selected")
    session = start_session(context, tool_call?: false, opaque?: true, wire?: true)
    assert {:ok, _skill} = Session.activate_skill(session, "selected")
    assert :ok = Session.send_prompt(session, "first")
    await_idle(session)
    record = Session.session_id(session)

    assert {:ok, original} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assistant = List.last(original.continuation.messages)

    assert [
             %ReqLLM.Message.ReasoningDetails{
               provider: :openai_codex,
               signature: "fixture-opaque-1",
               encrypted?: true
             }
           ] = assistant.reasoning_details

    assert_receive {:wire_request, 1, first_wire}

    for _reload <- 1..3, spec <- ToolRegistry.all(context.registry) do
      assert :ok = ToolRegistry.register(context.registry, spec)
    end

    assert :ok = Session.send_prompt(session, "after identical reloads")
    await_idle(session)
    assert_receive {:wire_request, 2, reloaded_wire}
    assert reloaded_wire["instructions"] == first_wire["instructions"]
    assert reloaded_wire["tools"] == first_wire["tools"]

    assert {:ok, reloaded} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert reloaded.continuation.prefixes == original.continuation.prefixes
    assert :ok = stop_supervised({:session, context.suffix})
    restored = start_session(context, tool_call?: false, wire?: true)
    assert :ok = Session.load_session(restored, record)
    assert {:ok, _available, ["selected"]} = Session.list_skills(restored)
    assert :ok = Session.send_prompt(restored, "after restart")
    await_idle(restored)
    assert_receive {:wire_request, 1, restarted_wire}
    assert restarted_wire["instructions"] == first_wire["instructions"]
    assert Enum.any?(restarted_wire["input"], &(&1["encrypted_content"] == "fixture-opaque-1"))

    assert {:ok, saved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert Enum.take(saved.continuation.messages, length(reloaded.continuation.messages)) ==
             reloaded.continuation.messages

    assert saved.continuation.prefixes == original.continuation.prefixes

    assert {:error, {:portable_context_transition_required, _}} =
             Session.deactivate_skill(restored, "selected")

    assert {:ok, _available, ["selected"]} = Session.list_skills(restored)
  end

  test "successful activation and deactivation before history publish only the effective prefix",
       context do
    write_skill(context, "selected")
    session = start_session(context, tool_call?: false, wire?: true)
    assert {:ok, _skill} = Session.activate_skill(session, "selected")
    assert {:ok, _available, ["selected"]} = Session.list_skills(session)
    assert :ok = Session.deactivate_skill(session, "selected")
    assert {:ok, _available, []} = Session.list_skills(session)
    assert :ok = Session.send_prompt(session, "first")
    await_idle(session)
    assert_receive {:wire_request, 1, wire}
    refute wire["instructions"] =~ "Apply the selected fixture instructions."

    assert {:ok, saved} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    assert map_size(saved.continuation.prefixes.epochs) == 1
  end

  test "changed skill files are considered at the next boundary without changing last-good selection",
       context do
    write_skill(context, "selected")
    session = start_session(context, tool_call?: false)
    assert {:ok, _skill} = Session.activate_skill(session, "selected")
    assert :ok = Session.send_prompt(session, "first")
    await_idle(session)
    skill_path = Path.join([context.project, ".minga", "skills", "selected", "SKILL.md"])

    File.write!(
      skill_path,
      "---\nname: selected\ndescription: Changed\n---\nChanged fixture instructions.\n"
    )

    assert {:error, {:portable_context_transition_required, _}} =
             Session.send_prompt(session, "next")

    assert {:ok, _available, ["selected"]} = Session.list_skills(session)
    refute_receive {:transport_request, 2, _messages, _options}, 0
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
