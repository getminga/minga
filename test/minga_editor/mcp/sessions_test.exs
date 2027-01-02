defmodule MingaEditor.MCP.SessionsTest do
  # Uses bounded wait_ms against StandIn + Native turns that can exceed their wait window under heavy parallel CPU load.
  use ExUnit.Case, async: false

  import MingaAgent.ArtifactRuntimeCase, only: [start_artifact_runtime: 1]

  alias Minga.Command
  alias Minga.Command.Registry, as: CommandRegistry
  alias Minga.Config.Options
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias Minga.Test.ScriptedProvider
  alias MingaAgent.Event
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ProviderPacks.StandIn
  alias MingaAgent.Session
  alias MingaAgent.SessionManager
  alias MingaAgent.Tool.Output
  alias MingaAgent.TurnUsage
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.Test.NativeProviderFixture
  alias MingaAgent.Test.TurnRecoveryProvider
  alias MingaEditor.Agent.MCPSessions
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.Control.Sessions, as: ControlSessions
  alias MingaEditor.GenerationSupervisor
  alias MingaEditor.MCP.Server
  alias MingaEditor.MCP.Tools
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.State.Conversations

  @max_frame 131_072

  setup_all do
    assert [_ | _] = LLMDB.models()
    :ok
  end

  setup do
    base =
      Path.join(
        System.tmp_dir!(),
        "minga-mcp-sessions-#{System.unique_integer([:positive])}"
      )

    workspace = Path.join(base, "workspace")
    runtime_dir = Path.join(base, "runtime")
    File.mkdir_p!(workspace)
    File.write!(Path.join(workspace, "mix.exs"), "")

    File.write!(
      Path.join(workspace, "hello.ex"),
      "defmodule Hello do\n  def world, do: :ok\nend\n"
    )

    File.write!(Path.join(workspace, "notes.md"), "TODO: fill in the title\n")

    on_exit(fn -> File.rm_rf!(base) end)

    events_registry = :"mcp_sess_events_#{System.unique_integer([:positive])}"

    start_supervised!(
      Supervisor.child_spec(
        {Registry, keys: :duplicate, name: events_registry},
        id: :mcp_sess_events_reg
      )
    )

    options =
      start_supervised!(
        Supervisor.child_spec(
          {Options, name: :"mcp_sess_opts_#{System.unique_integer([:positive])}"},
          id: :mcp_sess_options
        )
      )

    children_sup =
      start_supervised!(
        Supervisor.child_spec(
          {DynamicSupervisor, strategy: :one_for_one},
          id: :mcp_sess_children_sup
        )
      )

    session_manager =
      start_supervised!(
        Supervisor.child_spec(
          {SessionManager,
           name: nil,
           session_supervisor: children_sup,
           artifact_runtime: start_artifact_runtime(Path.join(base, "artifacts"))},
          id: :mcp_sess_manager
        )
      )

    %{
      base: base,
      workspace: workspace,
      runtime_dir: runtime_dir,
      events_registry: events_registry,
      options: options,
      session_manager: session_manager
    }
  end

  defp cancel_fixture(phase, reason) do
    session_id = "blocked-session"
    turn = "blocked-turn"
    request_id = "blocked-request"
    call = if phase == :starting, do: :abort, else: {:stop_turn, {session_id, request_id}}

    session =
      start_supervised!(
        {Task,
         fn ->
           receive do
             {:"$gen_call", from, ^call} -> GenServer.reply(from, {:error, reason})
           end
         end}
      )

    state = TestHelpers.base_state(buffer: nil)
    waiter = %{ref: make_ref(), session_id: session_id, pid: self(), monitor: make_ref()}

    starting =
      MCPSessions.register_starting(
        state.agent_connection.mcp_sessions,
        session_id,
        [now_ms: 0],
        waiter
      )

    {bound, ^waiter, entry} =
      MCPSessions.bind_session(starting, session_id, session, Process.monitor(session), nil, nil)

    {mcp, _turn} = MCPSessions.start_turn(bound, entry, turn, "run tool", uuid(1), 0)

    mcp =
      if phase == :working, do: MCPSessions.accept_turn(mcp, session, turn, request_id), else: mcp

    {MingaEditor.State.put_mcp_sessions(state, mcp), session_id, turn}
  end

  defp start_mcp_generation!(ctx, opts) do
    mode = Keyword.get(opts, :mode, :sessions)
    backend = Keyword.get(opts, :backend, :headless)
    provider_module = Keyword.get(opts, :agent_provider_module)
    provider_opts = Keyword.get(opts, :agent_provider_opts, [])
    command_registry = Keyword.get(opts, :command_registry)

    editor_opts =
      [
        name: {:global, {__MODULE__, make_ref(), :editor}},
        backend: backend,
        redirect_console: false,
        rendering: :disabled,
        port_manager: nil,
        events_registry: ctx.events_registry,
        options_server: ctx.options,
        suppress_tool_prompts: true,
        project_root: ctx.workspace,
        agent_session_manager: ctx.session_manager
      ]
      |> maybe_put(:command_registry, command_registry)
      |> maybe_put(:agent_provider_module, provider_module)
      |> maybe_put(:agent_provider_opts, if(provider_opts != [], do: provider_opts))

    sup_opts = [
      name: nil,
      task_supervisor_name: {:global, {__MODULE__, make_ref(), :tasks}},
      scheduler_name: {:global, {__MODULE__, make_ref(), :scheduler}},
      options_server: ctx.options,
      mcp_server: [mode: mode, runtime_dir: ctx.runtime_dir],
      editor: {MingaEditor, editor_opts}
    ]

    generation =
      start_supervised!(
        Supervisor.child_spec({GenerationSupervisor, sup_opts},
          id: {:mcp_sess_gen, make_ref()},
          restart: :temporary
        )
      )

    {:ok, editor} = GenerationSupervisor.editor_owner(generation)
    mcp_sup = child_pid!(generation, MingaEditor.MCP.Supervisor)
    mcp_server = child_pid!(mcp_sup, MingaEditor.MCP.Server)
    info = Server.info(mcp_server)
    _ = Call.state(editor)

    %{generation: generation, editor: editor, mcp_server: mcp_server, info: info}
  end

  defp maybe_put(kw, _key, nil), do: kw
  defp maybe_put(kw, key, val), do: Keyword.put(kw, key, val)

  defp child_pid!(sup, id) do
    case List.keyfind(Supervisor.which_children(sup), id, 0) do
      {^id, pid, _type, _mods} when is_pid(pid) -> pid
      other -> flunk("Expected child #{inspect(id)} under #{inspect(sup)}, got #{inspect(other)}")
    end
  end

  defp connect_and_hello(info) do
    {:ok, sock} =
      :gen_tcp.connect(
        {:local, String.to_charlist(info.socket_path)},
        0,
        [:binary, {:packet, 4}, {:packet_size, @max_frame}, {:active, false}],
        wait_timeout()
      )

    send_frame(sock, %{
      "version" => 1,
      "type" => "hello",
      "core_instance_id" => info.identity.core_instance_id,
      "token" => info.identity.token
    })

    {sock, recv_frame(sock)}
  end

  defp send_frame(sock, map), do: :ok = :gen_tcp.send(sock, JSON.encode!(map))

  defp recv_frame(sock) do
    {:ok, bin} = :gen_tcp.recv(sock, 0, wait_timeout())
    JSON.decode!(bin)
  end

  defp call_tool(sock, id, tool, args) do
    send_frame(sock, %{
      "version" => 1,
      "id" => id,
      "type" => "tool_call",
      "tool" => tool,
      "arguments" => args
    })

    recv_frame(sock)
  end

  defp uuid(n) do
    "11111111-2222-4333-8444-" <> String.pad_leading(Integer.to_string(n), 12, "0")
  end

  describe "mode gating and schema validation" do
    test "exposes 7 session tools in :sessions mode and rejects them with capability_disabled in :read_only mode",
         ctx do
      %{info: ro_info} = start_mcp_generation!(ctx, mode: :read_only)
      {ro_sock, %{"ok" => true, "tools" => ro_tools}} = connect_and_hello(ro_info)
      ro_names = Enum.map(ro_tools, & &1["name"])

      assert Enum.sort(ro_names) ==
               ~w(discover_operations get_context get_messages invoke_operation list_diagnostics minga_help open_location read_buffer read_screen run_command)

      refute "start_session" in ro_names

      send_frame(ro_sock, %{"version" => 1, "id" => "lt-ro", "type" => "list_tools"})
      assert %{"ok" => true, "tools" => ^ro_tools} = recv_frame(ro_sock)

      for {tool, args} <- [
            {"start_session", %{}},
            {"send_prompt",
             %{"session_id" => "s1", "prompt" => "hi", "submission_id" => uuid(1)}},
            {"read_turn", %{"turn_handle" => "t1"}},
            {"cancel_turn", %{"session_id" => "s1"}},
            {"clear_session", %{"session_id" => "s1"}},
            {"close_session", %{"session_id" => "s1"}},
            {"list_sessions", %{}}
          ] do
        assert %{"ok" => false, "code" => "capability_disabled"} =
                 call_tool(ro_sock, "ro-#{tool}", tool, args)
      end

      :gen_tcp.close(ro_sock)

      %{info: sess_info} = start_mcp_generation!(ctx, mode: :sessions)
      {sess_sock, %{"ok" => true, "tools" => sess_tools}} = connect_and_hello(sess_info)
      sess_names = Enum.map(sess_tools, & &1["name"])

      expected_session_tools =
        ~w(cancel_turn clear_session close_session list_sessions read_turn send_prompt start_session)

      assert Enum.sort(sess_names) ==
               Enum.sort(
                 ~w(discover_operations get_context get_messages invoke_operation list_diagnostics minga_help open_location read_buffer read_screen run_command) ++
                   expected_session_tools
               )

      for name <- expected_session_tools do
        assert name in sess_names
        schema = Enum.find(sess_tools, &(&1["name"] == name))["inputSchema"]
        assert schema["additionalProperties"] == false
      end

      :gen_tcp.close(sess_sock)
    end

    test "enforces additionalProperties: false, UUID submission_id, wait_ms bounds, and owner enum",
         ctx do
      %{info: info} = start_mcp_generation!(ctx, mode: :sessions)
      {sock, %{"ok" => true}} = connect_and_hello(info)

      assert %{"ok" => false, "code" => "invalid_arguments"} =
               call_tool(sock, "v1", "start_session", %{"extra" => true})

      assert %{"ok" => false, "code" => "invalid_arguments"} =
               call_tool(sock, "v2", "send_prompt", %{
                 "session_id" => "s1",
                 "prompt" => "hi",
                 "submission_id" => "not-a-uuid"
               })

      assert %{"ok" => false, "code" => "invalid_arguments"} =
               call_tool(sock, "v3", "send_prompt", %{
                 "session_id" => "s1",
                 "prompt" => "hi",
                 "submission_id" => uuid(1),
                 "wait_ms" => 30_001
               })

      assert %{"ok" => false, "code" => "invalid_arguments"} =
               call_tool(sock, "v4", "read_turn", %{"turn_handle" => "t1", "wait_ms" => -1})

      assert %{"ok" => false, "code" => "invalid_arguments"} =
               call_tool(sock, "v5", "list_sessions", %{"owner" => "other"})

      :gen_tcp.close(sock)
    end

    test "a :sessions client learns what must be granted and runs one granted extension operation without enabling :mcp_commands or exporting internal session tools",
         ctx do
      reg_name = :"mcp_sess_ext_reg_#{System.unique_integer([:positive])}"
      start_supervised!({CommandRegistry, name: reg_name})

      test_pid = self()

      notebook_cmd = %Command{
        name: :open_notebook,
        description: "Open Notebook",
        execute: fn state ->
          send(test_pid, :notebook_invoked_in_sessions_mode)
          {:ok, state, %{status_note: "notebook_ready"}}
        end,
        agent_help: true
      }

      assert :ok =
               CommandRegistry.register_command(
                 reg_name,
                 {:extension, :notebook},
                 notebook_cmd,
                 :user
               )

      %{editor: editor, info: info} =
        start_mcp_generation!(ctx, mode: :sessions, command_registry: reg_name)

      {sock, %{"ok" => true}} = connect_and_hello(info)

      # :mcp_commands stays off; client discovers extension:notebook:open_notebook
      assert %{"ok" => true, "result" => disc1} =
               call_tool(sock, "d1", "discover_operations", %{"query" => "notebook"})

      assert disc1["authorization"]["mode"] == "sessions"
      assert disc1["authorization"]["commands_enabled"] == false

      [op1] = disc1["operations"]
      assert op1["id"] == "extension:notebook:open_notebook"
      assert op1["availability"]["status"] == "permission_required"
      assert op1["availability"]["available"] == false
      assert is_binary(op1["availability"]["grant_hint"])

      # Internal session tools (find_file, shell, read_file, write_file) are NEVER exported
      assert %{"ok" => true, "result" => all_disc} =
               call_tool(sock, "d-all", "discover_operations", %{"limit" => 25})

      all_names = Enum.map(all_disc["operations"], & &1["name"])

      for internal_tool <- ~w(find_file shell read_file write_file edit_file grep) do
        refute internal_tool in all_names
      end

      # User grants ONLY extension:notebook:open_notebook (never flipping :mcp_commands)
      assert {:ok, _grant} =
               MingaEditor.authorize_mcp_operation(editor, "extension:notebook:open_notebook")

      assert %{"ok" => true, "result" => disc2} =
               call_tool(sock, "d2", "discover_operations", %{"query" => "notebook"})

      [op2] = disc2["operations"]
      assert op2["availability"]["status"] == "available"
      assert op2["availability"]["available"] == true

      # Invoke succeeds with verified receipt
      assert %{"ok" => true, "result" => receipt} =
               call_tool(sock, "inv-nb", "invoke_operation", %{
                 "operation" => "extension:notebook:open_notebook",
                 "offer" => op2["offer"]
               })

      assert receipt["status"] == "applied"
      assert receipt["applied"] == true
      assert receipt["affected"]["status_note"] == "notebook_ready"
      assert_receive :notebook_invoked_in_sessions_mode

      # Unrelated built-in commands STILL require permission (:mcp_commands stayed off!)
      assert %{"ok" => true, "result" => toggle_disc} =
               call_tool(sock, "d-toggle", "discover_operations", %{"query" => "agent_toggle"})

      [toggle_op] = toggle_disc["operations"]
      assert toggle_op["id"] == "command:agent_toggle"
      assert toggle_op["availability"]["status"] == "permission_required"

      assert %{"ok" => true, "result" => toggle_refused} =
               call_tool(sock, "inv-toggle", "invoke_operation", %{
                 "operation" => "command:agent_toggle",
                 "offer" => toggle_op["offer"]
               })

      assert toggle_refused["status"] == "refused"
      assert toggle_refused["reason_code"] == "commands_disabled"

      # Target query for a missing session returns only per-session ops marked unavailable_here
      assert %{"ok" => true, "result" => %{"operations" => missing_sess_ops}} =
               call_tool(sock, "d-sess-miss", "discover_operations", %{
                 "target" => "session:missing"
               })

      missing_ids = Enum.map(missing_sess_ops, & &1["id"]) |> Enum.sort()

      assert missing_ids == [
               "session:cancel_turn",
               "session:clear_session",
               "session:close_session",
               "session:send_prompt"
             ]

      for op <- missing_sess_ops do
        assert op["availability"]["status"] == "unavailable_here"
        assert op["availability"]["reason_code"] == "not_found"
        assert op["target"]["target_id"] == "session:missing"
      end

      # Invalid UUID in session:send_prompt is classified as refused (invalid_arguments), not failed
      assert %{"ok" => true, "result" => %{"operations" => [start_op]}} =
               call_tool(sock, "d-start", "discover_operations", %{
                 "purpose" => "session",
                 "query" => "start_session"
               })

      assert start_op["availability"]["status"] == "available"
      assert start_op["target"]["target_id"] == "sessions"

      :gen_tcp.close(sock)
    end
  end

  describe "warm multi-turn session lifecycle with StandIn + Native provider" do
    test "start_session -> A -> B -> C preserving history/cache -> clear_session -> close_session without focus hijack",
         ctx do
      suffix = System.unique_integer([:positive])
      registry = :"mcp_standin_routes_#{suffix}"
      start_supervised!({InferenceRouteRegistry, name: registry})

      script_path = Path.join(ctx.base, "stand_in.json")

      File.write!(
        script_path,
        JSON.encode!([
          %{"reply" => "Turn A complete.", "done" => "Done A."},
          %{
            "reply" => "Editing notes.",
            "edits" => [
              %{
                "edit" => "notes.md",
                "old" => "TODO: fill in the title",
                "new" => "# Stand-in title"
              }
            ],
            "done" => "Turn B edited notes."
          },
          %{"reply" => "Turn C saw prior turns.", "done" => "Done C."},
          %{"reply" => "Fresh after clear.", "done" => "Cleared turn."}
        ])
      )

      env = %{
        "MINGA_DRIVER_SOCKET" => Path.join(ctx.base, "driver.sock"),
        "MINGA_DRIVE_AGENT_SCRIPT" => script_path
      }

      start_supervised!({StandIn, env: env, enabled?: true, registry: registry})
      Options.set(ctx.options, :agent_model, StandIn.model_reference())
      Options.set(ctx.options, :agent_tool_approval, :none)

      %{editor: editor, info: info} =
        start_mcp_generation!(ctx,
          mode: :sessions,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            mcp_enabled?: false,
            model_resolver_opts: [inference_routes: registry, models: [], providers: []],
            credential_opts: [credentials_reader: fn _path -> {:ok, %{}} end, env: %{}]
          ]
        )

      {sock, %{"ok" => true}} = connect_and_hello(info)

      # Open hello.ex so editor has a focused buffer before start_session
      assert %{"ok" => true} =
               call_tool(sock, "open-file", "open_location", %{"path" => "hello.ex", "line" => 1})

      before_state = Call.state(editor)
      before_window_count = map_size(before_state.workspace.windows.map)
      before_active_window = before_state.workspace.windows.active

      # 1. start_session in background with label
      assert %{"ok" => true, "result" => started} =
               call_tool(sock, "s-start", "start_session", %{
                 "model" => StandIn.model_reference(),
                 "thinking" => "off",
                 "label" => "StandIn warm session"
               })

      session_id = started["session_id"]
      assert is_binary(session_id)
      assert started["owner"] == "mcp"
      assert started["label"] == "StandIn warm session"

      # Focus and splits are untouched, and drawer shows the session
      after_start = Call.state(editor)
      assert after_start.last_conversation == nil
      assert after_start.workspace.windows.active == before_active_window
      assert map_size(after_start.workspace.windows.map) == before_window_count
      assert after_start.workspace.editing.mode == :normal
      assert after_start.workspace.keymap_scope == :editor

      assert {:ok, %{session: session_pid}} = Conversations.fetch(after_start, session_id)
      assert is_pid(session_pid)
      assert {:ok, _entry} = Tasks.fetch(after_start.agent_connection.tasks, session_pid)

      assert Enum.any?(Tasks.tree(after_start.agent_connection.tasks), fn node ->
               match?(
                 %Tasks.Entry{task_id: ^session_id, title: "StandIn warm session"},
                 node.item
               )
             end)

      # 2. Turn A -> Turn B -> Turn C on the SAME live Session pid
      assert %{"ok" => true, "result" => r_a} =
               call_tool(sock, "p-a", "send_prompt", %{
                 "session_id" => session_id,
                 "prompt" => "First turn A",
                 "submission_id" => uuid(1),
                 "wait_ms" => 5_000
               })

      assert r_a["session_id"] == session_id
      assert r_a["state"] == "done"
      assert r_a["result"] =~ "Turn A complete."
      assert r_a["usage"]["model"] == StandIn.model_reference()
      assert is_integer(r_a["usage"]["latency_ms"]) and r_a["usage"]["latency_ms"] >= 0

      assert %{"ok" => true, "result" => r_b} =
               call_tool(sock, "p-b", "send_prompt", %{
                 "session_id" => session_id,
                 "prompt" => "Second turn B",
                 "submission_id" => uuid(2),
                 "wait_ms" => 5_000
               })

      assert r_b["state"] == "done"
      assert r_b["result"] =~ "Turn B edited notes."
      assert Enum.any?(r_b["touched_files"], &String.ends_with?(&1, "/notes.md"))
      assert Enum.any?(r_b["observed_tools"], &(&1["name"] == "edit_file"))

      assert %{"ok" => true, "result" => r_c} =
               call_tool(sock, "p-c", "send_prompt", %{
                 "session_id" => session_id,
                 "prompt" => "Third turn C",
                 "submission_id" => uuid(3),
                 "wait_ms" => 5_000
               })

      assert r_c["state"] == "done"
      assert r_c["result"] =~ "Turn C saw prior turns."

      # Verify same live Session pid retained all 3 turns in history
      assert {:ok, %{session: ^session_pid}} =
               Conversations.fetch(Call.state(editor), session_id)

      user_msgs = for {:user, text} <- Session.messages(session_pid), do: text
      assert user_msgs == ["First turn A", "Second turn B", "Third turn C"]

      # 3. clear_session keeps the same session_id and warm Session pid, clears history
      assert %{"ok" => true, "result" => %{"session_id" => ^session_id, "cleared" => true}} =
               call_tool(sock, "s-clear", "clear_session", %{"session_id" => session_id})

      assert Process.alive?(session_pid)
      assert Session.session_id(session_pid) == session_id
      refute Enum.any?(Session.messages(session_pid), &match?({:user, _}, &1))

      # Next turn after clear runs on the same warm session (StandIn prompt index 0)
      assert %{"ok" => true, "result" => r_after_clear} =
               call_tool(sock, "p-d", "send_prompt", %{
                 "session_id" => session_id,
                 "prompt" => "Post-clear turn",
                 "submission_id" => uuid(4),
                 "wait_ms" => 5_000
               })

      assert r_after_clear["state"] == "done"
      assert r_after_clear["result"] =~ "Turn A complete."

      # 4. close_session stops the Session pid
      ref = Process.monitor(session_pid)

      assert %{"ok" => true, "result" => %{"session_id" => ^session_id, "closed" => true}} =
               call_tool(sock, "s-close", "close_session", %{"session_id" => session_id})

      assert_receive {:DOWN, ^ref, :process, ^session_pid, _reason}

      assert %{"ok" => true, "result" => %{"sessions" => []}} =
               call_tool(sock, "s-list", "list_sessions", %{})

      :gen_tcp.close(sock)
    end
  end

  describe "needs_you wakeup, approval flow, and cache telemetry" do
    test "wakes immediately on needs_you approval in StandIn and finishes after drawer approval",
         ctx do
      suffix = System.unique_integer([:positive])
      registry = :"mcp_ny_routes_#{suffix}"
      start_supervised!({InferenceRouteRegistry, name: registry})

      script_path = Path.join(ctx.base, "stand_in_ny.json")

      File.write!(
        script_path,
        JSON.encode!([
          %{
            "reply" => "Proposing edit.",
            "edits" => [
              %{
                "edit" => "notes.md",
                "old" => "TODO: fill in the title",
                "new" => "# Approved title"
              }
            ],
            "done" => "Approved and saved."
          }
        ])
      )

      env = %{
        "MINGA_DRIVER_SOCKET" => Path.join(ctx.base, "ny-driver.sock"),
        "MINGA_DRIVE_AGENT_SCRIPT" => script_path
      }

      start_supervised!({StandIn, env: env, enabled?: true, registry: registry})
      Options.set(ctx.options, :agent_model, StandIn.model_reference())
      Options.set(ctx.options, :agent_tool_approval, :destructive)

      %{editor: editor, info: info} =
        start_mcp_generation!(ctx,
          mode: :sessions,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            mcp_enabled?: false,
            model_resolver_opts: [inference_routes: registry, models: [], providers: []],
            credential_opts: [credentials_reader: fn _path -> {:ok, %{}} end, env: %{}]
          ]
        )

      {sock, %{"ok" => true}} = connect_and_hello(info)

      assert %{"ok" => true, "result" => %{"session_id" => session_id}} =
               call_tool(sock, "ny-start", "start_session", %{
                 "model" => StandIn.model_reference(),
                 "label" => "Approval session"
               })

      assert %{"ok" => true, "result" => ny_receipt} =
               call_tool(sock, "ny-prompt", "send_prompt", %{
                 "session_id" => session_id,
                 "prompt" => "Edit notes.md",
                 "submission_id" => uuid(10),
                 "wait_ms" => 5_000
               })

      assert ny_receipt["state"] == "needs_you",
             "Expected needs_you, got: #{inspect(ny_receipt)}"

      assert ny_receipt["needs_you"]["kind"] == "approval"
      assert is_binary(ny_receipt["needs_you"]["summary"])
      turn_handle = ny_receipt["turn_handle"]

      # Answer the pending approval via TaskWorkflow.answer_presented (drawer path)
      state = Call.state(editor)
      {:ok, %{session: session_pid}} = Conversations.fetch(state, session_id)
      pending = Tasks.approval(state.agent_connection.tasks, session_pid)
      assert pending != nil

      Call.replace_state(editor, fn s ->
        TaskWorkflow.answer_presented(s, session_pid, pending.approval.target, :approve)
      end)

      assert %{"ok" => true, "result" => done_receipt} =
               call_tool(sock, "ny-read", "read_turn", %{
                 "turn_handle" => turn_handle,
                 "wait_ms" => 5_000
               })

      assert done_receipt["state"] == "done"
      assert done_receipt["needs_you"] == nil
      assert done_receipt["result"] =~ "Approved and saved."
      assert File.read!(Path.join(ctx.workspace, "notes.md")) =~ "# Approved title"

      :gen_tcp.close(sock)
    end

    test "session transitions invalidate discovery pagination cursors and send_prompt distinguishes admission from completion",
         ctx do
      suffix = System.unique_integer([:positive])
      registry = :"mcp_cursor_routes_#{suffix}"
      start_supervised!({InferenceRouteRegistry, name: registry})

      script_path = Path.join(ctx.base, "stand_in_cursor.json")

      File.write!(
        script_path,
        JSON.encode!([
          %{
            "reply" => "Proposing edit.",
            "edits" => [
              %{
                "edit" => "notes.md",
                "old" => "TODO: fill in the title",
                "new" => "# Cursor verified title"
              }
            ],
            "done" => "Approved edit done."
          },
          %{"reply" => "Quick turn.", "done" => "Quick turn complete."},
          %{"reply" => "Final turn.", "done" => "Final turn complete."}
        ])
      )

      env = %{
        "MINGA_DRIVER_SOCKET" => Path.join(ctx.base, "cursor-driver.sock"),
        "MINGA_DRIVE_AGENT_SCRIPT" => script_path
      }

      start_supervised!({StandIn, env: env, enabled?: true, registry: registry})
      Options.set(ctx.options, :agent_model, StandIn.model_reference())
      Options.set(ctx.options, :agent_tool_approval, :destructive)

      %{editor: editor, info: info} =
        start_mcp_generation!(ctx,
          mode: :sessions,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            mcp_enabled?: false,
            model_resolver_opts: [inference_routes: registry, models: [], providers: []],
            credential_opts: [credentials_reader: fn _path -> {:ok, %{}} end, env: %{}]
          ]
        )

      {sock, %{"ok" => true}} = connect_and_hello(info)

      assert %{"ok" => true, "result" => %{"session_id" => session_id}} =
               call_tool(sock, "cur-start", "start_session", %{
                 "model" => StandIn.model_reference(),
                 "label" => "Cursor session"
               })

      target = "session:#{session_id}"

      # 1. Idle session: list available operations with limit: 1
      assert %{"ok" => true, "result" => idle_page1} =
               call_tool(sock, "cur-p1", "discover_operations", %{
                 "target" => target,
                 "availability" => "available",
                 "limit" => 1
               })

      assert [first_idle_op] = idle_page1["operations"]
      assert first_idle_op["id"] == "session:clear_session"
      assert idle_page1["page"]["truncated"] == true
      stale_cursor = idle_page1["page"]["next_cursor"]
      assert is_binary(stale_cursor)

      # Fetch send_prompt offer while idle
      assert %{"ok" => true, "result" => %{"operations" => [send_op1]}} =
               call_tool(sock, "cur-send-disc", "discover_operations", %{
                 "target" => target,
                 "query" => "send_prompt"
               })

      # 2. Send a turn that pauses on needs_you approval via invoke_operation:
      # admission/needs_you must NOT report applied: true!
      assert %{"ok" => true, "result" => ny_inv} =
               call_tool(sock, "cur-ny-inv", "invoke_operation", %{
                 "operation" => "session:send_prompt",
                 "offer" => send_op1["offer"],
                 "arguments" => %{
                   "session_id" => session_id,
                   "prompt" => "Edit notes.md",
                   "submission_id" => uuid(21),
                   "wait_ms" => 5_000
                 }
               })

      assert ny_inv["status"] == "timeout"
      assert ny_inv["applied"] == false
      assert ny_inv["queued"] == true
      assert ny_inv["reason_code"] == "waiting_for_person"
      assert ny_inv["state"]["state"] == "needs_you"
      assert ny_inv["read_back"]["tool"] == "read_turn"
      turn_handle = ny_inv["affected"]["turn_handle"]

      # 3. Fresh discovery moves close_session to page 1; replaying old cursor MUST fail stale_cursor!
      assert %{"ok" => true, "result" => waiting_page1} =
               call_tool(sock, "cur-wait-p1", "discover_operations", %{
                 "target" => target,
                 "availability" => "available",
                 "limit" => 1
               })

      assert [waiting_op] = waiting_page1["operations"]
      assert waiting_op["id"] == "session:close_session"
      assert waiting_page1["page"]["truncated"] == false

      assert %{"ok" => false, "code" => "stale_cursor"} =
               call_tool(sock, "cur-stale", "discover_operations", %{
                 "target" => target,
                 "availability" => "available",
                 "limit" => 1,
                 "cursor" => stale_cursor
               })

      # Approve the pending turn so the session returns to idle
      state = Call.state(editor)
      {:ok, %{session: session_pid}} = Conversations.fetch(state, session_id)
      pending = Tasks.approval(state.agent_connection.tasks, session_pid)
      assert pending != nil

      Call.replace_state(editor, fn s ->
        TaskWorkflow.answer_presented(s, session_pid, pending.approval.target, :approve)
      end)

      assert %{"ok" => true, "result" => %{"state" => "done"}} =
               call_tool(sock, "cur-wait-done", "read_turn", %{
                 "turn_handle" => turn_handle,
                 "wait_ms" => 5_000
               })

      # 4. Admission-only send_prompt (wait_ms: 0) reports timeout/queued, NOT applied
      assert %{"ok" => true, "result" => %{"operations" => [send_op2]}} =
               call_tool(sock, "cur-send-disc2", "discover_operations", %{
                 "target" => target,
                 "query" => "send_prompt"
               })

      assert %{"ok" => true, "result" => admit_inv} =
               call_tool(sock, "cur-admit", "invoke_operation", %{
                 "operation" => "session:send_prompt",
                 "offer" => send_op2["offer"],
                 "arguments" => %{
                   "session_id" => session_id,
                   "prompt" => "Quick turn",
                   "submission_id" => uuid(22),
                   "wait_ms" => 0
                 }
               })

      assert admit_inv["status"] == "timeout"
      assert admit_inv["applied"] == false
      assert admit_inv["queued"] == true
      assert admit_inv["reason_code"] == "turn_in_progress"
      assert admit_inv["read_back"]["tool"] == "read_turn"

      assert %{"ok" => true, "result" => %{"state" => "done"}} =
               call_tool(sock, "cur-admit-done", "read_turn", %{
                 "turn_handle" => admit_inv["affected"]["turn_handle"],
                 "wait_ms" => 5_000
               })

      # 5. Completed send_prompt (wait_ms: 5_000 reaching state: "done") reports applied: true
      assert %{"ok" => true, "result" => %{"operations" => [send_op3]}} =
               call_tool(sock, "cur-send-disc3", "discover_operations", %{
                 "target" => target,
                 "query" => "send_prompt"
               })

      assert %{"ok" => true, "result" => done_inv} =
               call_tool(sock, "cur-done-inv", "invoke_operation", %{
                 "operation" => "session:send_prompt",
                 "offer" => send_op3["offer"],
                 "arguments" => %{
                   "session_id" => session_id,
                   "prompt" => "Final turn",
                   "submission_id" => uuid(23),
                   "wait_ms" => 5_000
                 }
               })

      assert done_inv["status"] == "applied"
      assert done_inv["applied"] == true
      assert done_inv["state"]["state"] == "done"

      :gen_tcp.close(sock)
    end

    test "reports token/cache telemetry and shell check observations via ScriptedProvider", ctx do
      usage = TurnUsage.new(1200, 300, 900, 200, 0.01)
      {:ok, range} = Output.Range.new(:full, :bytes, 0, 18, 18)
      {:ok, shell_out} = Output.new("1 test, 0 failures", :complete, range)
      shell_out = Output.with_job_verdict(shell_out, {:completed, 0})

      script = [
        {:event, %Event.AgentStart{}},
        {:event,
         %Event.ToolStart{tool_call_id: "tc-1", name: "shell", args: %{"command" => "mix test"}}},
        {:event,
         %Event.ToolEnd{
           tool_call_id: "tc-1",
           name: "shell",
           outcome: :complete,
           result: "1 test, 0 failures",
           output: shell_out
         }},
        {:event, %Event.TextDelta{delta: "Checks passed."}},
        {:event, %Event.AgentEnd{usage: usage}}
      ]

      %{info: info} =
        start_mcp_generation!(ctx,
          mode: :sessions,
          agent_provider_module: ScriptedProvider,
          agent_provider_opts: ScriptedProvider.scripts([script])
        )

      {sock, %{"ok" => true}} = connect_and_hello(info)

      assert %{"ok" => true, "result" => %{"session_id" => session_id}} =
               call_tool(sock, "u-start", "start_session", %{"model" => "scripted-cache-model"})

      assert %{"ok" => true, "result" => receipt} =
               call_tool(sock, "u-prompt", "send_prompt", %{
                 "session_id" => session_id,
                 "prompt" => "Run checks",
                 "submission_id" => uuid(20),
                 "wait_ms" => 5_000
               })

      assert receipt["state"] == "done"
      assert receipt["result"] == "Checks passed."
      assert receipt["observed_checks"] == [%{"outcome" => "completed", "exit_code" => 0}]

      assert [%{"name" => "shell", "outcome" => "complete"}] =
               Enum.map(receipt["observed_tools"], &Map.take(&1, ["name", "outcome"]))

      assert receipt["usage"]["model"] == "scripted-cache-model"
      assert receipt["usage"]["input_tokens"] == 1200
      assert receipt["usage"]["output_tokens"] == 300
      assert receipt["usage"]["cache_read_tokens"] == 900
      assert receipt["usage"]["cache_creation_tokens"] == 200
      assert is_integer(receipt["usage"]["latency_ms"]) and receipt["usage"]["latency_ms"] >= 0

      :gen_tcp.close(sock)
    end
  end

  test "MCP Clear refuses to erase the conversation when the provider never confirmed the previous turn",
       ctx do
    %{editor: editor, info: info} =
      start_mcp_generation!(ctx, mode: :sessions, agent_provider_module: TurnRecoveryProvider)

    {sock, %{"ok" => true}} = connect_and_hello(info)

    assert %{"ok" => true, "result" => %{"session_id" => id}} =
             call_tool(sock, "start-unconfirmed", "start_session", %{
               "label" => "Unconfirmed turn"
             })

    assert {:ok, %{session: session}} = Conversations.fetch(Call.state(editor), id)
    provider = Session.get_provider(session)
    assert :ok = Call.call(provider, {:observe, self(), %{send_prompt: :disconnect}})

    assert {:error, :provider_dispatch_unconfirmed} =
             Session.send_prompt(session, "Keep my prompt")

    assert_receive {:provider_call, :send_prompt, _request}

    assert %{"ok" => false, "code" => "provider_turn_unconfirmed", "message" => message} =
             call_tool(sock, "clear-unconfirmed", "clear_session", %{"session_id" => id})

    assert message =~ "The conversation was not cleared."
    assert {:user, "Keep my prompt"} in Session.messages(session)
    assert {:error, refusal} = Session.send_prompt(session, "Don't start another turn")
    assert refusal =~ "cannot confirm"
    refute_received {:provider_call, :send_prompt, _}
    :gen_tcp.close(sock)
  end

  describe "idempotency, concurrency, cancel_turn, list_sessions, and non-blocking waiters" do
    for {phase, reason, guidance} <- [
          {:starting, :stop_unconfirmed, "Review any unfinished tools"},
          {:working, :stop_unconfirmed, "Review any unfinished tools"},
          {:working, :effect_reconciliation_failed, "Reload the conversation"}
        ] do
      test "cancel reports #{reason} for a #{phase} turn as failed, not cancelled" do
        reason = unquote(reason)
        {ready, session_id, turn} = cancel_fixture(unquote(phase), reason)

        assert {{:wait, read_ref, _}, ready} =
                 ControlSessions.read_turn(ready, self(), turn, true)

        assert {{:wait, cancel_ref}, requested} =
                 ControlSessions.cancel_turn(ready, self(), session_id)

        assert_receive {[:alias | _], {:error, ^reason}} = reply
        assert {:handled, updated} = ControlSessions.response(requested, reply)

        assert_receive {:mcp_cancel_ready, ^cancel_ref,
                        {:ok,
                         %{
                           "turn_handle" => ^turn,
                           "state" => "failed",
                           "cancelled" => false,
                           "message" => message
                         }}}

        assert message =~ unquote(guidance)
        assert_receive {:mcp_turn_ready, ^read_ref, %{"state" => "failed", "result" => ^message}}

        assert {{:ok, %{"state" => "failed", "result" => ^message}}, _} =
                 ControlSessions.read_turn(updated, self(), turn, false)
      end
    end

    test "enforces submission_id idempotency, session_busy, cancel_turn, non-blocking editor mailbox, and waiter cap",
         ctx do
      script1 = [
        {:event, %Event.AgentStart{}},
        {:event, %Event.TextDelta{delta: "Working..."}},
        :wait_for_continue,
        {:event, %Event.AgentEnd{}}
      ]

      script2 = [
        {:event, %Event.AgentStart{}},
        {:event, %Event.TextDelta{delta: "Second turn"}},
        {:event, %Event.AgentEnd{}}
      ]

      %{editor: editor, info: info} =
        start_mcp_generation!(ctx,
          mode: :sessions,
          agent_provider_module: ScriptedProvider,
          agent_provider_opts: ScriptedProvider.scripts([script1, script2])
        )

      {sock1, %{"ok" => true}} = connect_and_hello(info)
      {sock2, %{"ok" => true}} = connect_and_hello(info)

      assert %{"ok" => true, "result" => %{"session_id" => session_id}} =
               call_tool(sock1, "c-start", "start_session", %{"label" => "Concurrent test"})

      # Start turn 1 asynchronously with wait_ms: 0
      assert %{"ok" => true, "result" => t1} =
               call_tool(sock1, "c-p1", "send_prompt", %{
                 "session_id" => session_id,
                 "prompt" => "Long task",
                 "submission_id" => uuid(30),
                 "wait_ms" => 0
               })

      assert_receive {:scripted_provider_prompt, provider, "Long task"}
      turn_handle = t1["turn_handle"]

      # Idempotent retry (case-insensitive UUID) returns same turn_handle
      assert %{"ok" => true, "result" => t1_retry} =
               call_tool(sock1, "c-p1-retry", "send_prompt", %{
                 "session_id" => session_id,
                 "prompt" => "Long task",
                 "submission_id" => String.upcase(uuid(30)),
                 "wait_ms" => 0
               })

      assert t1_retry["turn_handle"] == turn_handle

      # Conflicting submission_id returns submission_conflict
      assert %{"ok" => false, "code" => "submission_conflict"} =
               call_tool(sock1, "c-p1-conflict", "send_prompt", %{
                 "session_id" => session_id,
                 "prompt" => "Different prompt",
                 "submission_id" => uuid(30)
               })

      # Concurrent prompt and clear_session fail with session_busy
      assert %{"ok" => false, "code" => "session_busy"} =
               call_tool(sock1, "c-busy-prompt", "send_prompt", %{
                 "session_id" => session_id,
                 "prompt" => "Concurrent",
                 "submission_id" => uuid(31)
               })

      assert %{"ok" => false, "code" => "session_busy"} =
               call_tool(sock1, "c-busy-clear", "clear_session", %{"session_id" => session_id})

      # Non-blocking wait: sock1 blocks in read_turn while sock2 and Editor stay responsive
      send_frame(sock1, %{
        "version" => 1,
        "id" => "wait-1",
        "type" => "tool_call",
        "tool" => "read_turn",
        "arguments" => %{"turn_handle" => turn_handle, "wait_ms" => 5_000}
      })

      # Give sock1 task a moment to register waiter, then test MingaEditor responsiveness
      assert %{"ok" => true} = call_tool(sock2, "nonblock-ctx", "get_context", %{})
      send_frame(sock2, %{"version" => 1, "id" => "nonblock-ping", "type" => "ping"})
      assert %{"type" => "pong", "id" => "nonblock-ping", "ok" => true} = recv_frame(sock2)

      # Bounded wait_ms timeout returns current working receipt without error
      assert %{"ok" => true, "result" => timeout_receipt} =
               call_tool(sock2, "wait-timeout", "read_turn", %{
                 "turn_handle" => turn_handle,
                 "wait_ms" => 20
               })

      assert timeout_receipt["state"] == "working"
      assert timeout_receipt["turn_handle"] == turn_handle

      # Bounded waiter cap (64): register 63 more waiters (1 already waiting on sock1), 65th fails
      ctx_map = %{identity: info.identity, editor: editor}

      waiter_tasks =
        for _ <- 1..(MCPSessions.max_waiters() - 1) do
          Task.async(fn ->
            Tools.execute(
              "read_turn",
              %{"turn_handle" => turn_handle, "wait_ms" => 5_000},
              ctx_map
            )
          end)
        end

      # Wait until editor has all 64 waiters registered
      wait_until_waiters(editor, MCPSessions.max_waiters())

      assert {:error, :waiter_capacity} =
               Tools.execute(
                 "read_turn",
                 %{"turn_handle" => turn_handle, "wait_ms" => 5_000},
                 ctx_map
               )

      # Now cancel_turn from sock2 wakes sock1 and all 63 waiter tasks immediately with cancelled
      assert %{"ok" => true, "result" => %{"cancelled" => true, "state" => "cancelled"}} =
               call_tool(sock2, "cancel-1", "cancel_turn", %{"session_id" => session_id})

      assert %{"ok" => true, "id" => "wait-1", "result" => cancelled_receipt} = recv_frame(sock1)
      assert cancelled_receipt["state"] == "cancelled"

      for task <- waiter_tasks do
        assert {:ok, %{"state" => "cancelled"}} = Task.await(task, wait_timeout())
      end

      # Continue unused provider cast if needed and confirm next prompt works on the warm session
      assert is_pid(provider)

      assert %{"ok" => true, "result" => t2} =
               call_tool(sock1, "c-p2", "send_prompt", %{
                 "session_id" => session_id,
                 "prompt" => "After cancel",
                 "submission_id" => uuid(32),
                 "wait_ms" => 5_000
               })

      assert t2["state"] == "done"
      assert t2["result"] == "Second turn"

      :gen_tcp.close(sock1)
      :gen_tcp.close(sock2)
    end

    test "rejects non-MCP UI sessions with not_mcp_session and lists owner: mcp vs all", ctx do
      %{editor: editor, info: info} =
        start_mcp_generation!(ctx,
          mode: :sessions,
          agent_provider_module: ScriptedProvider,
          agent_provider_opts:
            ScriptedProvider.scripts([
              [{:event, %Event.AgentStart{}}, {:event, %Event.AgentEnd{}}]
            ])
        )

      # Start a normal UI-owned background conversation directly on Editor
      Call.replace_state(editor, fn state ->
        {next, _id} = AgentSession.start_background_conversation(state, [])
        next
      end)

      ui_session_id =
        Call.state(editor).conversations
        |> Map.keys()
        |> List.first()

      assert is_binary(ui_session_id)

      {sock, %{"ok" => true}} = connect_and_hello(info)

      assert %{"ok" => true, "result" => %{"session_id" => mcp_id}} =
               call_tool(sock, "o-start", "start_session", %{"label" => "MCP owned"})

      # Reject non-MCP session on all mutating session tools
      assert %{"ok" => false, "code" => "not_mcp_session"} =
               call_tool(sock, "o-send", "send_prompt", %{
                 "session_id" => ui_session_id,
                 "prompt" => "Hi",
                 "submission_id" => uuid(40)
               })

      assert %{"ok" => false, "code" => "not_mcp_session"} =
               call_tool(sock, "o-cancel", "cancel_turn", %{"session_id" => ui_session_id})

      assert %{"ok" => false, "code" => "not_mcp_session"} =
               call_tool(sock, "o-clear", "clear_session", %{"session_id" => ui_session_id})

      assert %{"ok" => false, "code" => "not_mcp_session"} =
               call_tool(sock, "o-close", "close_session", %{"session_id" => ui_session_id})

      # list_sessions defaults to owner: "mcp"
      assert %{"ok" => true, "result" => %{"sessions" => mcp_only}} =
               call_tool(sock, "o-list-mcp", "list_sessions", %{})

      assert Enum.map(mcp_only, & &1["session_id"]) == [mcp_id]

      # list_sessions with owner: "all" includes both MCP and UI sessions
      assert %{"ok" => true, "result" => %{"sessions" => all_sessions}} =
               call_tool(sock, "o-list-all", "list_sessions", %{"owner" => "all"})

      assert Enum.find(all_sessions, &(&1["session_id"] == mcp_id))["owner"] == "mcp"
      assert Enum.find(all_sessions, &(&1["session_id"] == ui_session_id))["owner"] == "ui"

      :gen_tcp.close(sock)
    end

    test "enforces bounded MCP session capacity", ctx do
      %{editor: editor, info: info} =
        start_mcp_generation!(ctx,
          mode: :sessions,
          agent_provider_module: ScriptedProvider,
          agent_provider_opts:
            ScriptedProvider.scripts([
              [{:event, %Event.AgentStart{}}, {:event, %Event.AgentEnd{}}]
            ])
        )

      {sock, %{"ok" => true}} = connect_and_hello(info)

      # Seed max_sessions - 1 synthetic entries in MCPSessions, start 1 real, then next fails
      Call.replace_state(editor, fn state ->
        mcp =
          Enum.reduce(
            1..(MCPSessions.max_sessions() - 1),
            state.agent_connection.mcp_sessions,
            fn i, acc ->
              waiter = %{
                ref: make_ref(),
                session_id: "synth-#{i}",
                pid: self(),
                monitor: make_ref()
              }

              acc
              |> MCPSessions.register_starting("synth-#{i}", [now_ms: i], waiter)
              |> MCPSessions.pop_start_waiter(waiter.ref)
              |> elem(1)
            end
          )

        MingaEditor.State.put_mcp_sessions(state, mcp)
      end)

      assert %{"ok" => true, "result" => %{"session_id" => last_id}} =
               call_tool(sock, "cap-ok", "start_session", %{})

      assert %{"ok" => false, "code" => "session_capacity"} =
               call_tool(sock, "cap-fail", "start_session", %{})

      assert %{"ok" => true} =
               call_tool(sock, "cap-close", "close_session", %{"session_id" => last_id})

      assert %{"ok" => true} = call_tool(sock, "cap-reopen", "start_session", %{})

      :gen_tcp.close(sock)
    end

    test "cleans up turn waiter and monitor index when a waiting socket closes mid-turn", ctx do
      script = [
        {:event, %Event.AgentStart{}},
        {:event, %Event.TextDelta{delta: "Working..."}},
        :wait_for_continue,
        {:event, %Event.AgentEnd{}}
      ]

      %{editor: editor, info: info} =
        start_mcp_generation!(ctx,
          mode: :sessions,
          agent_provider_module: ScriptedProvider,
          agent_provider_opts: ScriptedProvider.scripts([script])
        )

      {sock1, %{"ok" => true}} = connect_and_hello(info)
      {sock2, %{"ok" => true}} = connect_and_hello(info)

      assert %{"ok" => true, "result" => %{"session_id" => session_id}} =
               call_tool(sock1, "w-start", "start_session", %{})

      assert %{"ok" => true, "result" => %{"turn_handle" => turn_handle}} =
               call_tool(sock1, "w-prompt", "send_prompt", %{
                 "session_id" => session_id,
                 "prompt" => "Long wait",
                 "submission_id" => uuid(50),
                 "wait_ms" => 0
               })

      assert_receive {:scripted_provider_prompt, _provider, "Long wait"}

      # Block sock2 inside read_turn(wait_ms: 5_000), confirm waiter registered, then close sock2.
      send_frame(sock2, %{
        "version" => 1,
        "id" => "w-read",
        "type" => "tool_call",
        "tool" => "read_turn",
        "arguments" => %{"turn_handle" => turn_handle, "wait_ms" => 5_000}
      })

      wait_until_waiters(editor, 1)
      assert map_size(Call.state(editor).agent_connection.mcp_sessions.by_monitor) == 1

      :gen_tcp.close(sock2)
      wait_until_exact_waiters(editor, 0)
      assert Call.state(editor).agent_connection.mcp_sessions.by_monitor == %{}

      assert %{"ok" => true, "result" => %{"cancelled" => true, "state" => "cancelled"}} =
               call_tool(sock1, "w-cancel", "cancel_turn", %{"session_id" => session_id})

      :gen_tcp.close(sock1)
    end
  end

  describe "async prefix admission and cancelling while starting" do
    test "completes async prefix admission without crashing MingaEditor on {:sent, target}",
         ctx do
      uncounted_rule = "A rule nobody has counted yet"
      consent_store = Path.join(Path.dirname(ctx.workspace), "trusted-projects.json")
      File.write!(Path.join(ctx.workspace, "AGENTS.md"), "Initial rule.\n")

      {:ok, _canon, _digest} =
        Minga.Project.Consent.trust!(ctx.workspace,
          store_path: consent_store,
          broadcast?: false
        )

      owner = self()

      counter = fn texts, candidates, _tools, _reserve ->
        held? = Enum.any?(texts, &(&1 =~ uncounted_rule))
        if held?, do: send(owner, {:counting, self()})

        counts =
          for candidate <- candidates do
            candidate |> Enum.map_join("\n\n", &Enum.at(texts, &1)) |> byte_size() |> div(4)
          end

        receive do
          :count -> {:ok, %{counts: counts, context: 4_096}}
          {:fail, reason} -> {:error, reason}
        after
          if(held?, do: :infinity, else: 0) -> {:ok, %{counts: counts, context: 4_096}}
        end
      end

      llm_client = fn _model, _messages, _opts ->
        NativeProviderFixture.build_stream_response([
          ReqLLM.StreamChunk.text("Admitted response.")
        ])
      end

      Options.set(ctx.options, :agent_model, "apple:system")

      %{editor: editor, info: info} =
        start_mcp_generation!(ctx,
          mode: :sessions,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            mcp_enabled?: false,
            consent_store: consent_store,
            apple_counter: counter,
            llm_client: llm_client,
            credential_opts: [credentials_reader: fn _path -> {:ok, %{}} end, env: %{}],
            model_resolver_opts:
              ModelSelectionFixture.resolver_opts()
              |> Keyword.delete(:credential_snapshot)
              |> Keyword.put(:apple_availability_fn, fn -> {:ok, 4_096} end)
          ]
        )

      {sock, %{"ok" => true}} = connect_and_hello(info)

      assert %{"ok" => true, "result" => %{"session_id" => session_id}} =
               call_tool(sock, "adm-start", "start_session", %{"model" => "apple:system"})

      # Dirty AGENTS.md so the next prompt hits {:pending, token} async admission.
      File.write!(
        Path.join(ctx.workspace, "AGENTS.md"),
        "#{uncounted_rule}, #{System.unique_integer([:positive])}.\n"
      )

      {:ok, _canon, _digest} =
        Minga.Project.Consent.trust!(ctx.workspace,
          store_path: consent_store,
          broadcast?: false
        )

      send_frame(sock, %{
        "version" => 1,
        "id" => "adm-prompt",
        "type" => "tool_call",
        "tool" => "send_prompt",
        "arguments" => %{
          "session_id" => session_id,
          "prompt" => "Hello async admission",
          "submission_id" => uuid(60),
          "wait_ms" => 5_000
        }
      })

      assert_receive {:counting, counter_pid}
      send(counter_pid, :count)

      assert %{"ok" => true, "id" => "adm-prompt", "result" => receipt} = recv_frame(sock)
      assert receipt["state"] == "done"
      assert receipt["result"] == "Admitted response."
      assert Process.alive?(editor)

      :gen_tcp.close(sock)
    end

    test "cancelling a turn while :starting in async admission settles turn as :cancelled", ctx do
      uncounted_rule = "A rule held for cancel"
      consent_store = Path.join(Path.dirname(ctx.workspace), "trusted-projects.json")
      File.write!(Path.join(ctx.workspace, "AGENTS.md"), "Initial rule.\n")

      {:ok, _canon, _digest} =
        Minga.Project.Consent.trust!(ctx.workspace,
          store_path: consent_store,
          broadcast?: false
        )

      owner = self()

      counter = fn texts, candidates, _tools, _reserve ->
        held? = Enum.any?(texts, &(&1 =~ uncounted_rule))
        if held?, do: send(owner, {:counting, self()})

        counts =
          for candidate <- candidates do
            candidate |> Enum.map_join("\n\n", &Enum.at(texts, &1)) |> byte_size() |> div(4)
          end

        receive do
          :count -> {:ok, %{counts: counts, context: 4_096}}
        after
          if(held?, do: :infinity, else: 0) -> {:ok, %{counts: counts, context: 4_096}}
        end
      end

      silent_llm = fn _model, _messages, _opts ->
        NativeProviderFixture.build_stream_response([ReqLLM.StreamChunk.text("Unused")])
      end

      Options.set(ctx.options, :agent_model, "apple:system")

      %{editor: editor, info: info} =
        start_mcp_generation!(ctx,
          mode: :sessions,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            mcp_enabled?: false,
            consent_store: consent_store,
            apple_counter: counter,
            llm_client: silent_llm,
            credential_opts: [credentials_reader: fn _path -> {:ok, %{}} end, env: %{}],
            model_resolver_opts:
              ModelSelectionFixture.resolver_opts()
              |> Keyword.delete(:credential_snapshot)
              |> Keyword.put(:apple_availability_fn, fn -> {:ok, 4_096} end)
          ]
        )

      {sock1, %{"ok" => true}} = connect_and_hello(info)
      {sock2, %{"ok" => true}} = connect_and_hello(info)

      assert %{"ok" => true, "result" => %{"session_id" => session_id}} =
               call_tool(sock1, "cs-start", "start_session", %{"model" => "apple:system"})

      File.write!(
        Path.join(ctx.workspace, "AGENTS.md"),
        "#{uncounted_rule}, #{System.unique_integer([:positive])}.\n"
      )

      {:ok, _canon, _digest} =
        Minga.Project.Consent.trust!(ctx.workspace,
          store_path: consent_store,
          broadcast?: false
        )

      assert %{"ok" => true, "result" => starting_receipt} =
               call_tool(sock1, "cs-prompt", "send_prompt", %{
                 "session_id" => session_id,
                 "prompt" => "Cancel while admitting",
                 "submission_id" => uuid(61),
                 "wait_ms" => 0
               })

      assert_receive {:counting, _counter_pid}
      assert starting_receipt["state"] == "starting"
      turn_handle = starting_receipt["turn_handle"]

      send_frame(sock1, %{
        "version" => 1,
        "id" => "cs-read",
        "type" => "tool_call",
        "tool" => "read_turn",
        "arguments" => %{"turn_handle" => turn_handle, "wait_ms" => 5_000}
      })

      wait_until_waiters(editor, 1)

      assert %{"ok" => true, "result" => %{"cancelled" => true, "state" => "cancelled"}} =
               call_tool(sock2, "cs-cancel", "cancel_turn", %{"session_id" => session_id})

      assert %{"ok" => true, "id" => "cs-read", "result" => cancelled_receipt} = recv_frame(sock1)
      assert cancelled_receipt["state"] == "cancelled"

      assert %{"ok" => true, "result" => reread} =
               call_tool(sock1, "cs-reread", "read_turn", %{
                 "turn_handle" => turn_handle,
                 "wait_ms" => 0
               })

      assert reread["state"] == "cancelled"

      :gen_tcp.close(sock1)
      :gen_tcp.close(sock2)
    end

    test "discover_operations and invoke_operation reject require_presented for session operations even on GUI backend with an idle session",
         ctx do
      %{info: info} =
        start_mcp_generation!(ctx,
          mode: :sessions,
          backend: :gui,
          agent_provider_module: ScriptedProvider,
          agent_provider_opts: [script: [%{events: []}]]
        )

      {sock, %{"ok" => true}} = connect_and_hello(info)

      assert %{"ok" => true, "result" => %{"session_id" => session_id}} =
               call_tool(sock, "rp-start", "start_session", %{})

      # Without require_presented, clear_session is available on the idle session
      assert %{"ok" => true, "result" => %{"operations" => [clear_op]}} =
               call_tool(sock, "rp-disc-avail", "discover_operations", %{
                 "purpose" => "session",
                 "target" => "session:#{session_id}",
                 "query" => "clear_session",
                 "availability" => "available"
               })

      assert clear_op["id"] == "session:clear_session"
      assert clear_op["availability"]["status"] == "available"
      assert clear_op["supports_wait_for_presented"] == false

      # With require_presented: true, NO session operations are reported as available
      assert %{"ok" => true, "result" => %{"operations" => []}} =
               call_tool(sock, "rp-disc-none", "discover_operations", %{
                 "purpose" => "session",
                 "availability" => "available",
                 "require_presented" => true
               })

      assert %{"ok" => true, "result" => %{"operations" => []}} =
               call_tool(sock, "rp-disc-target-none", "discover_operations", %{
                 "purpose" => "session",
                 "target" => "session:#{session_id}",
                 "availability" => "available",
                 "require_presented" => true
               })

      # Listing all session operations with require_presented: true marks every one unsupported
      assert %{"ok" => true, "result" => %{"operations" => all_session_ops}} =
               call_tool(sock, "rp-disc-all", "discover_operations", %{
                 "purpose" => "session",
                 "require_presented" => true
               })

      assert Enum.map(all_session_ops, & &1["id"]) |> Enum.sort() == [
               "session:cancel_turn",
               "session:clear_session",
               "session:close_session",
               "session:list_sessions",
               "session:read_turn",
               "session:send_prompt",
               "session:start_session"
             ]

      for op <- all_session_ops do
        assert op["availability"]["status"] == "unsupported"
        assert op["availability"]["available"] == false
        assert op["availability"]["reason_code"] == "unsupported_capability"

        assert Enum.any?(op["prerequisites"], fn pre ->
                 pre["requirement"] == "supports_presented_wait" and pre["met"] == false
               end)
      end

      # Invoking a session operation with require_presented: true is refused with the same reason code
      assert %{"ok" => true, "result" => refused} =
               call_tool(sock, "rp-inv-clear", "invoke_operation", %{
                 "operation" => "session:clear_session",
                 "offer" => clear_op["offer"],
                 "arguments" => %{"session_id" => session_id},
                 "require_presented" => true
               })

      assert refused["status"] == "refused"
      assert refused["applied"] == false
      assert refused["reason_code"] == "unsupported_capability"

      :gen_tcp.close(sock)
    end
  end

  defp wait_until_waiters(editor, count) do
    HandledObserver.await(editor, fn state ->
      MCPSessions.waiter_count(state.agent_connection.mcp_sessions) >= count
    end)
  end

  defp wait_until_exact_waiters(editor, count) do
    HandledObserver.await(editor, fn state ->
      MCPSessions.waiter_count(state.agent_connection.mcp_sessions) == count
    end)
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
