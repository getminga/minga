defmodule MingaAgent.Session.PrefixAuthorizationAsyncTest do
  use MingaAgent.Test.PrefixSessionCase, async: true

  import MingaEditor.CommandStateHelpers, only: [command_state: 1, settle_effects: 2]

  alias Minga.Buffer.ControllableFileSystem
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Config.Options
  alias Minga.Test.Call
  alias MingaAgent.Event
  alias MingaAgent.Hooks.Hook
  alias MingaAgent.Hooks.Result, as: HookResult
  alias MingaAgent.ProjectView
  alias MingaAgent.Session
  alias MingaAgent.SessionStore
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Registry, as: ToolRegistry
  alias MingaAgent.Tool.Spec
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target
  alias MingaAgent.ToolCall
  alias MingaEditor.Commands.Editing
  alias MingaEditor.Effect.Outcome, as: EffectOutcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.PromptUI
  alias MingaEditor.Shell.Traditional.{NoticeWorkflow, RejectWorkflow, TaskRejectWrite}
  alias ReqLLM.StreamChunk

  @source {:extension, :prefix_authority_fixture}

  defmodule ShellResultBackend do
    @moduledoc false
    @behaviour MingaAgent.Tools.ProcessBackend

    @impl true
    def find(_pattern, _path, _opts, _exec_opts), do: {:error, "unsupported"}

    @impl true
    def grep(_pattern, _path, _opts, _exec_opts), do: {:error, "unsupported"}

    @impl true
    def shell("mix test test/retry_test.exs", _cwd, _timeout_secs, opts) do
      Keyword.fetch!(opts, :on_exit_status).(2)
      {:ok, "Result: 3/4 passed\nFailed: 1 test\n[exit code: 2]"}
    end

    def shell("exit " <> code, _cwd, _timeout_secs, opts) do
      status = String.to_integer(code)
      Keyword.fetch!(opts, :on_exit_status).(status)
      {:error, {:incomplete, :capture_byte_limit, "retained command output"}}
    end

    def shell("printf partial; exit 0", _cwd, _timeout_secs, opts) do
      Keyword.fetch!(opts, :on_exit_status).(0)
      {:error, {:incomplete, :session_disk_quota, "retained command output"}}
    end

    def shell("printf preview; exit " <> code, _cwd, _timeout_secs, opts) do
      status = String.to_integer(code)
      Keyword.fetch!(opts, :on_data).("command preview")
      Keyword.fetch!(opts, :on_exit_status).(status)
      {:error, :disk_full}
    end

    def shell("printf unobserved", _cwd, _timeout_secs, _opts),
      do: {:error, {:incomplete, :disk_full, "interrupted command output"}}
  end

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

    session = start_session(context)
    assert :ok = Session.send_prompt(session, "write")
    await_done(session)
    assert File.read!(target(context)) == "written\n"
    refute_received {:agent_event, ^session, {:approval_pending, _approval}}
    assert saved_tool_result(context, session).metadata.is_error == false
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
    session = start_session(context)
    assert :ok = Session.send_prompt(session, "write")

    assert_receive {:agent_event, ^session,
                    {:approval_pending, %Public{target: %Target{} = approval_target}}}

    refute File.exists?(target(context))
    assert :ok = Session.respond_to_approval(session, approval_target, :approve)
    await_done(session)
    assert File.read!(target(context)) == "written\n"
  end

  test "configured destructive names require approval even for a normally read-only builtin",
       context do
    File.write!(target(context), "sensitive fixture")
    assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :destructive)
    assert {:ok, _} = Options.set(context.options_name, :agent_destructive_tools, ["read_file"])

    session =
      start_session(context,
        tool_calls: [{"read_file", %{"path" => "effect.txt"}, "prefix-call"}]
      )

    assert :ok = Session.send_prompt(session, "read")

    assert_receive {:agent_event, ^session,
                    {:approval_pending, %Public{target: %Target{} = approval_target}}}

    assert :ok = Session.respond_to_approval(session, approval_target, :reject)
    await_done(session, "read_file")
    result = saved_tool_result(context, session)
    assert result.metadata.is_error == true
    refute Enum.map_join(result.content, "", & &1.text) =~ "sensitive fixture"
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
      start_session(context,
        tool_calls: [
          {"read_file", %{"path" => "effect.txt"}, "prefix-call"},
          {"list_directory", %{"path" => "."}, "directory-call"}
        ]
      )

    assert :ok = Session.send_prompt(session, "read")
    await_done(session, "read_file")
    assert saved_tool_result(context, session).metadata.is_error == false
    assert File.read!(target(context)) == "read fixture"
    refute_received {:agent_event, ^session, {:approval_pending, _approval}}
  end

  test "global all keeps each ask subject separate within one tool group", context do
    install_write_tool(context)
    assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :all)

    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{"prefix_write" => :ask})

    session =
      start_session(context,
        tool_calls: [
          {"prefix_write", %{"path" => "effect.txt"}, "first-call"},
          {"prefix_write", %{"path" => "effect.txt"}, "prefix-call"}
        ]
      )

    assert :ok = Session.send_prompt(session, "write twice")

    assert_receive {:agent_event, ^session,
                    {:approval_pending,
                     %Public{target: %Target{tool_call_id: "first-call"} = first_target}}}

    assert :ok = Session.respond_to_approval(session, first_target, :approve)

    assert_receive {:agent_event, ^session,
                    {:approval_pending,
                     %Public{target: %Target{tool_call_id: "prefix-call"} = second_target}}}

    assert second_target.session_id == first_target.session_id
    assert second_target.request_id == first_target.request_id

    assert {:error, :approval_not_found} =
             Session.respond_to_approval(session, first_target, :approve_session)

    assert Session.list_tool_trust(session) == %{}
    assert :ok = Session.respond_to_approval(session, second_target, :approve)
    await_done(session)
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
      start_session(context,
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
    await_done(session, "allowed_write")

    assert File.read!(Path.join(context.project, "allowed.txt")) == "allowed\n"
    assert saved_tool_result(context, session).metadata.is_error == false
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
      start_session(context,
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
      await_done(session)
      assert File.read!(target(context)) == "written\n"
    else
      assert_receive {:agent_event, ^session,
                      {:tool_ended, %Event.ToolEnd{tool_call_id: "prefix-call", outcome: :denied}}}

      await_idle(session)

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
      start_session(context,
        provider_opts: [config: config],
        tool_calls: [
          {"prefix_write", %{"path" => "effect.txt"}, "prefix-call"},
          {"allowed_write", %{"path" => "allowed.txt"}, "allowed-call"}
        ]
      )

    assert :ok = Session.send_prompt(session, "write")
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

    assert {:ok, saved} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    target =
      Target.new(
        Session.session_id(session),
        saved.continuation.tool_checkpoint.request_id,
        "prefix-call"
      )

    assert Session.editor_snapshot(session).pending_approval == nil

    assert {:tool_call, %{status: :error, terminal_reason: :approval_timeout, duration_ms: nil}} =
             Enum.find(Session.messages(session), &match?({:tool_call, _}, &1))

    assert {:error, :approval_not_found} =
             Session.respond_to_approval(session, target, :approve_session)

    assert Session.list_tool_trust(session) == %{}

    refute File.exists?(target(context))
    refute File.exists?(Path.join(context.project, "allowed.txt"))
    send(worker, :settle)
    await_done(session, "allowed_write")
    assert File.read!(Path.join(context.project, "allowed.txt")) == "allowed\n"
    assert saved_tool_result(context, session).metadata.is_error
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
    assert saved_tool_result(context, session).metadata.is_error
    assert saved_tool_result(context, session).metadata.tool_outcome == :error
    assert saved_tool_result(context, session).metadata.tool_outcome_reason == :approval_timeout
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

    assert {:ok, %{messages: messages}} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    assert {:tool_call,
            %{status: :cancelled, terminal_reason: :before_execution, duration_ms: nil}} =
             Enum.find(messages, &match?({:tool_call, _}, &1))

    result = saved_tool_result(context, session)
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

    refute_receive {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{name: "blocked_write"}}},
                   100

    refute_received {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{name: "later_write"}}}

    assert File.read!(target(context)) == "written\n"
    refute File.exists?(Path.join(context.project, "blocked.txt"))
    refute File.exists?(Path.join(context.project, "later.txt"))
  end

  test "an unanswered approval ends as an approval timeout, not a tool timeout", context do
    install_write_tool(context)
    assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :all)

    session =
      start_session(context,
        provider_opts: [
          config: approval_config(context, approval_timeout_ms: 300, tool_call_timeout_ms: 50)
        ]
      )

    assert :ok = Session.send_prompt(session, "write")
    assert_receive {:agent_event, ^session, {:approval_pending, %Public{}}}

    assert_receive {:agent_event, ^session,
                    {:tool_ended,
                     %Event.ToolEnd{
                       name: "prefix_write",
                       outcome: :error,
                       reason: :approval_timeout
                     }}}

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
      start_session(context,
        tool_calls: [{"gated_read", %{}, "read-call"}],
        provider_opts: [config: approval_config(context, tool_approval: :none)]
      )

    assert :ok = Session.send_prompt(session, "read")

    assert_receive {:agent_event, ^session, {:approval_pending, %Public{target: approval_target}}}

    refute_received :gated_read_ran
    assert :ok = Session.respond_to_approval(session, approval_target, :approve)
    await_done(session, "gated_read")
    assert_received :gated_read_ran
    assert saved_tool_result(context, session, "read-call").metadata.is_error == false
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
    await_done(session, "allowed_write")
    assert File.read!(Path.join(context.project, "allowed.txt")) == "allowed\n"
    assert saved_tool_result(context, session).metadata.is_error == true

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

    session = start_session(context, provider_opts: [tools: [tool]])
    assert :ok = Session.send_prompt(session, "write")
    await_done(session)
    assert_receive {:normalized_arguments, %{path: "effect.txt", label: "normalized"}}
    assert File.read!(target(context)) == "normalized"
    assert saved_tool_result(context, session).metadata.is_error == false
  end

  test "stop reports earlier committed workspace edits and never writes the waiting file or later files",
       context do
    paths = Enum.map(["z-first.txt", "b-wait.txt", "a-last.txt"], &Path.join(context.project, &1))
    [first, waiting, last] = paths
    Enum.each(paths, &File.write!(&1, "old\n"))

    buffers =
      for path <- paths, into: %{} do
        {path,
         start_supervised!(Supervisor.child_spec({BufferProcess, file_path: path}, id: path))}
      end

    buffer = Map.fetch!(buffers, waiting)
    assert {:ok, 0} = Minga.Buffer.set_option(buffer, :auto_save_delay_ms, 0)
    :ok = Minga.Buffer.replace_content(buffer, "old\nhuman edit\n", :user)

    documents =
      Enum.map(paths, fn path ->
        %Minga.LSP.WorkspaceEdit.Document{
          path: path,
          uri: "file://#{path}",
          version: nil,
          edits: [
            %{
              "range" => %{
                "start" => %{"line" => 0, "character" => 0},
                "end" => %{"line" => 0, "character" => 3}
              },
              "newText" => "new"
            }
          ]
        }
      end)

    observed =
      Map.new(documents, fn %{path: path, uri: uri} ->
        buffer = Map.fetch!(buffers, path)
        {uri, Minga.LSP.Client.OpenDocument.open(uri, buffer, Minga.Buffer.text_snapshot(buffer))}
      end)

    spec =
      Spec.new!(
        source: :config,
        name: "fixture_rename",
        description: "Apply one ordered workspace edit",
        parameter_schema: %{},
        approval_level: :auto,
        capabilities: [:lsp_mutate],
        context_requirements: [:tool_context],
        build: fn tool_context ->
          fn _args ->
            {:ok, result} =
              MingaAgent.Tools.WorkspaceEditApplier.apply(
                documents,
                observed,
                :utf16,
                tool_context
              )

            {:ok, Enum.join(MingaAgent.Tools.WorkspaceEditApplier.file_report(result), "\n")}
          end
        end
      )

    session =
      start_session(context,
        tool_calls: [{"fixture_rename", %{}, "rename"}],
        provider_opts: [tools: [spec]]
      )

    assert :ok = Session.send_prompt(session, "Rename all three files")

    assert_receive {:agent_event, ^session, {:tool_waiting_for_save, "rename", "b-wait.txt"}}

    assert File.read!(first) == "new\n"
    assert File.read!(waiting) == "old\n"
    assert File.read!(last) == "old\n"

    assert %{stop_target: target} = Session.editor_snapshot(session)
    assert :ok = Session.stop_turn(session, target)
    assert :ok = Minga.Buffer.save(buffer)

    assert {:tool_call, %{status: :cancelled, result: report}} =
             Enum.find(Session.messages(session), &match?({:tool_call, %{id: "rename"}}, &1))

    assert report =~ "Written: z-first.txt\n  Not written: b-wait.txt, a-last.txt"

    assert saved_tool_result(context, session, "rename").metadata.minga_effect_status ==
             :partially_executed

    assert File.read!(first) == "new\n"
    assert File.read!(waiting) == "old\nhuman edit\n"
    assert File.read!(last) == "old\n"
  end

  test "Stop waits for the admitted ordinary write, then persists its actual receipt", context do
    file = target(context)
    File.write!(file, "before\n")
    owner = self()

    start_supervised!(
      {BufferProcess,
       file_path: file,
       persistence_file_system: Minga.Buffer.ControllableFileSystem,
       persistence_file_system_options: [controller: owner]}
    )

    revision = Minga.Buffer.FileMutation.revision("before\n", nil, {:project_view, file})

    args = %{
      "path" => "effect.txt",
      "mode" => "replace",
      "content" => "after\n",
      "expected_revision" => revision
    }

    session = start_session(context, tool_calls: [{"write_file", args, "file-in-flight"}])
    assert :ok = Session.send_prompt(session, "Write the file")
    assert_receive {:local_save_before_commit, committer, _temporary, _destination}
    assert File.read!(file) == "before\n"

    trace = {MingaAgent.Session.LiveEffects, :settle_claimed, 1}
    :erlang.trace(session, true, [:call])
    :erlang.trace_pattern(trace, true, [])

    try do
      assert %{stop_target: target} = Session.editor_snapshot(session)
      stop = Session.request_stop_turn(session, target)

      assert_receive {:trace, ^session, :call,
                      {MingaAgent.Session.LiveEffects, :settle_claimed, [_]}}

      assert :timeout = :gen_server.wait_response(stop, 0)
      send(committer, :continue_local_save_commit)
      assert {:reply, :ok} = :gen_server.wait_response(stop, wait_timeout())
      assert File.read!(file) == "after\n"
      result = saved_tool_result(context, session, "file-in-flight")
      assert result.metadata.minga_effect_status == :partially_executed
      assert Enum.map_join(result.content, "", & &1.text) =~ "Written: effect.txt"
    after
      :erlang.trace_pattern(trace, false, [])
      send(committer, :continue_local_save_commit)
    end
  end

  test "reject refuses while a killed Session's write still owns another file's commit",
       context do
    file = target(context)
    File.write!(file, "before\n")

    writer =
      start_supervised!(
        {BufferProcess,
         file_path: file,
         persistence_file_system: ControllableFileSystem,
         persistence_file_system_options: [controller: self()]},
        id: :committing_file
      )

    args = %{
      "path" => "effect.txt",
      "mode" => "replace",
      "content" => "after\n",
      "expected_revision" => FileMutation.revision("before\n", nil, {:project_view, file})
    }

    opts = native_session_options(context, tool_calls: [{"write_file", args, "orphaned-write"}])
    session = start_supervised!({Session, opts}, restart: :temporary)
    task_id = Session.session_id(session)

    origin = Path.join(context.project, "offered.txt")
    File.write!(origin, "original\n")
    buffer = start_supervised!({BufferProcess, file_path: origin}, id: :offered_file)
    identity = {:buffer, origin}
    revision = FileMutation.revision("original\n", BufferProcess.version(buffer), identity)

    assert {:ok, _receipt} =
             BufferProcess.conditional_mutate(
               buffer,
               revision,
               {:replace, "agent edit\n"},
               identity,
               EditSource.minga(task_id, "earlier-write")
             )

    effects = start_supervised!({Task.Supervisor, []})
    scheduler = start_supervised!({EffectScheduler, task_supervisor: effects})
    :ok = EffectScheduler.attach(scheduler, self())
    prompt = open_task_reject(%{command_state(buffer) | effect_scheduler: scheduler})

    assert :ok = Session.send_prompt(session, "Write the other file")
    assert_receive {:local_save_before_commit, committer, _temporary, ^file}

    refused =
      try do
        monitor = Process.monitor(session)
        Process.exit(session, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^session, :killed}
        refused = confirm_task_reject(prompt)
        assert NoticeWorkflow.message(refused) =~ "Nothing rejected: couldn't confirm"
        assert File.read!(origin) == "agent edit\n"
        assert File.read!(file) == "before\n"
        refused
      after
        send(committer, :continue_local_save_commit)
      end

    assert BufferProcess.content(writer) == "after\n"
    assert File.read!(file) == "after\n"
    rejected = refused |> open_task_reject() |> confirm_task_reject()
    assert NoticeWorkflow.message(rejected) == "Rejected 1 change"
    assert File.read!(origin) == "original\n"
  end

  defp open_task_reject(state) do
    scheduler = state.effect_scheduler
    state = Editing.execute(state, :undo_agent_session)

    assert_receive {:effect_result, ^scheduler,
                    %EffectOutcome{request: %{handler: RejectWorkflow}, value: {:completed, _}} =
                      outcome}

    assert :ok = EffectScheduler.claim(scheduler, outcome)
    {prompt, applied} = RejectWorkflow.apply(state, outcome)
    :ok = EffectScheduler.finalize(scheduler, applied)
    prompt
  end

  defp confirm_task_reject(state) do
    %{shell_runtime: %{state: %{modal: {:prompt, %{prompt_ui: ui}}}}} = state
    state |> PromptUI.activate(ui.generation, "Yes") |> settle_effects(TaskRejectWrite)
  end

  test "a lost write owner is unconfirmed, not reported as unwritten", context do
    file = target(context)
    File.write!(file, "before\n")

    buffer =
      start_supervised!(
        {BufferProcess,
         file_path: file,
         persistence_file_system: Minga.Buffer.ControllableFileSystem,
         persistence_file_system_options: [controller: self()]}
      )

    args = %{
      "path" => "effect.txt",
      "mode" => "replace",
      "content" => "after\n",
      "expected_revision" =>
        Minga.Buffer.FileMutation.revision("before\n", nil, {:project_view, file})
    }

    session = start_session(context, tool_calls: [{"write_file", args, "lost-owner"}])
    assert :ok = Session.send_prompt(session, "Write the file")
    assert_receive {:local_save_before_commit, committer, _, _}
    commit_monitor = Process.monitor(committer)
    assert %{stop_target: target} = Session.editor_snapshot(session)
    trace = {MingaAgent.Session.LiveEffects, :settle_claimed, 1}
    :erlang.trace(session, true, [:call])
    :erlang.trace_pattern(trace, true, [])

    try do
      stop = Session.request_stop_turn(session, target)

      assert_receive {:trace, ^session, :call,
                      {MingaAgent.Session.LiveEffects, :settle_claimed, [_]}}

      Process.exit(buffer, :kill)
      assert {:reply, :ok} = :gen_server.wait_response(stop, wait_timeout())

      result = saved_tool_result(context, session, "lost-owner")
      assert result.metadata.minga_effect_status == :indeterminate
      report = Enum.map_join(result.content, "", & &1.text)
      assert report =~ "Written: none\n  Not written: none\n  Unconfirmed files: effect.txt"
    after
      :erlang.trace_pattern(trace, false, [])
      Process.exit(buffer, :kill)
      send(committer, :continue_local_save_commit)
      assert_receive {:DOWN, ^commit_monitor, :process, ^committer, :normal}
    end
  end

  test "Stop reports a lost commit receipt as unconfirmed even when the file was written",
       context do
    file = target(context)
    File.write!(file, "before\n")

    buffer =
      start_supervised!(
        {BufferProcess,
         file_path: file,
         persistence_file_system: Minga.Buffer.ControllableFileSystem,
         persistence_file_system_options: [controller: self(), fail_at: :commit_receipt]}
      )

    args = %{
      "path" => "effect.txt",
      "mode" => "replace",
      "content" => "after\n",
      "expected_revision" =>
        Minga.Buffer.FileMutation.revision("before\n", nil, {:project_view, file})
    }

    session = start_session(context, tool_calls: [{"write_file", args, "lost-receipt"}])
    assert :ok = Session.send_prompt(session, "Write the file")
    assert_receive {:local_save_before_commit, committer, _, _}
    assert %{stop_target: target} = Session.editor_snapshot(session)
    trace = {MingaAgent.Session.LiveEffects, :settle_claimed, 1}
    :erlang.trace(session, true, [:call])
    :erlang.trace_pattern(trace, true, [])

    try do
      stop = Session.request_stop_turn(session, target)

      assert_receive {:trace, ^session, :call,
                      {MingaAgent.Session.LiveEffects, :settle_claimed, [_]}}

      send(committer, :continue_local_save_commit)
      assert {:reply, :ok} = :gen_server.wait_response(stop, wait_timeout())
      assert File.read!(file) == "after\n"
      assert Process.alive?(buffer)

      result = saved_tool_result(context, session, "lost-receipt")
      assert result.metadata.minga_effect_status == :indeterminate
      report = Enum.map_join(result.content, "", & &1.text)
      assert report =~ "Written: none\n  Not written: none\n  Unconfirmed files: effect.txt"
    after
      :erlang.trace_pattern(trace, false, [])
      send(committer, :continue_local_save_commit)
    end
  end

  test "a tool awaiting a vanished write owner saves an indeterminate result", context do
    file = target(context)
    File.write!(file, "before\n")

    buffer =
      start_supervised!(
        {BufferProcess,
         file_path: file,
         persistence_file_system: Minga.Buffer.ControllableFileSystem,
         persistence_file_system_options: [controller: self()]}
      )

    args = %{
      "path" => "effect.txt",
      "mode" => "replace",
      "content" => "after\n",
      "expected_revision" =>
        Minga.Buffer.FileMutation.revision("before\n", nil, {:project_view, file})
    }

    session = start_session(context, tool_calls: [{"write_file", args, "vanished-owner"}])
    assert :ok = Session.send_prompt(session, "Write the file")
    assert_receive {:local_save_before_commit, committer, _, _}
    commit_monitor = Process.monitor(committer)

    try do
      Process.exit(buffer, :kill)
      await_idle(session)

      result = saved_tool_result(context, session, "vanished-owner")
      assert result.metadata.minga_effect_status == :indeterminate
      report = Enum.map_join(result.content, "", & &1.text)
      assert report =~ "Could not confirm whether the write"
      assert report =~ "Written: none\n  Not written: none\n  Unconfirmed files: effect.txt"
    after
      send(committer, :continue_local_save_commit)
      assert_receive {:DOWN, ^commit_monitor, :process, ^committer, :normal}
    end
  end

  test "a tool worker exiting after its write cannot erase the owner's receipt", context do
    file = target(context)
    File.write!(file, "original\n")
    owner = self()
    expected = Minga.Buffer.FileMutation.revision("original\n", nil, {:project_view, file})

    spec =
      Spec.new!(
        source: :config,
        name: "fixture_write_then_exit",
        description: "Write before the tool worker exits",
        parameter_schema: %{},
        approval_level: :auto,
        capabilities: [:lsp_mutate],
        context_requirements: [:tool_context],
        build: fn tool_context ->
          fn _ ->
            {:ok, _receipt} =
              MingaAgent.Tool.Context.conditional_mutate(
                tool_context,
                file,
                expected,
                {:replace, "committed\n"}
              )

            send(owner, {:written_before_exit, self()})

            receive do
              :exit_after_write -> exit(:fixture_worker_failed)
            end
          end
        end
      )

    session =
      start_session(context,
        tool_calls: [{"fixture_write_then_exit", %{}, "exiting"}],
        provider_opts: [tools: [spec]]
      )

    assert :ok = Session.send_prompt(session, "Write this file")
    assert_receive {:written_before_exit, worker}
    assert File.read!(file) == "committed\n"
    Process.exit(worker, :kill)
    assert_receive {:agent_event, ^session, {:error, _message}}

    _snapshot = Session.editor_snapshot(session)

    result = saved_tool_result(context, session, "exiting")
    assert result.metadata.minga_effect_status == :partially_executed
    assert Enum.map_join(result.content, "", & &1.text) =~ "Written: effect.txt"
  end

  test "a live write and its recorded file change survive a Session and its provider exiting",
       context do
    path = Path.join(context.project, "buffer.txt")
    draft = Enum.map_join(1..40, &"draft #{&1}\n")
    File.write!(path, "original\n")
    {:ok, path} = Minga.Project.Root.canonical_path(path)
    {:ok, buffer} = start_supervised({BufferProcess, content: "original\n", file_path: path})
    {:ok, view} = ProjectView.direct(context.project)
    owner = self()
    writer = file_writer_client("buffer.txt")

    client = fn model, messages, options ->
      case Enum.reverse(messages) do
        [%{role: :tool, name: "write_file"} | _] ->
          send(owner, :file_written_round_waiting)
          receive do: (:continue -> :ok)

        _ ->
          :ok
      end

      writer.(model, messages, options)
    end

    debug = fn
      acc,
      {:in,
       {:"$gen_call", _, {:complete_tool_effect, _, _, _, _, %{path: ^path}, _counts} = call}},
      _ ->
        send(owner, {:mutation_completion, call})
        acc

      acc, {:in, {:agent_provider_event, _, %Event.ToolFileChanged{path: ^path}}}, _ ->
        send(owner, {:file_preview_waiting, self()})

        receive do
          :release_file_preview -> acc
        after
          wait_timeout() -> exit(:file_preview_not_released)
        end

      acc, _, _ ->
        acc
    end

    session =
      start_session(context,
        provider_opts: [project_view: view, llm_client: client]
      )

    assert :ok = :sys.install(session, {debug, nil})
    record_id = Session.session_id(session)

    assert :ok = Session.send_prompt(session, draft)
    assert_receive {:file_preview_waiting, ^session}

    # The file change notification is held before sampling, not before saving the outcome.
    saved =
      try do
        assert {:ok, saved} =
                 SessionStore.load(record_id, context.store_dir,
                   artifact_runtime: context.runtime
                 )

        assert {:tool_call, %ToolCall{status: :complete, diff_counts: {40, 1}, preview: nil}} =
                 Enum.find(saved.messages, &match?({:tool_call, %{name: "write_file"}}, &1))

        saved
      after
        send(session, :release_file_preview)
      end

    assert_receive {:agent_event, ^session,
                    {:tool_ended, %Event.ToolEnd{name: "write_file", is_error: false}}}

    assert_receive :file_written_round_waiting
    assert_receive {:mutation_completion, completion}
    backup = context.store_dir <> ".replay-backup"
    File.rename!(context.store_dir, backup)

    try do
      File.write!(context.store_dir, "snapshot writes are unavailable")
      assert :ok = Call.call(session, completion)
    after
      File.rm!(context.store_dir)
      File.rename!(backup, context.store_dir)
    end

    {:complete_tool_effect, request, checkpoint, call_id, message, change, counts} = completion
    identity = {request, checkpoint, call_id}
    expected_source = %{identity: identity, path: path}

    assert {:tool_call,
            %ToolCall{
              status: :complete,
              source: ^expected_source,
              diff_counts: {40, 1},
              preview: %{lines: lines}
            }} =
             Enum.find(
               Session.messages(session),
               &match?({:tool_call, %{name: "write_file"}}, &1)
             )

    assert Enum.any?(lines, &String.contains?(&1, "more changed lines are not shown"))

    conflicting = %{change | path: path <> ".other"}

    assert {:error, {:tool_outcome_persistence_failed, :file_change_identity_conflict}} =
             Call.call(
               session,
               {:complete_tool_effect, request, checkpoint, call_id, message, conflicting, counts}
             )

    assert {:ok, ^draft} = ProjectView.read_file(view, "buffer.txt")
    assert [%{path: ^path, before: before, after: after_content}] = saved.file_changes

    assert :ok = stop_supervised({:session, context.suffix})

    reopened = start_session(%{context | suffix: {context.suffix, :reopened}})
    :ok = Session.subscribe(reopened)
    assert_receive {:agent_event, ^reopened, {:connection_changed, _initial}}
    assert :ok = Session.load_session(reopened, record_id)

    receive do
      {:agent_event, ^reopened, {:connection_changed, %{target: %{session_id: ^record_id}}}} ->
        :ok

      {:agent_event, ^reopened, :messages_changed} ->
        flunk("restored transcript was published before its connection target")
    after
      wait_timeout() -> flunk("restored connection target was not published")
    end

    assert {:tool_call,
            %ToolCall{status: :complete, source: ^expected_source, diff_counts: {40, 1}}} =
             Enum.find(
               Session.messages(reopened),
               &match?({:tool_call, %{name: "write_file"}}, &1)
             )

    assert {:ok, ^draft} = ProjectView.read_file(view, "buffer.txt")

    %{connection: %{target: target}} = Session.editor_snapshot(reopened)
    assert {:ok, %{^path => 1}} = Session.changed_file_counts(target)
    assert {:ok, {"original\n", ^draft}} = Session.read_cumulative_file_change(target, path)

    assert {:error, :no_file_change} =
             Session.read_cumulative_file_change(target, path <> ".other")

    assert :ok = Session.load_session(reopened, record_id)
    assert {:error, :stale_target} = Session.read_cumulative_file_change(target, path)
    assert {:error, :stale_target} = Session.changed_file_counts(target)
    assert {:ok, artifacts} = Session.artifact_store(reopened)

    for {reference, expected} <- [{before, "original\n"}, {after_content, draft}] do
      assert {:ok, range} =
               MingaAgent.Tool.Output.Range.new(
                 :full,
                 :bytes,
                 0,
                 byte_size(expected),
                 byte_size(expected)
               )

      assert {:ok, %{bytes: ^expected}} =
               MingaAgent.ArtifactStore.fetch(artifacts, reference, range)
    end

    assert {:ok, ^draft} = ProjectView.read_file(view, "buffer.txt")
    assert File.read!(path) == draft
    assert Minga.Buffer.content(buffer) == draft
  end

  test "a high-churn replacement saves a completed file change without guessed line counts",
       context do
    path = Path.join(context.project, "rewrite.txt")
    before = Enum.map_join(1..160, &"old-#{&1}\n")
    replacement = Enum.map_join(1..160, &"new-#{&1}\n")
    File.write!(path, before)
    {:ok, view} = ProjectView.direct(context.project)

    session =
      start_session(context,
        provider_opts: [project_view: view, llm_client: file_writer_client("rewrite.txt")]
      )

    assert :ok = Session.send_prompt(session, replacement)
    await_done(session, "write_file")
    assert File.read!(path) == replacement

    assert {:ok, %{messages: messages, file_changes: [%{path: ^path, identity: identity}]}} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    assert {:tool_call,
            %ToolCall{
              status: :complete,
              source: %{identity: ^identity, path: ^path},
              diff_counts: nil
            }} = Enum.find(messages, &match?({:tool_call, %{name: "write_file"}}, &1))

    assert {:tool_call, %ToolCall{preview: %{kind: :target, lines: lines}}} =
             Enum.find(
               Session.messages(session),
               &match?({:tool_call, %{name: "write_file"}}, &1)
             )

    assert "Change is too large to preview." in lines
  end

  test "a no-op native write saves known zero counts without recording a file change", context do
    path = Path.join(context.project, "no-op.txt")
    File.write!(path, "same content\n")
    assert {:ok, view} = ProjectView.direct(context.project)

    session =
      start_session(context,
        provider_opts: [project_view: view, llm_client: file_writer_client("no-op.txt")]
      )

    assert :ok = Session.send_prompt(session, "same content\n")
    await_done(session, "write_file")

    assert {:ok, %{messages: messages, file_changes: []}} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    assert {:tool_call, %ToolCall{status: :complete, diff_counts: {0, 0}, source: nil}} =
             Enum.find(messages, &match?({:tool_call, %{name: "write_file"}}, &1))
  end

  test "a nonzero test job saves a failed tool step and its exact failure count", context do
    session =
      start_session(context,
        tool_calls: [{"shell", %{"command" => "mix test test/retry_test.exs"}, "failed-tests"}],
        provider_opts: [process_backend: ShellResultBackend],
        hold_transport: 2
      )

    assert :ok = Session.send_prompt(session, "Run the test")

    assert_receive {:agent_event, ^session,
                    {:tool_ended, %Event.ToolEnd{name: "shell", outcome: :error}}}

    assert_receive {:transport_held, 2, worker}

    assert {:ok, %{messages: messages}} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    assert {:tool_call, %ToolCall{status: :error, failure_summary: "1 failure"} = failed} =
             Enum.find(messages, &match?({:tool_call, %{id: "failed-tests"}}, &1))

    assert ToolCall.reconcile(failed, :error, nil, failed.result, failed.output).failure_summary ==
             "1 failure"

    send(worker, :release_transport)
    await_idle(session)
  end

  test "Talk saves the observed exit and capture loss independently", context do
    commands = [
      {"byte-cutoff", "exit 0", {:completed, 0}, :complete,
       {:capture_byte_limit, "byte limit reached"}, "retained command output"},
      {"partial", "printf partial; exit 0", {:completed, 0}, :complete,
       {:session_disk_quota, "session disk quota"}, "retained command output"},
      {"no-reference", "printf preview; exit 0", {:completed, 0}, :complete,
       {:disk_full, "disk full"}, "command preview"},
      {"nonzero", "printf preview; exit 7", {:failed, 7}, :error, {:disk_full, "disk full"},
       "command preview"},
      {"unobserved", "printf unobserved", {:failed, nil}, :error, {:disk_full, nil},
       "interrupted command output"}
    ]

    tool_calls =
      for {id, command, _verdict, _outcome, _capture, _text} <- commands do
        {"shell", %{"command" => command}, id}
      end

    session =
      start_session(context,
        tool_calls: tool_calls,
        provider_opts: [process_backend: ShellResultBackend],
        hold_transport: 2
      )

    assert :ok = Session.send_prompt(session, "Run these commands")

    results =
      for {id, _command, {verdict, code}, outcome, {reason, notice}, text} <- commands do
        is_error = outcome == :error

        assert_receive {:agent_event, ^session,
                        {:tool_ended,
                         %Event.ToolEnd{
                           tool_call_id: ^id,
                           outcome: ^outcome,
                           is_error: ^is_error,
                           result: result,
                           output: %Output{
                             capture: {:incomplete, ^reason},
                             job_verdict: {^verdict, ^code}
                           }
                         }}}

        assert result =~ text

        if is_integer(code) do
          assert result =~ "exited with status #{code}"
          assert result =~ "Output capture is incomplete: #{notice}."
        end

        {id, outcome, is_error, reason, result}
      end

    assert_receive {:transport_held, 2, worker}

    assert {:ok, %{messages: messages}} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    for {id, outcome, is_error, reason, result} <- results do
      assert {:tool_call,
              %ToolCall{
                status: ^outcome,
                is_error: ^is_error,
                result: ^result,
                output: %Output{capture: {:incomplete, ^reason}}
              }} = Enum.find(messages, &match?({:tool_call, %{id: ^id}}, &1))
    end

    send(worker, :release_transport)
    await_idle(session)
  end

  test "reused native call IDs retain their own committed source and transcript revision",
       context do
    first = Path.join(context.project, "first.txt")
    second = Path.join(context.project, "second.txt")
    File.write!(first, "original\n")
    File.write!(second, "original\n")
    {:ok, first} = Minga.Project.Root.canonical_path(first)
    {:ok, second} = Minga.Project.Root.canonical_path(second)
    {:ok, view} = ProjectView.direct(context.project)

    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{"write_file" => :ask})

    client = fn model, messages, options ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
        reversed = Enum.reverse(messages)
        user = Enum.find(reversed, &(&1.role == :user))
        prompt = Enum.map_join(user.content, "", & &1.text)
        path = if prompt == "first\n", do: "first.txt", else: "second.txt"
        stream_response(model, file_writer_chunks(path, reversed, "reused"))
      end
    end

    session = start_session(context, provider_opts: [project_view: view, llm_client: client])

    sources =
      for {prompt, path} <- [{"first\n", first}, {"second\n", second}] do
        assert :ok = Session.send_prompt(session, prompt)

        assert_receive {:agent_event, ^session,
                        {:tool_started,
                         %Event.ToolStart{
                           name: "write_file",
                           tool_call_id: "reused",
                           invocation_key: {request, checkpoint, "reused"} = key
                         }}}

        assert is_binary(request) and is_binary(checkpoint)

        assert_receive {:agent_event, ^session, {:approval_pending, %Public{target: approval}}}

        assert {:snapshot, snapshot} = Session.transcript_since(session, :snapshot)

        entry =
          Enum.find(snapshot.entries, fn
            %{message: {:tool_call, %ToolCall{invocation_key: ^key}}} -> true
            _ -> false
          end)

        assert %{id: entry_id, message: {:tool_call, %ToolCall{status: :running, source: nil}}} =
                 entry

        assert :ok = Session.respond_to_approval(session, approval, :approve)

        assert_receive {:agent_event, ^session,
                        {:tool_ended,
                         %Event.ToolEnd{
                           name: "write_file",
                           outcome: :complete,
                           result: result,
                           output: output
                         }}}

        await_idle(session)
        source = %{identity: key, path: path}

        assert {:changes, changes} = Session.transcript_since(session, snapshot.cursor)

        assert %{
                 message:
                   {:tool_call, %ToolCall{source: ^source, result: ^result, output: ^output}}
               } =
                 Enum.find(changes.entries, &(&1.id == entry_id))

        assert File.read!(path) == prompt
        source
      end

    [first_source, second_source] = sources
    refute first_source.identity == second_source.identity

    assert {:ok, saved} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    saved_sources =
      for {:tool_call, %ToolCall{name: "write_file", source: source}} <- saved.messages,
          do: source

    assert saved_sources == sources

    assert MapSet.new(Enum.map(saved.file_changes, &{&1.identity, &1.path})) ==
             MapSet.new(Enum.map(sources, &{&1.identity, &1.path}))
  end

  defp file_writer_client(path) do
    fn model, messages, options ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options),
           do: stream_response(model, file_writer_chunks(path, Enum.reverse(messages), nil))
    end
  end

  defp file_writer_chunks(path, [%{role: :user} | _], _write_id) do
    [
      StreamChunk.tool_call("read_file", %{"path" => path}, %{
        id: "read-" <> Integer.to_string(System.unique_integer([:positive]))
      }),
      StreamChunk.meta(%{finish_reason: :tool_use})
    ]
  end

  defp file_writer_chunks(
         path,
         [%{role: :tool, name: "read_file", content: parts} | _] = messages,
         write_id
       ) do
    result = Enum.map_join(parts, "", & &1.text)

    case Regex.run(~r/\[expected_revision: ([0-9a-f]{64})\]\z/, result) do
      [_, revision] ->
        user = Enum.find(messages, &(&1.role == :user))
        content = Enum.map_join(user.content, "", & &1.text)

        [
          StreamChunk.tool_call(
            "write_file",
            %{
              "path" => path,
              "mode" => "replace",
              "content" => content,
              "expected_revision" => revision
            },
            %{id: write_id || "write-" <> Integer.to_string(System.unique_integer([:positive]))}
          ),
          StreamChunk.meta(%{finish_reason: :tool_use})
        ]

      nil ->
        [StreamChunk.text("read failed; no mutation attempted")]
    end
  end

  defp file_writer_chunks(_path, _messages, _write_id), do: [StreamChunk.text("finished")]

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
