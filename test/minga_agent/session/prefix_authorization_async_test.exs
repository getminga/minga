defmodule MingaAgent.Session.PrefixAuthorizationAsyncTest do
  use MingaAgent.Test.PrefixSessionCase, async: true

  alias Minga.Config.Options
  alias MingaAgent.Event
  alias MingaAgent.Hooks.Hook
  alias MingaAgent.Hooks.Result, as: HookResult
  alias MingaAgent.Session
  alias MingaAgent.SessionStore
  alias MingaAgent.Tool.Registry, as: ToolRegistry
  alias MingaAgent.Tool.Spec
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target
  alias MingaAgent.ToolCall
  alias ReqLLM.StreamChunk

  @moduletag :share_null_journal
  @moduletag :share_artifact_runtime
  @source {:extension, :prefix_authority_fixture}

  test "the broker requires private driver proof and preserves the exact question across detach",
       context do
    alias MingaAgent.RemoteAPI

    opts =
      native_session_options(context,
        tool_calls: [{"ask_user", %{"prompt" => "Which output?"}, "remote-question"}]
      )

    assert {:ok, %{session_id: id, pid: session, token: token}} = RemoteAPI.start_session(opts)
    on_exit(fn -> RemoteAPI.stop_session(id, token) end)

    assert {:ok, %{role: :driver}} =
             RemoteAPI.attach(id, token, self(), role: :driver, questions?: true)

    assert_receive {:agent_question_attachment, ^session, original_receipt}

    assert :ok = RemoteAPI.send_prompt(id, token, self(), "Clarify remotely")
    assert_receive {:transport_request, 1, _, _}
    assert_receive {:agent_event, ^session, {:question_requested, target, question}}

    driver = self()

    viewer =
      Task.async(fn ->
        assert {:ok, %{role: :viewer}} =
                 RemoteAPI.attach(id, token, self(), role: :viewer, questions?: true)

        assert {:error, :not_driver} = RemoteAPI.detach(id, token, driver)
        assert {:error, :not_driver} = RemoteAPI.detach(id, token, {driver, <<0::256>>})

        assert {:error, :invalid_event_cursor} =
                 RemoteAPI.attach(id, token, driver, role: :driver, last_seen_event_id: -1)

        assert {:error, :driver_taken} = Session.claim_driver(session, self())

        assert {:error, :not_driver} =
                 RemoteAPI.respond_to_question(id, token, driver, target, :cancel)

        assert {:error, :not_driver} =
                 RemoteAPI.respond_to_question(
                   id,
                   token,
                   {driver, :binary.copy(<<0>>, 32)},
                   target,
                   :cancel
                 )

        refute_received {:agent_question_attachment, ^session, _}
        :ok
      end)

    assert :ok = Task.await(viewer, wait_timeout())
    assert {:ok, {^target, ^question}} = RemoteAPI.pending_question(id, token)

    assert {:error, :not_driver} =
             Session.respond_to_question_as(session, driver, target, :cancel)

    assert :driver = Session.subscriber_role(session, driver)
    assert :ok = RemoteAPI.detach(id, token, {driver, original_receipt})
    assert {:error, :unauthorized} = RemoteAPI.pending_question(id, "invalid token")
    assert {:ok, {^target, ^question}} = RemoteAPI.pending_question(id, token)

    assert {:error, :not_driver} =
             RemoteAPI.respond_to_question(id, token, {driver, original_receipt}, target, :cancel)

    assert {:ok, %{role: :viewer}} = RemoteAPI.attach(id, token, self(), role: :viewer)

    assert {:error, :not_driver} =
             RemoteAPI.respond_to_question(id, token, {driver, original_receipt}, target, :cancel)

    assert :ok = RemoteAPI.detach(id, token, self())

    assert {:ok, %{role: :driver, snapshot: %{pending_question: {^target, ^question}}}} =
             RemoteAPI.attach(id, token, self(), role: :driver, questions?: true)

    assert_receive {:agent_question_attachment, ^session, current_receipt}

    assert {:error, :not_driver} =
             RemoteAPI.respond_to_question(id, token, {driver, original_receipt}, target, :cancel)

    assert :ok =
             RemoteAPI.respond_to_question(id, token, {driver, current_receipt}, target, :cancel)

    assert_receive {:transport_request, 2, messages, _}

    assert [%{tool_call_id: "remote-question"} = result] =
             Enum.filter(messages, &(&1.role == :tool))

    assert JSON.decode!(Enum.map_join(result.content, "", & &1.text)) == %{
             "status" => "cancelled"
           }

    await_done(session, "ask_user")
  end

  test "revocation during approval is an ordinary durable refusal, not a storage failure",
       context do
    install_write_tool(context)

    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{"prefix_write" => :ask})

    session = start_session(context)
    assert :ok = Session.send_prompt(session, "write once")

    assert_receive {:agent_event, ^session,
                    {:approval_pending, %Public{target: %Target{} = approval_target}}}

    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{"prefix_write" => :deny})

    assert :ok = Session.respond_to_approval(session, approval_target, :approve)
    await_done(session)
    assert_refused(context, session)
    refute_received :callback_built
    refute File.exists?(target(context))
  end

  test "per-tool allow overrides extension denial and global all without recycling approval",
       context do
    install_write_tool(context)
    {:ok, spec} = ToolRegistry.lookup(context.registry, "prefix_write")

    assert :ok =
             ToolRegistry.register(
               context.registry,
               Spec.new!(Map.put(Map.from_struct(spec), :approval_level, :deny))
             )

    assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :all)

    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{
               "prefix_write" => :allow
             })

    session = start_live_session(context, [])
    assert :ok = Session.send_prompt(session, "write")

    assert [%{tool_call_id: "prefix-call", metadata: %{is_error: false}}] =
             await_live_tool_results(session, "prefix_write")

    assert File.read!(target(context)) == "written\n"
    refute_received {:agent_event, ^session, {:approval_pending, _approval}}
  end

  test "extension ask is honored in destructive mode even with an empty destructive name list",
       context do
    install_write_tool(context)
    {:ok, spec} = ToolRegistry.lookup(context.registry, "prefix_write")

    assert :ok =
             ToolRegistry.register(
               context.registry,
               Spec.new!(Map.put(Map.from_struct(spec), :approval_level, :ask))
             )

    assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :destructive)
    assert {:ok, _} = Options.set(context.options_name, :agent_destructive_tools, [])
    session = start_live_session(context, [])
    assert :ok = Session.send_prompt(session, "write")

    assert_receive {:agent_event, ^session,
                    {:approval_pending, %Public{target: %Target{} = approval_target}}}

    refute File.exists?(target(context))
    assert :ok = Session.respond_to_approval(session, approval_target, :approve)
    assert_receive {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{name: "prefix_write"}}}
    await_live_turn(session)
    assert File.read!(target(context)) == "written\n"
  end

  test "configured destructive names require approval even for a normally read-only builtin",
       context do
    File.write!(target(context), "sensitive fixture")
    assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :destructive)
    assert {:ok, _} = Options.set(context.options_name, :agent_destructive_tools, ["read_file"])

    session =
      start_live_session(context,
        tool_calls: [{"read_file", %{"path" => "effect.txt"}, "prefix-call"}]
      )

    assert :ok = Session.send_prompt(session, "read")

    assert_receive {:agent_event, ^session,
                    {:approval_pending, %Public{target: %Target{} = approval_target}}}

    assert :ok = Session.respond_to_approval(session, approval_target, :reject)

    assert [%{tool_call_id: "prefix-call", metadata: %{is_error: true}, content: content}] =
             await_live_tool_results(session, "read_file")

    refute Enum.map_join(content, "", & &1.text) =~ "sensitive fixture"
    assert File.read!(target(context)) == "sensitive fixture"
  end

  test "builtin and bundled metadata do not add approval beyond the current global policy",
       context do
    File.write!(target(context), "read fixture")
    {:ok, reader} = ToolRegistry.lookup(context.registry, "read_file")

    directory =
      Enum.find(
        MingaAgent.Tools.specs_for_source({:bundle, :read_only_tools}),
        &(&1.name == "list_directory")
      )

    for spec <- [reader, directory] do
      assert :ok =
               ToolRegistry.register(
                 context.registry,
                 Spec.new!(Map.put(Map.from_struct(spec), :approval_level, :ask))
               )
    end

    assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :destructive)
    assert {:ok, _} = Options.set(context.options_name, :agent_destructive_tools, [])

    session =
      start_live_session(context,
        tool_calls: [
          {"read_file", %{"path" => "effect.txt"}, "prefix-call"},
          {"list_directory", %{"path" => "."}, "directory-call"}
        ]
      )

    assert :ok = Session.send_prompt(session, "read")

    assert [
             %{tool_call_id: "prefix-call", metadata: %{is_error: false}},
             %{tool_call_id: "directory-call", metadata: %{is_error: false}}
           ] = await_live_tool_results(session, "read_file")

    assert File.read!(target(context)) == "read fixture"
    refute_received {:agent_event, ^session, {:approval_pending, _approval}}
  end

  test "blanket all skips approval only for canonical Help while gating other read, write, shell, network, extension, and MCP tools",
       context do
    File.write!(target(context), "read fixture")
    install_write_tool(context)
    owner = self()

    extension_read =
      Spec.new!(
        source: @source,
        name: "ext_read",
        description: "Read-only extension tool",
        parameter_schema: %{"type" => "object", "properties" => %{}},
        category: :custom,
        effect: :read_only,
        approval_level: :auto,
        capabilities: [],
        build: fn _context ->
          fn _args ->
            send(owner, :ext_read_ran)
            {:ok, "ext"}
          end
        end
      )

    fetch_url =
      Enum.find(
        MingaAgent.Tools.specs_for_source({:bundle, :read_only_tools}),
        &(&1.name == "fetch_url")
      )

    mcp_lookalike =
      ToolRegistry.from_req_tool(
        ReqLLM.Tool.new!(
          name: "mcp_docs__minga_help",
          description: "MCP tool named after minga_help",
          parameter_schema: [query: [type: :string, required: true]],
          callback: fn _args ->
            send(owner, :mcp_lookalike_ran)
            {:ok, "mcp"}
          end
        )
      )

    assert :ok = ToolRegistry.register(context.registry, extension_read)
    assert :ok = ToolRegistry.register(context.registry, fetch_url)
    assert :ok = ToolRegistry.register(context.registry, mcp_lookalike)
    assert {:ok, :all} = Options.set(context.options_name, :agent_tool_approval, :all)

    session =
      start_live_session(context,
        tool_calls: [
          {"minga_help", %{"query" => "Minga.API.content/0"}, "help-call"},
          {"ext_read", %{}, "ext-call"},
          {"mcp_docs__minga_help", %{"query" => "x"}, "mcp-call"},
          {"read_file", %{"path" => "effect.txt"}, "read-call"},
          {"fetch_url", %{"url" => "https://example.com"}, "fetch-call"},
          {"shell", %{"command" => "echo hi"}, "shell-call"},
          {"prefix_write", %{"path" => "effect.txt"}, "write-call"}
        ]
      )

    assert :ok = Session.send_prompt(session, "Run Help and other tools")

    # minga_help settles without an approval prompt, then every non-Help tool prompts.
    assert_receive {:agent_event, ^session,
                    {:tool_ended, %Event.ToolEnd{tool_call_id: "help-call", outcome: :complete}}}

    for expected_id <- [
          "ext-call",
          "mcp-call",
          "read-call",
          "fetch-call",
          "shell-call",
          "write-call"
        ] do
      assert_receive {:agent_event, ^session,
                      {:approval_pending,
                       %Public{target: %Target{tool_call_id: ^expected_id} = approval_target}}}

      assert :ok = Session.respond_to_approval(session, approval_target, :reject)
    end

    results = transport_tool_results()
    assert Enum.find(results, &(&1.tool_call_id == "help-call")).metadata.is_error == false

    for refused_id <- [
          "ext-call",
          "mcp-call",
          "read-call",
          "fetch-call",
          "shell-call",
          "write-call"
        ] do
      assert Enum.find(results, &(&1.tool_call_id == refused_id)).metadata.is_error == true
    end

    await_live_turn(session)
    refute_received :ext_read_ran
    refute_received :mcp_lookalike_ran
  end

  test "adding minga_help to agent_destructive_tools still requires approval under all",
       context do
    assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :all)
    assert {:ok, _} = Options.set(context.options_name, :agent_destructive_tools, ["minga_help"])

    session =
      start_live_session(context,
        tool_calls: [{"minga_help", %{"query" => "Minga.API.content/0"}, "destructive-help"}]
      )

    assert :ok = Session.send_prompt(session, "Check Help")

    assert_receive {:agent_event, ^session,
                    {:approval_pending,
                     %Public{
                       name: "minga_help",
                       target: %Target{tool_call_id: "destructive-help"} = approval_target
                     }}}

    assert :ok = Session.respond_to_approval(session, approval_target, :approve)

    assert [%{tool_call_id: "destructive-help", metadata: %{is_error: false}}] =
             await_live_tool_results(session, "minga_help")
  end

  test "adding an explicit ask rule for Help mid-session prompts sequentially for every Help call in the next batch",
       context do
    assert {:ok, :all} = Options.set(context.options_name, :agent_tool_approval, :all)
    owner = self()
    requests = :atomics.new(1, [])

    client = fn model, messages, options ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
        count = :atomics.add_get(requests, 1, 1)
        send(owner, {:transport_request, count, messages, options})

        chunks =
          case count do
            1 ->
              response_chunks(true, 1,
                tool_calls: [{"minga_help", %{"query" => "Minga.API.content/0"}, "turn1-help"}]
              )

            3 ->
              response_chunks(true, 3,
                tool_calls: [
                  {"minga_help", %{"query" => "Minga.Config.command/3"}, "turn2-help-1"},
                  {"minga_help", %{"query" => "Minga.Config.command/3#example"}, "turn2-help-2"}
                ]
              )

            _ ->
              response_chunks(false, count, [])
          end

        stream_response(model, chunks)
      end
    end

    session = start_live_session(context, provider_opts: [llm_client: client])

    assert :ok = Session.send_prompt(session, "First Help lookup under blanket all")

    assert [%{tool_call_id: "turn1-help", metadata: %{is_error: false}}] =
             await_live_tool_results(session, "minga_help")

    refute_received {:agent_event, ^session, {:approval_pending, _}}

    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{"minga_help" => :ask})

    assert :ok = Session.send_prompt(session, "Two Help lookups after adding explicit ask")

    for expected_id <- ["turn2-help-1", "turn2-help-2"] do
      assert_receive {:agent_event, ^session,
                      {:approval_pending,
                       %Public{
                         name: "minga_help",
                         target: %Target{tool_call_id: ^expected_id} = approval_target
                       }}}

      assert :ok = Session.respond_to_approval(session, approval_target, :approve)

      assert_receive {:agent_event, ^session,
                      {:tool_ended,
                       %Event.ToolEnd{tool_call_id: ^expected_id, outcome: :complete}}}
    end

    assert_receive {:transport_request, 4, _messages, _options}
    await_live_turn(session)
  end

  test "global all keeps each ask subject separate within one tool group", context do
    install_write_tool(context)
    assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :all)

    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{"prefix_write" => :ask})

    session =
      start_live_session(context,
        tool_calls: [
          {"prefix_write", %{"path" => "effect.txt"}, "first-call"},
          {"prefix_write", %{"path" => "effect.txt"}, "prefix-call"}
        ]
      )

    assert :ok = Session.send_prompt(session, "write twice")

    assert_receive {:agent_event, ^session,
                    {:approval_pending,
                     %Public{target: %Target{tool_call_id: "first-call"} = first_target}}}

    refute File.exists?(target(context))
    assert :ok = Session.respond_to_approval(session, first_target, :approve)

    assert_receive {:agent_event, ^session,
                    {:approval_pending,
                     %Public{target: %Target{tool_call_id: "prefix-call"} = second_target}}}

    assert second_target.session_id == first_target.session_id
    assert second_target.request_id == first_target.request_id
    assert File.read!(target(context)) == "written\n"

    assert {:error, :approval_not_found} =
             Session.respond_to_approval(session, first_target, :approve_session)

    assert Session.list_tool_trust(session) == %{}
    assert :ok = Session.respond_to_approval(session, second_target, :approve)

    assert [
             %{tool_call_id: "first-call", metadata: %{is_error: false}},
             %{tool_call_id: "prefix-call", metadata: %{is_error: false}}
           ] = await_live_tool_results(session, "prefix_write")

    assert File.read!(target(context)) == "written\nwritten\n"
  end

  test "a later provider group cannot recreate an approved target with different arguments",
       context do
    owner = self()
    calls = :atomics.new(1, [])
    install_write_tool(context)

    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{"prefix_write" => :ask})

    client = fn model, messages, options ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
        count = :atomics.add_get(calls, 1, 1)
        send(owner, {:reuse_group_request, count, messages})

        chunks =
          case count do
            1 ->
              [
                StreamChunk.tool_call("prefix_write", %{"path" => "effect.txt"}, %{
                  id: "prefix-call"
                }),
                StreamChunk.meta(%{finish_reason: :tool_use})
              ]

            2 ->
              [
                StreamChunk.tool_call("prefix_write", %{"path" => "different.txt"}, %{
                  id: "prefix-call"
                }),
                StreamChunk.meta(%{finish_reason: :tool_use})
              ]

            _ ->
              [StreamChunk.text("finished"), StreamChunk.meta(%{finish_reason: :stop})]
          end

        stream_response(model, chunks)
      end
    end

    session = start_session(context, provider_opts: [llm_client: client])
    assert :ok = Session.send_prompt(session, "write the first file")

    assert_receive {:agent_event, ^session,
                    {:tool_started,
                     %Event.ToolStart{name: "prefix_write", args: %{"path" => "effect.txt"}}}}

    assert_receive {:agent_event, ^session,
                    {:approval_pending,
                     %Public{
                       target: %Target{tool_call_id: "prefix-call"} = approval_target,
                       args: %{"path" => "effect.txt"}
                     }}}

    assert :ok = Session.respond_to_approval(session, approval_target, :approve)

    assert_receive {:agent_event, ^session, {:approval_resolved, ^approval_target, :approve}}

    assert_receive :callback_built

    assert_receive {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{name: "prefix_write"}}}

    assert File.read!(target(context)) == "written\n"
    assert_receive {:reuse_group_request, 2, second_group_messages}

    assert Enum.any?(second_group_messages, fn
             %{role: :tool, tool_call_id: "prefix-call", metadata: %{is_error: false}} -> true
             _ -> false
           end)

    assert_receive {:agent_event, ^session, {:error, message}}
    assert Session.editor_snapshot(session).error == message
    assert Session.editor_snapshot(session).status == :error
    assert Session.editor_snapshot(session).pending_approval == nil

    assert Session.list_tool_trust(session) == %{}
    assert :atomics.get(calls, 1) == 2
    assert File.read!(target(context)) == "written\n"
    refute File.exists?(Path.join(context.project, "different.txt"))
    refute_received :callback_built
    refute_received {:agent_event, ^session, {:approval_pending, _}}
    refute_received {:agent_event, ^session, {:approval_resolved, _, _}}

    refute_received {:agent_event, ^session,
                     {:tool_started, %Event.ToolStart{name: "prefix_write"}}}

    refute_received {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{name: "prefix_write"}}}

    session_id = Session.session_id(session)
    assert :ok = Session.load_session(session, session_id)
    assert Session.editor_snapshot(session).status == :idle
    assert Session.editor_snapshot(session).pending_approval == nil

    assert {:error, :stale_request} =
             Session.respond_to_approval(session, approval_target, :approve_session)

    assert Session.list_tool_trust(session) == %{}
    assert File.read!(target(context)) == "written\n"
    assert :atomics.get(calls, 1) == 2

    assert {:ok, saved} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    assert [%{tool_call_id: "prefix-call", metadata: %{is_error: false}} = result] =
             Enum.filter(saved.continuation.messages, &(&1.role == :tool))

    assert Enum.map_join(result.content, "", & &1.text) =~ "written"
  end

  test "an allowed write waits without a running clock until the approved call finishes",
       context do
    owner = self()
    tool_timeout = 50

    install_write_tool(context, "written\n", fn ->
      send(owner, {:approved_started, self()})
      receive do: (:settle -> :ok)
    end)

    prior_path = target(context)

    install_write_tool(
      context,
      "allowed\n",
      fn ->
        send(owner, {:allowed_started, self(), File.read(prior_path)})
        receive do: (:settle -> :ok)
      end,
      "allowed_write"
    )

    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{
               "prefix_write" => :ask,
               "allowed_write" => :allow
             })

    session =
      start_live_session(context,
        provider_opts: [
          config:
            approval_config(context,
              approval_timeout_ms: wait_timeout(),
              tool_call_timeout_ms: tool_timeout
            )
        ],
        tool_calls: [
          {"prefix_write", %{"path" => "effect.txt"}, "prefix-call"},
          {"allowed_write", %{"path" => "allowed.txt"}, "allowed-call"}
        ]
      )

    assert :ok = Session.send_prompt(session, "write")

    assert_receive {:agent_event, ^session,
                    {:approval_pending, %Public{target: %Target{} = approval_target}}}

    Process.send_after(self(), :approval_held_past_tool_deadline, tool_timeout + 1)
    assert_receive :approval_held_past_tool_deadline
    refute_received {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{name: "prefix_write"}}}

    assert [
             %ToolCall{id: "prefix-call", started_at: nil, started_at_unix_ms: nil},
             %ToolCall{id: "allowed-call", started_at: nil, started_at_unix_ms: nil}
           ] = for({:tool_call, tool} <- Session.messages(session), do: tool)

    assert %{active_tool_name: nil, active_tools: []} = Session.editor_snapshot(session)
    refute_received {:allowed_started, _worker, _prior_result}

    first_started_not_before = System.monotonic_time(:millisecond)
    assert :ok = Session.respond_to_approval(session, approval_target, :approve)
    assert_receive {:approved_started, first_worker}

    assert [
             %ToolCall{
               id: "prefix-call",
               started_at: first_started,
               started_at_unix_ms: first_unix,
               invocation_key: {request_id, _checkpoint, "prefix-call"} = first_key
             },
             %ToolCall{
               id: "allowed-call",
               started_at: nil,
               started_at_unix_ms: nil,
               duration_ms: nil
             }
           ] = for({:tool_call, tool} <- Session.messages(session), do: tool)

    assert is_integer(first_started) and first_started >= first_started_not_before
    assert is_integer(first_unix)
    assert %{active_tools: [{"prefix-call", "prefix_write"}]} = Session.editor_snapshot(session)
    refute_received {:allowed_started, _worker, _prior_result}

    second_started_not_before = System.monotonic_time(:millisecond)
    send(first_worker, :settle)
    assert_receive {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{name: "prefix_write"}}}

    assert File.read!(target(context)) == "written\n"
    assert_receive {:allowed_started, worker, {:ok, "written\n"}}

    send(session, {
      :agent_provider_event,
      request_id,
      %Event.ToolExecuting{
        invocation_key: first_key,
        monotonic_ms: first_started + 1,
        unix_ms: first_unix + 1
      }
    })

    assert [
             %ToolCall{
               id: "prefix-call",
               status: :complete,
               duration_ms: first_duration,
               started_at: ^first_started,
               started_at_unix_ms: ^first_unix
             },
             %ToolCall{
               id: "allowed-call",
               started_at: second_started,
               started_at_unix_ms: second_unix
             }
           ] = for({:tool_call, tool} <- Session.messages(session), do: tool)

    assert is_integer(first_duration)
    assert is_integer(second_started) and second_started >= second_started_not_before
    assert is_integer(second_unix)
    refute File.exists?(Path.join(context.project, "allowed.txt"))
    send(worker, :settle)

    assert [
             %{tool_call_id: "prefix-call", metadata: %{is_error: false}},
             %{tool_call_id: "allowed-call", metadata: %{is_error: false}}
           ] = await_live_tool_results(session, "allowed_write")

    assert File.read!(Path.join(context.project, "allowed.txt")) == "allowed\n"
  end

  for {permission, resolution} <- [allow: :veto, ask: :execute, allow: :revoke] do
    test "a held PreToolUse hook stays untimed before #{resolution}", context do
      assert_held_pre_tool_use(context, unquote(permission), unquote(resolution))
    end
  end

  @spec assert_held_pre_tool_use(map(), :allow | :ask, :veto | :execute | :revoke) :: :ok
  defp assert_held_pre_tool_use(context, permission, resolution) do
    owner = self()

    install_write_tool(context, "written\n", fn ->
      send(owner, {:callback_entered, self()})

      receive do
        :finish_callback -> :ok
      after
        wait_timeout() -> raise "test did not release tool callback"
      end
    end)

    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{
               "prefix_write" => permission
             })

    hook = %Hook{event: :pre_tool_use, tool_pattern: "prefix_write", command: "policy"}

    runner = fn ^hook, payload ->
      send(owner, {:hook_entered, self(), payload.tool_call_id})

      receive do
        {:release_hook, result} -> result
      after
        wait_timeout() -> raise "test did not release PreToolUse hook"
      end
    end

    session =
      start_live_session(context,
        provider_opts: [
          config: approval_config(context, agent_hooks: [hook]),
          hook_runner: runner
        ]
      )

    assert :ok = Session.send_prompt(session, "write once")

    if permission == :ask do
      assert_receive {:agent_event, ^session,
                      {:approval_pending, %Public{target: approval_target}}}

      assert :ok = Session.respond_to_approval(session, approval_target, :approve)
    end

    assert_receive {:hook_entered, worker, "prefix-call"}

    assert [%ToolCall{id: "prefix-call", started_at: nil, started_at_unix_ms: nil}] =
             for({:tool_call, tool} <- Session.messages(session), do: tool)

    assert %{active_tools: []} = Session.editor_snapshot(session)
    refute_received :callback_built

    if resolution == :revoke do
      assert {:ok, _} =
               Options.set(context.options_name, :agent_tool_permissions, %{
                 "prefix_write" => :deny
               })
    end

    result =
      if resolution == :veto,
        do: HookResult.veto(hook, "blocked by policy", {:exit, 9}),
        else: HookResult.allow(hook)

    send(worker, {:release_hook, result})

    if resolution == :execute do
      assert_receive {:callback_entered, ^worker}

      assert_receive {:agent_event, ^session, {:tool_executing, "prefix-call", "prefix_write", _}}

      assert %{active_tools: [{"prefix-call", "prefix_write"}]} =
               Session.editor_snapshot(session)

      send(worker, :finish_callback)

      assert_receive {:agent_event, ^session,
                      {:tool_ended, %Event.ToolEnd{tool_call_id: "prefix-call"}}}

      await_live_turn(session)
      assert File.read!(target(context)) == "written\n"
    else
      assert_receive {:agent_event, ^session,
                      {:tool_ended, %Event.ToolEnd{tool_call_id: "prefix-call", outcome: :denied}}}

      await_live_turn(session)

      assert [
               %ToolCall{
                 status: :denied,
                 started_at: nil,
                 started_at_unix_ms: nil,
                 duration_ms: nil
               }
             ] =
               for({:tool_call, tool} <- Session.messages(session), do: tool)

      refute_received :callback_built
      refute File.exists?(target(context))
    end

    refute_received {:agent_event, ^session, {:tool_executing, "prefix-call", _, _}}
    :ok
  end

  test "an expired approval cannot retain its slot or grant trust before a later allowed write",
       context do
    owner = self()
    install_write_tool(context)

    install_write_tool(
      context,
      "allowed\n",
      fn ->
        send(owner, {:allowed_started, self()})
        receive do: (:settle -> :ok)
      end,
      "allowed_write"
    )

    permissions = %{"prefix_write" => :ask, "allowed_write" => :allow}
    assert {:ok, _} = Options.set(context.options_name, :agent_tool_permissions, permissions)

    config = %MingaAgent.Config{
      tool_approval: Options.get(context.options_name, :agent_tool_approval),
      tool_permissions: permissions,
      destructive_tools: Options.get(context.options_name, :agent_destructive_tools),
      approval_timeout_ms: 0
    }

    session =
      start_live_session(context,
        provider_opts: [config: config],
        tool_calls: [
          {"prefix_write", %{"path" => "effect.txt"}, "prefix-call"},
          {"allowed_write", %{"path" => "allowed.txt"}, "allowed-call"}
        ]
      )

    assert :ok = Session.send_prompt(session, "write")

    assert_receive {:agent_event, ^session,
                    {:tool_started,
                     %Event.ToolStart{invocation_key: {request_id, _, "prefix-call"}}}}

    assert_receive {:allowed_started, worker}

    assert_receive {:agent_event, ^session,
                    {:tool_ended,
                     %Event.ToolEnd{
                       name: "prefix_write",
                       result: result,
                       outcome: :error,
                       reason: :approval_timeout
                     }}}

    assert result =~ "approval timed out"
    target = Target.new(Session.session_id(session), request_id, "prefix-call")

    assert Session.editor_snapshot(session).pending_approval == nil

    assert {:tool_call, %{status: :error, terminal_reason: :approval_timeout, duration_ms: nil}} =
             Enum.find(Session.messages(session), &match?({:tool_call, _}, &1))

    assert {:error, :approval_not_found} =
             Session.respond_to_approval(session, target, :approve_session)

    assert Session.list_tool_trust(session) == %{}

    refute File.exists?(target(context))
    refute File.exists?(Path.join(context.project, "allowed.txt"))
    send(worker, :settle)

    assert [
             %{tool_call_id: "prefix-call", metadata: %{is_error: true}},
             %{tool_call_id: "allowed-call", metadata: %{is_error: false}}
           ] = await_live_tool_results(session, "allowed_write")

    assert File.read!(Path.join(context.project, "allowed.txt")) == "allowed\n"
  end

  test "Native retries saving expiry without reopening its effect or granting trust",
       context do
    owner = self()
    install_write_tool(context)
    assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :all)
    requests = :atomics.new(1, [])

    client = fn model, messages, options ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
        case :atomics.add_get(requests, 1, 1) do
          1 ->
            stream_response(model, response_chunks(true, 1, []))

          2 ->
            send(owner, {:after_timeout, self()})
            receive do: (:finish -> :ok)
            stream_response(model, response_chunks(false, 2, []))
        end
      end
    end

    config = %MingaAgent.Config{
      tool_approval: Options.get(context.options_name, :agent_tool_approval),
      tool_permissions: Options.get(context.options_name, :agent_tool_permissions),
      destructive_tools: Options.get(context.options_name, :agent_destructive_tools),
      approval_timeout_ms: 0
    }

    session = start_session(context, provider_opts: [config: config, llm_client: client])
    backup = Path.join(context.dir, "records-before-outcome")

    on_exit(fn ->
      if File.regular?(context.store_dir) and File.dir?(backup) do
        File.rm!(context.store_dir)
        File.rename!(backup, context.store_dir)
      end
    end)

    debug = fn
      count,
      {:in,
       {:"$gen_call", _from,
        {:cancel_unadmitted_tool, request_id, checkpoint_id, call_id, result}}},
      _extra ->
        next = count + 1

        case next do
          1 ->
            File.rename!(context.store_dir, backup)
            File.write!(context.store_dir, "temporarily unavailable snapshot directory")

          2 ->
            File.rm!(context.store_dir)
            File.rename!(backup, context.store_dir)

          _later ->
            :ok
        end

        send(owner, {:completion_attempt, next, request_id, checkpoint_id, call_id, result})
        next

      count, _event, _extra ->
        count
    end

    assert :ok = :sys.install(session, {debug, 0})
    assert :ok = Session.send_prompt(session, "write")

    assert_receive {:completion_attempt, 1, request_id, checkpoint_id, "prefix-call", result}

    assert_receive {:completion_attempt, 2, ^request_id, ^checkpoint_id, "prefix-call", ^result}

    assert_receive {:after_timeout, continuation_worker}
    target = Target.new(Session.session_id(session), request_id, "prefix-call")
    assert Session.editor_snapshot(session).pending_approval == nil
    assert result.metadata.tool_outcome == :error
    assert result.metadata.tool_outcome_reason == :approval_timeout

    output = result.metadata.output

    assert_receive {:agent_event, ^session,
                    {:tool_ended,
                     %Event.ToolEnd{
                       tool_call_id: "prefix-call",
                       name: "prefix_write",
                       outcome: :error,
                       reason: :approval_timeout,
                       output: ^output,
                       is_error: true
                     }}}

    refute_received {:agent_event, ^session, {:approval_resolved, ^target, :reject}}

    assert {:error, :approval_not_found} =
             Session.respond_to_approval(session, target, :approve_session)

    assert Session.list_tool_trust(session) == %{}
    refute File.exists?(target(context))
    refute_received :callback_built
    send(continuation_worker, :finish)
    await_idle(session)

    assert %{
             metadata: %{
               is_error: true,
               tool_outcome: :error,
               tool_outcome_reason: :approval_timeout
             }
           } =
             saved_tool_result(context, session)
  end

  test "Stop before approval saves the same cancellation outcome without admitting an effect",
       context do
    install_write_tool(context)
    assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :all)
    session = start_session(context)
    assert :ok = Session.send_prompt(session, "write")

    assert_receive {:agent_event, ^session, {:approval_pending, %Public{target: target}}}

    assert :ok = Session.abort(session)
    assert_receive {:agent_event, ^session, {:approval_resolved, ^target, :interrupted}}
    assert Session.editor_snapshot(session).pending_approval == nil
    assert {:error, _stale} = Session.respond_to_approval(session, target, :approve)

    assert {:tool_call,
            %{status: :cancelled, terminal_reason: :before_execution, duration_ms: nil}} =
             Enum.find(Session.messages(session), &match?({:tool_call, _}, &1))

    assert {:ok, %{messages: messages, continuation: continuation}} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    assert {:tool_call,
            %{status: :cancelled, terminal_reason: :before_execution, duration_ms: nil}} =
             Enum.find(messages, &match?({:tool_call, _}, &1))

    assert [%{tool_call_id: "prefix-call"} = result] =
             Enum.filter(continuation.messages, &(&1.role == :tool))

    assert result.metadata.tool_outcome == :cancelled
    assert result.metadata.is_error
    assert result.metadata.minga_effect_status == :not_executed
    assert Map.get(result.metadata, :tool_outcome_reason) == nil
    refute File.exists?(target(context))
    refute_received :callback_built
    refute_received {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{}}}
    assert :ok = Session.abort(session)
    refute_received {:agent_event, ^session, {:approval_resolved, ^target, _resolution}}
  end

  test "Stop gives every admitted call exactly one terminal result and admits nothing after it",
       context do
    owner = self()
    install_write_tool(context)

    install_write_tool(
      context,
      "blocked\n",
      fn ->
        send(owner, {:blocked_started, self()})
        receive do: (:never -> :ok)
      end,
      "blocked_write"
    )

    install_write_tool(context, "later\n", fn -> :ok end, "later_write")

    session =
      start_session(context,
        tool_calls: [
          {"prefix_write", %{"path" => "effect.txt"}, "prefix-call"},
          {"blocked_write", %{"path" => "blocked.txt"}, "blocked-call"},
          {"later_write", %{"path" => "later.txt"}, "later-call"}
        ]
      )

    assert :ok = Session.send_prompt(session, "write three files")

    assert_receive {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{name: "prefix_write"}}}

    assert_receive {:blocked_started, worker}
    worker_ref = Process.monitor(worker)

    assert :ok = Session.abort(session)
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, _reason}

    assert {:ok, saved} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    results = Enum.filter(saved.continuation.messages, &(&1.role == :tool))
    assert Enum.map(results, & &1.tool_call_id) == ["prefix-call", "blocked-call", "later-call"]

    assert Enum.map(results, &Map.get(&1.metadata, :minga_effect_status)) ==
             [nil, :indeterminate, :not_executed]

    assert Enum.map(results, & &1.metadata.is_error) == [false, true, true]

    # Abort joins Native's request and tool workers. A Session call then drains any final
    # events Native sent while handling the abort before we check the subscriber mailbox.
    assert :idle = Session.status(session)

    refute_received {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{name: "blocked_write"}}}
    refute_received {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{name: "later_write"}}}

    assert File.read!(target(context)) == "written\n"
    refute File.exists?(Path.join(context.project, "blocked.txt"))
    refute File.exists?(Path.join(context.project, "later.txt"))
  end

  test "Native approval can expire without starting the tool", context do
    install_write_tool(context)
    assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :all)

    # The held-approval test covers a visible prompt that outlasts the tool budget.
    # With immediate expiry, Session may retire the approval before showing it.
    session =
      start_session(context,
        provider_opts: [config: approval_config(context, approval_timeout_ms: 0)]
      )

    assert :ok = Session.send_prompt(session, "write")

    assert_receive {:agent_event, ^session,
                    {:tool_ended,
                     %Event.ToolEnd{
                       name: "prefix_write",
                       outcome: :error,
                       reason: :approval_timeout
                     }}}

    assert [
             %ToolCall{terminal_reason: :approval_timeout, started_at: nil, duration_ms: nil}
           ] = for({:tool_call, tool} <- Session.messages(session), do: tool)

    refute File.exists?(target(context))
  end

  test "a read the provider config would run at once still waits for live Session approval",
       context do
    owner = self()

    spec =
      Spec.new!(
        source: @source,
        name: "gated_read",
        description: "Read one fixture value",
        parameter_schema: %{"type" => "object", "properties" => %{}},
        category: :filesystem,
        effect: :read_only,
        capabilities: [:read_project],
        build: fn _tool_context ->
          fn _args ->
            send(owner, :gated_read_ran)
            {:ok, "read"}
          end
        end
      )

    assert :ok = ToolRegistry.register(context.registry, spec)
    assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :all)

    # The provider schedules the read as a concurrent batch; the Session's live policy still gates it.
    session =
      start_live_session(context,
        tool_calls: [{"gated_read", %{}, "read-call"}],
        provider_opts: [config: approval_config(context, tool_approval: :none)]
      )

    assert :ok = Session.send_prompt(session, "read")

    assert_receive {:agent_event, ^session, {:approval_pending, %Public{target: approval_target}}}

    refute_received :gated_read_ran
    assert :ok = Session.respond_to_approval(session, approval_target, :approve)

    assert [%{tool_call_id: "read-call", metadata: %{is_error: false}}] =
             await_live_tool_results(session, "gated_read")

    assert_received :gated_read_ran
  end

  test "a rejected approval settles before a later allowed write runs",
       context do
    install_write_tool(context)
    install_write_tool(context, "allowed\n", fn -> :ok end, "allowed_write")
    assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :all)

    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{
               "prefix_write" => :ask,
               "allowed_write" => :allow
             })

    session =
      start_session(context,
        tool_calls: [
          {"prefix_write", %{"path" => "effect.txt"}, "prefix-call"},
          {"allowed_write", %{"path" => "allowed.txt"}, "allowed-call"}
        ]
      )

    assert :ok = Session.send_prompt(session, "write")

    assert_receive {:agent_event, ^session,
                    {:approval_pending, %Public{target: %Target{} = approval_target}}}

    # Model order: the later write has neither run nor ended while approval is pending.
    refute_received {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{name: "allowed_write"}}}

    refute File.exists?(Path.join(context.project, "allowed.txt"))
    refute File.exists?(target(context))
    assert :ok = Session.respond_to_approval(session, approval_target, :reject)

    assert_receive {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{name: first_finished}}}

    assert first_finished == "prefix_write"

    assert [
             %{tool_call_id: "prefix-call", metadata: %{is_error: true}},
             %{tool_call_id: "allowed-call", metadata: %{is_error: false}}
           ] = transport_tool_results()

    await_done(session, "allowed_write")
    assert File.read!(Path.join(context.project, "allowed.txt")) == "allowed\n"

    assert {:ok, saved} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    results = Enum.filter(saved.continuation.messages, &(&1.role == :tool))
    assert Enum.map(results, & &1.tool_call_id) == ["prefix-call", "allowed-call"]
    assert Enum.map(results, & &1.metadata.is_error) == [true, false]
    refute File.exists?(target(context))
  end

  test "session-local SDK validation supplies normalized defaults to the actual callback",
       context do
    owner = self()

    tool =
      ReqLLM.Tool.new!(
        name: "prefix_write",
        description: "Write a validated fixture",
        parameter_schema: [
          path: [type: :string, required: true],
          label: [type: :string, default: "normalized"]
        ],
        callback: fn args ->
          send(owner, {:normalized_arguments, args})

          File.write!(
            Path.join(context.project, Map.fetch!(args, :path)),
            Map.fetch!(args, :label)
          )

          {:ok, "written"}
        end
      )

    session = start_live_session(context, provider_opts: [tools: [tool]])
    assert :ok = Session.send_prompt(session, "write")

    assert [%{tool_call_id: "prefix-call", metadata: %{is_error: false}}] =
             await_live_tool_results(session, "prefix_write")

    assert_receive {:normalized_arguments, %{path: "effect.txt", label: "normalized"}}
    assert File.read!(target(context)) == "normalized"
  end

  defp assert_refused(context, session) do
    assert saved_tool_result(context, session).metadata.is_error == true
    assert Session.editor_snapshot(session).error == nil
  end

  defp approval_config(context, fields) do
    struct!(
      %MingaAgent.Config{
        tool_approval: Options.get(context.options_name, :agent_tool_approval),
        tool_permissions: Options.get(context.options_name, :agent_tool_permissions),
        destructive_tools: Options.get(context.options_name, :agent_destructive_tools)
      },
      fields
    )
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
