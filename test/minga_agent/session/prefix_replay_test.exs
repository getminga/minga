defmodule MingaAgent.Session.PrefixReplayTest do
  use MingaAgent.Test.PrefixSessionCase, async: true

  alias Minga.Command
  alias Minga.Command.Registry, as: CommandRegistry
  alias Minga.Config.Options
  alias Minga.Keymap.Active
  alias Minga.Test.Call
  alias Minga.Test.EditorCase
  alias MingaAgent.Checklist
  alias MingaAgent.Credentials
  alias MingaAgent.DraftAttachment
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.Event
  alias MingaAgent.Session
  alias MingaAgent.Session.Continuation
  alias MingaAgent.Session.Outcome
  alias MingaAgent.Session.PrefixStore
  alias MingaAgent.SessionStore
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.Tool.Registry, as: ToolRegistry
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target
  alias MingaAgent.ToolCall
  alias MingaEditor.Agent.{CommandHelp, UIState}
  alias MingaEditor.Help.CommandFacts
  alias MingaEditor.State.{Conversation, Conversations}
  alias ReqLLM.StreamChunk

  @moduletag :share_null_journal
  @moduletag :share_artifact_runtime
  @moduletag :share_builtin_tool_registry
  @moduletag start_job_owner?: false

  @extending_minga """
  ## Extending Minga

  You are running inside a programmable, self-documenting editor.

  When asked to customize, extend or explain Minga:
  - Inspect the running editor and installed Help first.
  - Treat the running editor as authoritative for available capabilities, active configuration and supported APIs.
  - Discover existing extension points, hooks and overrides before proposing new infrastructure.
  - Prefer composing existing capabilities over recreating them.
  - Verify changes against the running editor whenever possible.
  - If introspection cannot answer a question, identify the specific gap. Do not silently substitute external documentation or repository source.
  """

  @tag share_builtin_tool_registry: false
  test "Responses Lite restores its historical wire prefix and opaque reasoning", context do
    model_id = "gpt-5.6-luna"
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

    assert :ok = stop_supervised!({:session, context.suffix})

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

    historical_record = Map.put(saved, :continuation, Continuation.mark_durable(historical))

    assert :ok =
             SessionStore.save(
               historical_record,
               context.store_dir,
               artifact_runtime: context.runtime
             )

    restarted = start_session(context, opts)
    assert :ok = Session.load_session(restarted, record)
    assert :ok = Session.send_prompt(restarted, "second")
    assert_receive {:transport_request, 1, second_messages, _options}
    assert_receive {:wire_request, 1, second_wire}
    await_idle(restarted)

    assert Enum.take(second_messages, length(historical_record.continuation.messages)) ==
             historical_record.continuation.messages

    assert wire_prefix(second_wire) == {instructions, tools}

    assert Enum.any?(second_wire["input"], fn item ->
             item["type"] == "reasoning" and item["id"] == "rs_fixture_1" and
               item["encrypted_content"] == "fixture-opaque-1"
           end)

    assert {:ok, final} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert final.continuation.prefixes == historical_record.continuation.prefixes

    assert Enum.filter(Session.messages(restarted), &match?({:user, _text}, &1)) ==
             [{:user, "first"}, {:user, "second"}]

    refute_received :callback_built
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

  @tag share_builtin_tool_registry: false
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

  @tag share_builtin_tool_registry: false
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
      start_live_session(context,
        opaque?: true,
        provider_opts: [model_resolver_opts: resolver_opts]
      )

    assert :ok = Session.send_prompt(session, "first")
    await_live_tool_turn(session)
    assert_receive {:transport_request, 1, _messages, _options}
    assert_receive {:transport_request, 2, _messages, _options}
    assert :ok = Session.send_prompt(session, "second")
    await_live_turn(session)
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
      |> Keyword.update!(:models, &[router_model | &1])
      |> Keyword.update!(
        :providers,
        &[%{id: :openrouter, runtime: %{"base_url" => "https://openrouter.ai/api/v1"}} | &1]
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
    session = start_live_session(context, tool_call?: false)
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
    session = start_live_session(context, tool_call?: false, opaque?: true)
    assert :ok = Session.send_prompt(session, "first")
    await_live_turn(session)
    assert :ok = Session.send_prompt(session, "second")
    await_live_turn(session)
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
    await_live_turn(session)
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

  @tag share_builtin_tool_registry: false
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
      |> Keyword.update!(:models, &[anthropic | &1])
      |> Keyword.update!(
        :providers,
        &[%{id: :anthropic, runtime: %{"base_url" => "https://api.anthropic.com"}} | &1]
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

    session = start_live_session(context, provider_opts: [llm_client: client])
    assert :ok = Session.send_prompt(session, "inspect the project")
    await_live_tool_turn(session)
    assert :ok = Session.set_model(session, "anthropic:target-model", Call.timeout())
    assert Session.editor_snapshot(session).model_selection.route.request_provider == :anthropic
    assert :ok = Session.send_prompt(session, "continue with Anthropic")
    await_live_turn(session)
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

  @tag share_builtin_tool_registry: false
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

  test "the first request guides discovery through installed Help and the next includes its complete example",
       context do
    {:ok, reference} = Minga.Help.Reference.load()
    id = "Minga.Config.command/3"
    {:ok, entry} = Minga.Help.Reference.lookup(reference, id)
    example = "```elixir\n" <> entry["examples"]["count_nonblank"] <> "```"

    session =
      start_live_session(context,
        wire?: true,
        tool_calls: [{"minga_help", %{"query" => id}, "help-first"}]
      )

    assert :ok = Session.send_prompt(session, "How can I write a reusable command?")
    assert_receive {:transport_request, 1, _messages, options}
    assert [%{name: "minga_help"}] = Enum.filter(options[:tools], &(&1.name == "minga_help"))
    names = Enum.map(options[:tools], & &1.name)

    assert Enum.all?(
             ~w(describe_runtime describe_tools notebook_read notebook_write),
             &(&1 not in names)
           )

    assert_receive {:transport_request, 2, next_messages, next_options}
    assert next_options[:tools] == options[:tools]
    assert tool_text(next_messages, "help-first") =~ example

    assert_receive {:wire_request, 1, first_wire}
    assert_receive {:wire_request, 2, next_wire}
    {instructions, tools} = wire_prefix(first_wire)
    assert Enum.count(tools, &(&1["name"] == "minga_help")) == 1
    assert instructions =~ @extending_minga
    assert instructions =~ "Treat active configuration and behavior as unverified"
    assert wire_prefix(next_wire) == {instructions, tools}

    assert Enum.any?(next_wire["input"], fn item ->
             item["type"] == "function_call_output" and item["call_id"] == "help-first" and
               String.contains?(item["output"], example)
           end)
  end

  for permission <- [:allow, :deny] do
    test "native Help bypasses tool hooks under #{permission} permission", context do
      help_id = "hook-help-#{context.suffix}"
      read_id = "hook-read-#{context.suffix}"
      :ok = Minga.Events.subscribe(:agent_hook)
      File.write!(Path.join(context.project, "disposable.txt"), "fixture text")

      assert {:ok, _} =
               Options.set(context.options_name, :agent_tool_permissions, %{
                 "minga_help" => unquote(permission)
               })

      hooks =
        for event <- [:pre_tool_use, :post_tool_use] do
          %MingaAgent.Hooks.Hook{
            event: event,
            tool_pattern: "*",
            type: :module,
            module: __MODULE__,
            function: :allow_fixture_tool_hook
          }
        end

      session =
        start_live_session(context,
          provider_opts: [
            config: %MingaAgent.Config{agent_hooks: hooks},
            hook_runner: &MingaAgent.Hooks.ModuleRunner.run/2
          ],
          tool_calls: [
            {"minga_help", %{"query" => "Minga.Config.command/3"}, help_id},
            {"read_file", %{"path" => "disposable.txt"}, read_id}
          ]
        )

      assert :ok = Session.send_prompt(session, "Look up Help and read the fixture")
      assert_receive {:transport_request, 1, [system | _], options}
      assert Enum.any?(options[:tools], &(&1.name == "minga_help"))
      instructions = Enum.map_join(system.content, "", & &1.text)

      if unquote(permission) == :deny do
        refute instructions =~ "## Extending Minga"
      else
        assert instructions =~ @extending_minga
      end

      assert_receive {:transport_request, 2, messages, _options}
      assert tool_text(messages, read_id) =~ "fixture text"

      expected = if unquote(permission) == :allow, do: "count_nonblank", else: "permission_denied"
      assert tool_text(messages, help_id) =~ expected

      assert_received {:minga_event, :agent_hook,
                       %Minga.Events.AgentHookEvent{
                         event: "PreToolUse",
                         phase: :started,
                         tool_call_id: ^read_id
                       }}

      assert_received {:minga_event, :agent_hook,
                       %Minga.Events.AgentHookEvent{
                         event: "PostToolUse",
                         phase: :started,
                         tool_call_id: ^read_id
                       }}

      refute_received {:minga_event, :agent_hook,
                       %Minga.Events.AgentHookEvent{tool_call_id: ^help_id}}
    end
  end

  @doc false
  @spec allow_fixture_tool_hook(map()) :: :allow
  def allow_fixture_tool_hook(_payload), do: :allow

  test "Help works in plan mode without a working folder and file reads stay unavailable",
       context do
    session =
      start_live_session(context,
        provider_opts: [working_folder: {:unavailable, :none}],
        tool_calls: [
          {"minga_help", %{"query" => "Minga.API.content/0"}, "folder-free-help"},
          {"read_file", %{"path" => "private.txt"}, "no-folder-read"}
        ]
      )

    assert :ok = Session.enter_plan(session)
    assert :ok = Session.send_prompt(session, "Read buffer documentation")
    assert_receive {:transport_request, 1, _messages, options}
    assert Enum.any?(options[:tools], &(&1.name == "minga_help"))
    assert_receive {:transport_request, 2, next_messages, _options}
    assert tool_text(next_messages, "folder-free-help") =~ "Minga.API.content/1"
    assert tool_text(next_messages, "no-folder-read") =~ "working folder"
  end

  test "first-turn Help agrees with installed Help for task and callable queries", context do
    fixture = Path.expand("../../fixtures/help/intent_queries.json", __DIR__)
    tasks = fixture |> File.read!() |> JSON.decode!() |> Enum.map(& &1["query"])

    queries = [
      "MingaEditor.Extension.Sidebar.register",
      "Minga.Config.bind",
      "Minga.Config.bind/5",
      "Minga.Config.register_declared_command",
      "right sidebar"
      | tasks
    ]

    calls =
      for {query, index} <- Enum.with_index(queries) do
        {"minga_help", %{"query" => query}, "help-intent-#{index}"}
      end

    session = start_live_session(context, tool_calls: calls)
    assert :ok = Session.send_prompt(session, "Find supported operations")
    assert_receive {:transport_request, 1, _messages, _options}
    assert_receive {:transport_request, 2, messages, _options}

    assert Enum.map(Enum.filter(messages, &(&1.role == :tool)), & &1.tool_call_id) ==
             Enum.map(calls, &elem(&1, 2))

    for {"minga_help", args, id} <- calls do
      assert {:ok, %{"text" => expected}} = Minga.Help.Lookup.call(args, :host)
      assert tool_text(messages, id) == expected
    end
  end

  test "permission withdrawn after native advertisement refuses Help before its callback",
       context do
    session =
      start_live_session(context,
        hold_transport: 1,
        tool_calls: [{"minga_help", %{"query" => "Minga.Config.command/3"}, "revoked-help"}]
      )

    assert :ok = Session.send_prompt(session, "Help")
    assert_receive {:transport_request, 1, _messages, options}
    assert Enum.any?(options[:tools], &(&1.name == "minga_help"))
    assert_receive {:transport_held, 1, transport}

    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{"minga_help" => :deny})

    send(transport, :release_transport)
    assert_receive {:transport_request, 2, messages, _options}
    text = tool_text(messages, "revoked-help")
    assert text =~ "permission_denied"
    refute text =~ "count_nonblank"
  end

  test "blanket all approval runs native first-turn Help docs, continuations, and live facts without prompting",
       context do
    assert {:ok, :all} = Options.set(context.options_name, :agent_tool_approval, :all)
    {:ok, reference} = Minga.Help.Reference.load()
    id = "Minga.Config.command/3"
    {:ok, entry} = Minga.Help.Reference.lookup(reference, id)
    example = "```elixir\n" <> entry["examples"]["count_nonblank"] <> "```"

    cmd_registry = :"native_help_cmd_registry_#{context.suffix}"
    start_supervised!({CommandRegistry, name: cmd_registry}, id: cmd_registry)
    keymap = start_supervised!({Active, name: nil})

    %{editor: editor} =
      EditorCase.start_editor("Disposable buffer sentinel",
        backend: :tui,
        rendering: :disabled,
        project_root: context.project,
        file_path: Path.join(context.project, "review.ex"),
        command_registry: cmd_registry,
        keymap_server: keymap
      )

    command = %Command{
      name: :review_native_help,
      description: "Inspect active native Help",
      execute: fn next -> next end,
      agent_help: true
    }

    assert :ok =
             CommandRegistry.register_command(
               cmd_registry,
               :config,
               command,
               {:project, context.project}
             )

    assert :ok = Active.bind(keymap, :normal, "SPC h r", :review_native_help, command.description)

    requests = :atomics.new(1, [])

    client = fn model, messages, options ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
        chunks =
          case :atomics.add_get(requests, 1, 1) do
            1 ->
              send(self(), {:first_turn_request, messages, options})

              response_chunks(true, 1, tool_calls: [{"minga_help", %{"query" => id}, "help-doc"}])

            2 ->
              response_chunks(true, 2,
                tool_calls: [
                  {"minga_help", %{"query" => id <> "#example"}, "help-cont"},
                  {"minga_help", %{"query" => "command:review_native_help"}, "help-live"}
                ]
              )

            count ->
              response_chunks(false, count, [])
          end

        stream_response(model, chunks)
      end
    end

    owner = self()

    wrapped_client = fn model, messages, options ->
      send(owner, {:native_request_seen, :atomics.get(requests, 1) + 1, messages, options})
      client.(model, messages, options)
    end

    session =
      start_session(context,
        provider_opts: [
          working_folder: {:project, context.project},
          llm_client: wrapped_client
        ]
      )

    session_id = Session.session_id(session)
    folder = {:project, context.project}

    :sys.replace_state(editor, fn state ->
      entry =
        Conversation.new(session_id, UIState.new(), context.project)
        |> Conversation.attach(session)

      state = Conversations.open(state, entry)

      state =
        CommandHelp.record_start_origin(state, session_id, CommandFacts.capture(state))

      origin = CommandHelp.capture(state, session_id, provider_opts: [working_folder: folder])
      CommandHelp.bind(state, session_id, origin)
    end)

    # Synchronize behind the CommandHelp.attach/2 cast before starting the turn.
    assert %{id: ^session_id} = Session.metadata(session)

    assert :ok = Session.send_prompt(session, "Explain Minga.Config.command/3 and live keys")
    assert_receive {:native_request_seen, 1, [system | _], options}
    assert Enum.any?(options[:tools], &(&1.name == "minga_help"))
    assert Enum.map_join(system.content, "", & &1.text) =~ @extending_minga

    assert_receive {:native_request_seen, 2, round2_messages, _options}
    assert tool_text(round2_messages, "help-doc") =~ id

    assert_receive {:native_request_seen, 3, round3_messages, _options}
    assert tool_text(round3_messages, "help-cont") =~ example
    assert tool_text(round3_messages, "help-live") =~ "command:review_native_help"
    assert tool_text(round3_messages, "help-live") =~ "SPC h r"

    await_idle(session)
    refute_received {:agent_event, ^session, {:approval_pending, _}}

    tool_calls =
      for {:tool_call, %ToolCall{name: "minga_help", status: :complete} = call} <-
            Session.messages(session),
          do: call.id

    assert tool_calls == ["help-doc", "help-cont", "help-live"]

    assert {:ok, saved} =
             SessionStore.load(session_id, context.store_dir, artifact_runtime: context.runtime)

    saved_results =
      for %{role: :tool, tool_call_id: tool_id, metadata: %{is_error: false}} <-
            saved.continuation.messages,
          do: tool_id

    assert saved_results == ["help-doc", "help-cont", "help-live"]
  end

  test "blanket all approval without a live editor grant reads static Help without prompting or leaking live state",
       context do
    assert {:ok, :all} = Options.set(context.options_name, :agent_tool_approval, :all)

    session =
      start_live_session(context,
        tool_calls: [
          {"minga_help", %{"query" => "Minga.API.content/0"}, "static-help"},
          {"minga_help", %{"query" => "command:review_native_help"}, "no-grant-live"}
        ]
      )

    assert :ok = Session.send_prompt(session, "Check Help without editor grant")
    assert_receive {:transport_request, 1, _messages, _options}
    assert_receive {:transport_request, 2, static_messages, _options}
    assert tool_text(static_messages, "static-help") =~ "Minga.API.content/1"

    assert tool_text(static_messages, "no-grant-live") =~
             "No attached editor pane is available to inspect."

    refute tool_text(static_messages, "no-grant-live") =~ "review_native_help"
    await_live_turn(session)
    refute_received {:agent_event, ^session, {:approval_pending, _}}
  end

  test "explicit ask restriction under all prompts on a Help continuation while a non-Help tool is refused",
       context do
    assert {:ok, :all} = Options.set(context.options_name, :agent_tool_approval, :all)

    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{"minga_help" => :ask})

    File.write!(Path.join(context.project, "secret.txt"), "private content")

    session =
      start_live_session(context,
        tool_calls: [
          {"minga_help", %{"query" => "Minga.Config.command/3#example"}, "ask-help-cont"},
          {"read_file", %{"path" => "secret.txt"}, "refused-read"}
        ]
      )

    assert :ok = Session.send_prompt(session, "Follow Help continuation and read")
    assert_receive {:transport_request, 1, _messages, _options}

    assert_receive {:agent_event, ^session,
                    {:approval_pending,
                     %Public{name: "minga_help", target: %Target{} = help_target}}}

    assert :ok = Session.respond_to_approval(session, help_target, :approve)

    assert_receive {:agent_event, ^session,
                    {:approval_pending,
                     %Public{name: "read_file", target: %Target{} = read_target}}}

    assert :ok = Session.respond_to_approval(session, read_target, :reject)

    assert_receive {:transport_request, 2, restricted_messages, _options}
    assert tool_text(restricted_messages, "ask-help-cont") =~ "count_nonblank"
    assert tool_text(restricted_messages, "refused-read") =~ "Tool rejected by user"
    refute tool_text(restricted_messages, "refused-read") =~ "private content"
    await_live_turn(session)
  end

  test "removing Help from the session allowlist blocks it even under blanket all approval",
       context do
    assert {:ok, :all} = Options.set(context.options_name, :agent_tool_approval, :all)

    session =
      start_live_session(context,
        provider_opts: [tool_allowlist: {:except, ["minga_help"]}],
        tool_calls: [{"minga_help", %{"query" => "Minga.API.content/0"}, "disallowed-help"}]
      )

    assert :ok = Session.send_prompt(session, "Try disallowed Help")
    assert_receive {:transport_request, 1, [system | _], options}
    refute Enum.any?(options[:tools], &(&1.name == "minga_help"))
    refute Enum.map_join(system.content, "", & &1.text) =~ @extending_minga
    assert_receive {:transport_request, 2, disallowed_messages, _options}
    assert tool_text(disallowed_messages, "disallowed-help") =~ "tool_call_identity_mismatch"
    await_live_turn(session)
    refute_received {:agent_event, ^session, {:approval_pending, _}}
  end

  @tag share_builtin_tool_registry: false
  test "outgoing requests freeze schema order and selected instructions without optional default tools",
       context do
    File.write!(
      Path.join(context.project, "AGENTS.md"),
      "Selected project instructions for this fixture."
    )

    install_write_tool(context)
    session = start_live_session(context, wire?: true)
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
    await_live_tool_turn(session)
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

    # Keeping only the final reply compacts the checklist tool exchange from this same turn.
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

  @tag share_builtin_tool_registry: false
  test "equal source reloads and OAuth provider restart preserve opaque history and selected skills",
       context do
    write_skill(context, "selected")
    install_write_tool(context)
    session = start_session(context, tool_call?: false, opaque?: true, wire?: true)
    assert {:ok, _skill} = Session.activate_skill(session, "selected")
    assert :ok = Session.send_prompt(session, "first")
    assert_receive {:transport_request, 1, _first_messages, _first_options}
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

    captured =
      PrefixStore.resolve(original.continuation.prefixes, original.continuation.prefixes.selected)

    {instructions, tools} = wire_prefix(first_wire)
    assert instructions == captured.instructions
    assert Enum.any?(tools, &(&1["name"] == "prefix_write"))

    for _reload <- 1..3, spec <- ToolRegistry.all(context.registry) do
      assert :ok = ToolRegistry.register(context.registry, spec)
    end

    assert :ok = Session.send_prompt(session, "after identical reloads")
    assert_receive {:transport_request, 2, _reloaded_messages, _reloaded_options}
    await_idle(session)
    assert_receive {:wire_request, 2, reloaded_wire}
    assert wire_prefix(reloaded_wire) == {instructions, tools}

    assert {:ok, reloaded} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert reloaded.continuation.prefixes == original.continuation.prefixes
    assert :ok = stop_supervised({:session, context.suffix})
    restored = start_session(context, tool_call?: false, wire?: true)
    assert :ok = Session.load_session(restored, record)
    assert {:ok, _available, ["selected"]} = Session.list_skills(restored)
    assert :ok = Session.send_prompt(restored, "after restart")
    await_idle(restored)
    assert_receive {:transport_request, 1, restarted_messages, _options}
    assert_receive {:wire_request, 1, restarted_wire}

    assert Enum.take(restarted_messages, length(reloaded.continuation.messages)) ==
             reloaded.continuation.messages

    assert wire_prefix(restarted_wire) == {instructions, tools}

    assert Enum.any?(restarted_wire["input"], fn item ->
             item["type"] == "reasoning" and item["id"] == "rs_fixture_1" and
               item["encrypted_content"] == "fixture-opaque-1"
           end)

    assert Enum.filter(Session.messages(restored), &match?({:user, _text}, &1)) ==
             [{:user, "first"}, {:user, "after identical reloads"}, {:user, "after restart"}]

    assert {:ok, saved} =
             SessionStore.load(record, context.store_dir, artifact_runtime: context.runtime)

    assert Enum.take(saved.continuation.messages, length(reloaded.continuation.messages)) ==
             reloaded.continuation.messages

    assert saved.continuation.prefixes == original.continuation.prefixes

    assert {:error, {:portable_context_transition_required, _}} =
             Session.deactivate_skill(restored, "selected")

    assert {:ok, _available, ["selected"]} = Session.list_skills(restored)
    refute_received :callback_built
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
    session = start_live_session(context, tool_call?: false)
    assert {:ok, _skill} = Session.activate_skill(session, "selected")
    assert :ok = Session.send_prompt(session, "first")
    await_live_turn(session)
    skill_path = Path.join([context.project, ".minga", "skills", "selected", "SKILL.md"])

    File.write!(
      skill_path,
      "---\nname: selected\ndescription: Changed\n---\nChanged fixture instructions.\n"
    )

    trust_project!(context)

    assert {:error, {:portable_context_transition_required, _}} =
             Session.send_prompt(session, "next")

    assert {:ok, _available, ["selected"]} = Session.list_skills(session)
    refute_receive {:transport_request, 2, _messages, _options}, 0
  end

  defp await_live_tool_turn(session) do
    assert_receive {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{name: "prefix_write"}}}
    await_live_turn(session)
  end
end
