defmodule MingaEditor.Journeys.MCPCommandsTest do
  @moduledoc """
  An outside tool drives an agent session with named MCP commands (#5448).

  Each command goes through the Editor's `{:mcp_run_command, ...}` call, as the MCP server's tool does, and must do what the same key does by hand. The opt-in is off until the test turns it on, and the screen the command returns is read from the semantic UI both frontends render.
  """

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  import ExUnit.CaptureLog

  alias Minga.Command
  alias Minga.Command.Registry, as: CommandRegistry
  alias Minga.Config.Options
  alias Minga.Test.Call
  alias MingaAgent.Session
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.MCP.Commands
  alias MingaEditor.MCP.Identity
  alias MingaEditor.MCP.Tools

  @moduletag :tmp_dir
  @capabilities %Capabilities{frontend_type: :native_gui, semantic_ui: true}

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "journey.txt")
    File.write!(path, "A file beside the conversation")
    options = start_supervised!(Supervisor.child_spec({Options, name: nil}, id: make_ref()))

    ctx =
      start_editor("A file beside the conversation",
        file_path: path,
        project_root: dir,
        shell: :traditional,
        capabilities: @capabilities,
        options_server: options,
        agent_provider_module: Minga.Test.SessionSlowMockProvider,
        agent_arrival_budget_ms: 4_000
      )

    # The editor sees a live MCP server; this test process stands in for it.
    Call.replace_state(ctx.editor, fn state ->
      MingaEditor.State.accept_mcp_server(state, self(), make_ref(), :read_only)
    end)

    %{editor_ctx: ctx, options: options}
  end

  test "commands are refused and change nothing until the user turns on :mcp_commands", %{
    editor_ctx: ctx,
    options: options
  } do
    before = editor_state(ctx)

    log =
      capture_log(fn ->
        assert {:error, :commands_disabled} = run(ctx, "agent_toggle")
      end)

    assert log =~ "MCP command refused: agent_toggle (commands_disabled)"
    after_refusal = editor_state(ctx)
    assert after_refusal.workspace.keymap_scope == before.workspace.keymap_scope
    refute modeline_has_control?(ctx)

    Options.set(options, :mcp_commands, true)
    assert modeline_has_control?(ctx)
  end

  test "a slash command outside the list is refused and the composer keeps its text", %{
    editor_ctx: ctx,
    options: options
  } do
    Options.set(options, :mcp_commands, true)
    assert {:ok, _reply} = run(ctx, "agent_toggle")
    session = await_session(ctx)
    configure_model(ctx)
    assert {:ok, _reply} = run(ctx, "agent_focus_composer")

    for text <- ["/trust always", "/exec", "/auth", "/skill:deploy now", "/unknown-ext"] do
      assert {:ok, _reply} = run(ctx, "composer_clear")
      assert {:ok, _reply} = run(ctx, "composer_insert", %{"text" => text})

      for command <- ["agent_send", "agent_steer", "agent_queue"] do
        log =
          capture_log(fn -> assert {:error, :slash_command_not_allowed} = run(ctx, command) end)

        assert log =~ "MCP command refused: #{command} (slash_command_not_allowed)"
        assert prompt(ctx) == text
      end
    end

    assert user_messages(session) == []
  end

  test "commands for another surface are refused, and queue actions need the queue", %{
    editor_ctx: ctx,
    options: options
  } do
    Options.set(options, :mcp_commands, true)

    # Not in the agent view yet: the composer and agent-view-only commands are unavailable.
    assert {:error, :composer_not_focused} = run(ctx, "composer_insert", %{"text" => "x"})
    assert {:error, :not_available} = run(ctx, "agent_focus_composer")
    assert {:error, :not_available} = run(ctx, "queue_remove")
    assert {:error, :not_available} = run(ctx, "picker_accept", %{"index" => 0})
    assert {:error, :not_available} = run(ctx, "completion_accept")
  end

  test "picker_accept refuses a picker the command list did not open", %{
    editor_ctx: ctx,
    options: options
  } do
    Options.set(options, :mcp_commands, true)
    send_keys_sync(ctx, "<SPC>ff")
    assert picker_open?(ctx)

    assert {:error, :picker_not_allowed} = run(ctx, "picker_accept", %{"index" => 0})
    assert picker_open?(ctx)

    assert {:ok, _reply} = run(ctx, "picker_close")
    refute picker_open?(ctx)
  end

  test "discover_operations and invoke_operation refuse unrelated pickers and report real operation failures and async completion honestly",
       %{tmp_dir: dir} do
    path = Path.join(dir, "notes.md")
    File.write!(path, "# Overview\n\n## Decisions\n")
    options = start_supervised!(Supervisor.child_spec({Options, name: nil}, id: make_ref()))
    reg_name = :"journey_ops_reg_#{System.unique_integer([:positive])}"
    start_supervised!({CommandRegistry, name: reg_name})

    ctx =
      start_editor("# Overview\n\n## Decisions\n",
        file_path: path,
        project_root: dir,
        shell: :traditional,
        capabilities: @capabilities,
        options_server: options,
        command_registry: reg_name
      )

    Call.replace_state(ctx.editor, fn state ->
      MingaEditor.State.accept_mcp_server(state, self(), make_ref(), :read_only)
    end)

    identity =
      Identity.new(
        core_instance_id: "journey-inst-#{System.unique_integer([:positive])}",
        mode: :read_only,
        workspace_root: dir,
        platform: :macos,
        euid: 501,
        socket_path: Path.join(dir, "journey.sock")
      )

    tool_ctx = %{identity: identity, editor: ctx.editor}

    # 1. Unrelated picker (SPC ff file finder) stays refused in both discover_operations and invoke_operation
    Options.set(options, :mcp_commands, true)
    send_keys_sync(ctx, "<SPC>ff")
    assert picker_open?(ctx)

    assert {:ok, picker_disc} =
             Tools.execute(
               "discover_operations",
               %{"target" => "picker", "query" => "picker_accept"},
               tool_ctx
             )

    assert [picker_op] = picker_disc["operations"]
    assert picker_op["id"] == "command:picker_accept"
    assert picker_op["availability"]["status"] == "unavailable_here"
    assert picker_op["availability"]["reason_code"] == "picker_not_allowed"

    assert {:ok, picker_refused} =
             Tools.execute(
               "invoke_operation",
               %{
                 "operation" => "command:picker_accept",
                 "offer" => picker_op["offer"],
                 "arguments" => %{"index" => 0}
               },
               tool_ctx
             )

    assert picker_refused["status"] == "refused"
    assert picker_refused["reason_code"] == "picker_not_allowed"
    assert picker_open?(ctx)

    assert {:ok, _} = run(ctx, "picker_close")
    refute picker_open?(ctx)
    Options.set(options, :mcp_commands, false)

    # 2. Real extension failures: error return, raised exception, and failed extension callback tuple
    failing_cmds = [
      %Command{
        name: :fail_error,
        description: "Return domain error",
        requires_buffer: true,
        agent_help: true,
        execute: fn _state -> {:error, :corrupt_index} end
      },
      %Command{
        name: :fail_raise,
        description: "Raise runtime error",
        requires_buffer: true,
        agent_help: true,
        execute: fn _state -> raise "boom secret_internal_detail" end
      },
      %Command{
        name: :fail_callback,
        description: "Failed extension callback",
        requires_buffer: true,
        agent_help: true,
        execute: fn _state ->
          {:extension_callback, {:extension, :notebook}, NotebookMod, :open, {:error, :crashed}}
        end
      }
    ]

    for cmd <- failing_cmds do
      assert :ok =
               CommandRegistry.register_command(reg_name, {:extension, :notebook}, cmd, :user)

      op_id = "extension:notebook:#{cmd.name}"
      assert {:ok, _} = MingaEditor.authorize_mcp_operation(ctx.editor, op_id)

      assert {:ok, %{"operations" => [op]}} =
               Tools.execute(
                 "discover_operations",
                 %{"query" => Atom.to_string(cmd.name)},
                 tool_ctx
               )

      assert op["availability"]["status"] == "available"

      assert {:ok, res} =
               Tools.execute(
                 "invoke_operation",
                 %{"operation" => op_id, "offer" => op["offer"]},
                 tool_ctx
               )

      assert res["status"] == "failed"
      assert res["applied"] == false
      refute res["reason"] =~ "secret_internal_detail"
    end

    # 3. Real CommandFindingsWorkflow (Open Notebook via Minga.API.findings/3):
    #    awaits true completion instead of reporting queue admission as completion
    notebook_findings_cmd = %Command{
      name: :open_notebook_findings,
      description: "Open Notebook headings",
      requires_buffer: true,
      agent_help: true,
      execute: fn state ->
        {:config_input_command, state,
         fn input ->
           {:ok, text} = Minga.API.content(input)

           rows =
             text
             |> String.split("\n")
             |> Enum.with_index()
             |> Enum.flat_map(fn {line, idx} ->
               if String.starts_with?(line, "#"),
                 do: [%{line: idx, column: 0, message: String.trim(line)}],
                 else: []
             end)

           Minga.API.findings(input, "Open Notebook", rows)
         end}
      end
    }

    assert :ok =
             CommandRegistry.register_command(
               reg_name,
               :config,
               notebook_findings_cmd,
               {:project, dir}
             )

    assert {:ok, _} =
             MingaEditor.authorize_mcp_operation(ctx.editor, "config:open_notebook_findings")

    assert {:ok, %{"operations" => [nb_op]}} =
             Tools.execute(
               "discover_operations",
               %{"query" => "open_notebook_findings"},
               tool_ctx
             )

    assert nb_op["availability"]["status"] == "available"

    assert {:ok, nb_res} =
             Tools.execute(
               "invoke_operation",
               %{
                 "operation" => "config:open_notebook_findings",
                 "offer" => nb_op["offer"],
                 "timeout_ms" => 5_000
               },
               tool_ctx
             )

    assert nb_res["status"] == "applied"
    assert nb_res["applied"] == true
    assert nb_res["state"]["findings_published"] == true
    assert nb_res["state"]["finding_count"] == 2
    assert is_integer(nb_res["affected"]["quickfix_id"])

    # 4. Async callback that blocks beyond timeout_ms reports honest timeout (queued: true, applied: false)
    gate = self()

    slow_findings_cmd = %Command{
      name: :slow_notebook_findings,
      description: "Slow Notebook scan",
      requires_buffer: true,
      agent_help: true,
      execute: fn state ->
        {:config_input_command, state,
         fn input ->
           send(gate, {:slow_started, self()})

           receive do
             :release -> Minga.API.findings(input, "Slow Notebook", [])
           end
         end}
      end
    }

    assert :ok =
             CommandRegistry.register_command(
               reg_name,
               :config,
               slow_findings_cmd,
               {:project, dir}
             )

    assert {:ok, _} =
             MingaEditor.authorize_mcp_operation(ctx.editor, "config:slow_notebook_findings")

    assert {:ok, %{"operations" => [slow_op]}} =
             Tools.execute(
               "discover_operations",
               %{"query" => "slow_notebook_findings"},
               tool_ctx
             )

    assert {:ok, timeout_res} =
             Tools.execute(
               "invoke_operation",
               %{
                 "operation" => "config:slow_notebook_findings",
                 "offer" => slow_op["offer"],
                 "timeout_ms" => 60
               },
               tool_ctx
             )

    assert timeout_res["status"] == "timeout"
    assert timeout_res["applied"] == false
    assert timeout_res["queued"] == true
    assert timeout_res["reason_code"] == "operation_timeout"

    assert_receive {:slow_started, worker_pid}
    send(worker_pid, :release)

    # 5. Async findings callback that raises reports status: "failed" (without leaking exception internals)
    failing_findings_cmd = %Command{
      name: :crash_notebook_findings,
      description: "Crash Notebook scan",
      requires_buffer: true,
      agent_help: true,
      execute: fn state ->
        {:config_input_command, state, fn _input -> raise "private_notebook_token_leak" end}
      end
    }

    assert :ok =
             CommandRegistry.register_command(
               reg_name,
               :config,
               failing_findings_cmd,
               {:project, dir}
             )

    assert {:ok, _} =
             MingaEditor.authorize_mcp_operation(ctx.editor, "config:crash_notebook_findings")

    assert {:ok, %{"operations" => [crash_op]}} =
             Tools.execute(
               "discover_operations",
               %{"query" => "crash_notebook_findings"},
               tool_ctx
             )

    assert {:ok, crash_res} =
             Tools.execute(
               "invoke_operation",
               %{
                 "operation" => "config:crash_notebook_findings",
                 "offer" => crash_op["offer"],
                 "timeout_ms" => 5_000
               },
               tool_ctx
             )

    assert crash_res["status"] == "failed"
    assert crash_res["applied"] == false
    refute crash_res["reason"] =~ "private_notebook_token_leak"

    # 6. Native surface open/close updates live discovery (picker_close transitions with the picker)
    Options.set(options, :mcp_commands, true)

    assert {:ok, %{"operations" => [close_before]}} =
             Tools.execute(
               "discover_operations",
               %{"query" => "picker_close"},
               tool_ctx
             )

    assert close_before["availability"]["status"] == "unavailable_here"

    send_keys_sync(ctx, "<SPC>ff")
    assert picker_open?(ctx)

    assert {:ok, disc_with_picker} =
             Tools.execute(
               "discover_operations",
               %{"query" => "picker_close"},
               tool_ctx
             )

    assert Enum.any?(disc_with_picker["surfaces"], &(&1["kind"] == "picker" and &1["focused"]))
    assert [close_open] = disc_with_picker["operations"]
    assert close_open["availability"]["status"] == "available"

    assert {:ok, close_res} =
             Tools.execute(
               "invoke_operation",
               %{"operation" => "command:picker_close", "offer" => close_open["offer"]},
               tool_ctx
             )

    assert close_res["status"] == "applied"
    refute picker_open?(ctx)

    assert {:ok, %{"operations" => [close_after]}} =
             Tools.execute(
               "discover_operations",
               %{"query" => "picker_close"},
               tool_ctx
             )

    assert close_after["availability"]["status"] == "unavailable_here"
  end

  test "read_screen reports the status line with the MCP control segment", %{
    editor_ctx: ctx,
    options: options
  } do
    Options.set(options, :mcp_commands, true)
    assert {:ok, screen} = GenServer.call(ctx.editor, {:mcp_read_screen, 0})

    assert Enum.any?(
             screen["status_line"]["left"],
             &(&1["id"] == "mcp" and &1["text"] == "MCP control")
           )

    assert screen["agent"] == nil
  end

  test "while a turn runs, an outside tool queues a follow-up, reads and removes it, and stops the turn",
       %{editor_ctx: ctx, options: options} do
    Options.set(options, :mcp_commands, true)
    assert {:ok, _reply} = run(ctx, "agent_toggle")
    session = await_session(ctx)
    configure_model(ctx)
    assert {:ok, _reply} = run(ctx, "agent_focus_composer")

    assert {:ok, _reply} = run(ctx, "composer_insert", %{"text" => "first"})
    assert {:ok, _reply} = run(ctx, "agent_send")

    wait_until(ctx, fn _state -> "first" in user_messages(session) end,
      observe: [session],
      message: "expected the first prompt to start a turn"
    )

    assert {:ok, _reply} = run(ctx, "composer_insert", %{"text" => "second"})
    assert {:ok, _reply} = run(ctx, "agent_queue")

    wait_until(ctx, fn _state -> Session.get_queued_messages(session) != {[], []} end,
      observe: [session],
      message: "expected the follow-up to be queued"
    )

    # The Editor learns of the queued input from the Session, so the row may arrive after the queue opens.
    assert {:ok, _reply} = run(ctx, "queue_open")

    wait_until(
      ctx,
      fn _state ->
        {:ok, screen} = GenServer.call(ctx.editor, {:mcp_read_screen, 0})

        match?(
          %{"focused" => true, "pending" => [%{"selected" => true, "preview" => "second"}]},
          screen["agent"]["queue"]
        )
      end,
      message: "expected read_screen to show the queued follow-up, selected"
    )

    # The Session owns the queue, so the removal lands when it answers.
    assert {:ok, _reply} = run(ctx, "queue_remove")

    wait_until(ctx, fn _state -> Session.get_queued_messages(session) == {[], []} end,
      observe: [session],
      message: "expected queue_remove to remove the follow-up"
    )

    wait_until(
      ctx,
      fn _state ->
        {:ok, screen} = GenServer.call(ctx.editor, {:mcp_read_screen, 0})
        match?(%{"pending" => [], "removed" => [_]}, screen["agent"]["queue"])
      end,
      message: "expected read_screen to show the follow-up as removed"
    )

    assert {:ok, _reply} = run(ctx, "queue_close")
    assert {:ok, _reply} = run(ctx, "agent_stop")
    assert user_messages(session) == ["first"]
  end

  test "the terminal frontend reads the same chat, composer and status line", %{tmp_dir: dir} do
    options = start_supervised!(Supervisor.child_spec({Options, name: nil}, id: make_ref()))
    Options.set(options, :mcp_commands, true)

    ctx =
      start_editor("A file beside the conversation",
        file_path: Path.join(dir, "journey.txt"),
        project_root: dir,
        shell: :traditional,
        capabilities: %Capabilities{frontend_type: :tui, semantic_ui: true},
        options_server: options,
        agent_provider_module: Minga.Test.SessionSlowMockProvider,
        agent_arrival_budget_ms: 4_000
      )

    Call.replace_state(ctx.editor, fn state ->
      MingaEditor.State.accept_mcp_server(state, self(), make_ref(), :sessions)
    end)

    assert {:ok, _reply} = run(ctx, "agent_toggle")
    _session = await_session(ctx)
    assert {:ok, _reply} = run(ctx, "agent_focus_composer")
    assert {:ok, %{"screen" => screen}} = run(ctx, "composer_insert", %{"text" => "/mo"})

    assert %{"composer" => %{"text" => "/mo", "focused" => true}} = screen["agent"]
    assert Enum.any?(screen["popups"], &(&1["kind"] == "composer_completion"))
    assert Enum.any?(screen["status_line"]["left"], &(&1["text"] == "MCP control"))
  end

  test "without the opt-in, read_screen shows chrome but no composer text, transcript, notification body or queued text",
       %{editor_ctx: ctx} do
    send_keys_sync(ctx, "<SPC>av")
    session = await_session(ctx)
    configure_model(ctx)
    Minga.Test.AgentWorkflowDriver.focus_prompt(ctx)
    send_keys_sync(ctx, "private draft<Esc>")

    assert {:ok, screen} = GenServer.call(ctx.editor, {:mcp_read_screen, 10})
    assert %{"composer" => %{"text" => nil, "empty" => false}} = screen["agent"]
    assert screen["agent"]["transcript"] == []
    assert Enum.all?(screen["notifications"], &is_nil(&1["body"]))
    refute inspect(screen) =~ "private draft"
    assert user_messages(session) == []
  end

  test "a credential command in the composer is masked even while control is active", %{
    editor_ctx: ctx,
    options: options
  } do
    Options.set(options, :mcp_commands, true)
    assert {:ok, _reply} = run(ctx, "agent_toggle")
    _session = await_session(ctx)
    configure_model(ctx)
    assert {:ok, _reply} = run(ctx, "agent_focus_composer")

    for text <- ["/auth anthropic sk-ant-secret", "  /login sk-secret"] do
      assert {:ok, _reply} = run(ctx, "composer_clear")
      assert {:ok, %{"screen" => screen}} = run(ctx, "composer_insert", %{"text" => text})
      assert %{"text" => nil, "masked" => true} = screen["agent"]["composer"]
      refute inspect(screen) =~ "secret"
    end
  end

  test "send, steer and queue need the composer focused", %{editor_ctx: ctx, options: options} do
    Options.set(options, :mcp_commands, true)
    assert {:ok, _reply} = run(ctx, "agent_toggle")
    session = await_session(ctx)
    configure_model(ctx)
    assert {:ok, _reply} = run(ctx, "agent_focus_composer")
    assert {:ok, _reply} = run(ctx, "composer_insert", %{"text" => "not yet"})
    # A picker over the chat takes the keys from the composer, so its send keys do nothing.
    assert {:ok, %{"screen" => screen}} = run(ctx, "agent_pick_thinking")
    assert screen["agent"]["composer"]["focused"] == false

    for command <- ["agent_send", "agent_steer", "agent_queue"] do
      assert {:error, :composer_not_focused} = run(ctx, command)
    end

    assert prompt(ctx) == "not yet"
    assert user_messages(session) == []
    assert {:ok, _reply} = run(ctx, "picker_close")
  end

  test "read_screen changes nothing, with the chat and a picker open", %{
    editor_ctx: ctx,
    options: options
  } do
    Options.set(options, :mcp_commands, true)
    assert {:ok, _reply} = run(ctx, "agent_toggle")
    _session = await_session(ctx)
    configure_model(ctx)
    assert {:ok, _reply} = run(ctx, "agent_pick_thinking")
    assert picker_open?(ctx)

    assert {:ok, screen} = GenServer.call(ctx.editor, {:mcp_read_screen, 40})
    assert Enum.any?(screen["popups"], &(&1["kind"] == "picker"))

    # Compare the handler's input and output, not two snapshots that can straddle a picker refresh.
    before = editor_state(ctx)

    for limit <- [40, 0] do
      assert {:reply, {:ok, result}, ^before} =
               MingaEditor.handle_call({:mcp_read_screen, limit}, {self(), make_ref()}, before)

      assert Enum.any?(result["popups"], &(&1["kind"] == "picker"))
    end
  end

  test "picker_accept chooses a thinking level and refuses every row of a model picker without a catalog",
       %{editor_ctx: ctx, options: options} do
    Options.set(options, :mcp_commands, true)
    assert {:ok, _reply} = run(ctx, "agent_toggle")
    _session = await_session(ctx)
    configure_model(ctx)

    # With no model route usable, the model picker lists only connection actions; none may be chosen.
    assert {:ok, _reply} = run(ctx, "agent_pick_model")
    entries = await_picker_entries(ctx)

    for %{"index" => index} <- entries do
      assert {:error, :choice_not_allowed} = run(ctx, "picker_accept", %{"index" => index})
      assert picker_open?(ctx)
    end

    assert {:ok, _reply} = run(ctx, "picker_close")

    assert {:ok, _reply} = run(ctx, "agent_pick_thinking")
    [%{"label" => label} | _] = await_picker_entries(ctx)
    assert {:ok, _reply} = run(ctx, "picker_accept", %{"label" => label})
    refute picker_open?(ctx)
  end

  test "agent_steer during a running turn steers it", %{editor_ctx: ctx, options: options} do
    Options.set(options, :mcp_commands, true)
    assert {:ok, _reply} = run(ctx, "agent_toggle")
    session = await_session(ctx)
    configure_model(ctx)
    assert {:ok, _reply} = run(ctx, "agent_focus_composer")
    assert {:ok, _reply} = run(ctx, "composer_insert", %{"text" => "first"})
    assert {:ok, _reply} = run(ctx, "agent_send")

    wait_until(ctx, fn _state -> "first" in user_messages(session) end,
      observe: [session],
      message: "expected the first prompt to start a turn"
    )

    assert {:ok, _reply} = run(ctx, "composer_insert", %{"text" => "steer here"})
    assert {:ok, _reply} = run(ctx, "agent_steer")

    wait_until(
      ctx,
      fn _state ->
        {steering, follow_ups} = Session.get_queued_messages(session)
        "steer here" in (steering ++ follow_ups) or "steer here" in user_messages(session)
      end,
      observe: [session],
      message: "expected agent_steer to hand the text to the running turn"
    )

    assert {:ok, screen} = GenServer.call(ctx.editor, {:mcp_read_screen, 0})
    assert screen["agent"]["composer"]["empty"]
  end

  test "a queued follow-up can be taken back to edit, and a removed one put back", %{
    editor_ctx: ctx,
    options: options
  } do
    Options.set(options, :mcp_commands, true)
    assert {:ok, _reply} = run(ctx, "agent_toggle")
    session = await_session(ctx)
    configure_model(ctx)
    assert {:ok, _reply} = run(ctx, "agent_focus_composer")
    assert {:ok, _reply} = run(ctx, "composer_insert", %{"text" => "first"})
    assert {:ok, _reply} = run(ctx, "agent_send")

    wait_until(ctx, fn _state -> "first" in user_messages(session) end,
      observe: [session],
      message: "expected the first prompt to start a turn"
    )

    assert {:ok, _reply} = run(ctx, "composer_insert", %{"text" => "later"})
    assert {:ok, _reply} = run(ctx, "agent_queue")
    assert {:ok, _reply} = run(ctx, "queue_open")
    await_queue(ctx, &match?(%{"pending" => [%{"preview" => "later", "selected" => true}]}, &1))

    assert {:ok, _reply} = run(ctx, "queue_remove")
    await_queue(ctx, &match?(%{"pending" => [], "removed" => [_]}, &1))

    assert {:ok, _reply} = run(ctx, "queue_put_back_after")
    await_queue(ctx, &match?(%{"pending" => [%{"preview" => "later"}]}, &1))

    wait_until(ctx, fn _state -> Session.get_queued_messages(session) != {[], []} end,
      observe: [session],
      message: "expected the put-back input queued again"
    )

    assert {:ok, _reply} = run(ctx, "queue_edit")

    wait_until(ctx, fn _state -> prompt_is?(ctx, "later") end,
      message: "expected queue_edit to bring the input back into the composer"
    )

    wait_until(ctx, fn _state -> Session.get_queued_messages(session) == {[], []} end,
      observe: [session],
      message: "expected queue_edit to take the input out of the queue"
    )
  end

  test "read_screen shows a model change waiting for the running turn", %{
    editor_ctx: ctx,
    options: options
  } do
    Options.set(options, :mcp_commands, true)
    assert {:ok, _reply} = run(ctx, "agent_toggle")
    session = await_session(ctx)
    configure_model(ctx)
    assert {:ok, _reply} = run(ctx, "agent_focus_composer")
    assert {:ok, _reply} = run(ctx, "composer_insert", %{"text" => "first"})
    assert {:ok, _reply} = run(ctx, "agent_send")

    wait_until(ctx, fn _state -> "first" in user_messages(session) end,
      observe: [session],
      message: "expected the first prompt to start a turn"
    )

    assert {:ok, screen} = GenServer.call(ctx.editor, {:mcp_read_screen, 0})
    assert screen["agent"]["pending_model_change"] == nil

    # The mock provider has no model catalog, so the Session's queued switch is projected as the Session
    # publishes it while a request is in flight.
    queued = MingaAgent.Test.ModelSelectionFixture.selection(display_name: "Queued Model")

    Call.replace_state(ctx.editor, fn state ->
      ui = state.workspace.agent_ui
      snapshot = %{ui.connection | queued_model_selection: queued}

      MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
        state,
        UIState.project_connection(ui, snapshot)
      )
    end)

    assert {:ok, screen} = GenServer.call(ctx.editor, {:mcp_read_screen, 0})
    assert screen["agent"]["pending_model_change"] =~ "Next request:"
    assert screen["agent"]["pending_model_change"] =~ "Queued Model"
  end

  defp run(ctx, name, args \\ %{}) do
    {:ok, command} = Commands.validate(name, args)
    GenServer.call(ctx.editor, {:mcp_run_command, command, 0})
  end

  defp modeline_has_control?(ctx) do
    state = editor_state(ctx)
    data = MingaEditor.StatusBar.Data.from_state(state)

    %{left: left} =
      MingaEditor.Shell.Traditional.Modeline.gui_segments(
        MingaEditor.StatusBar.Data.to_modeline_data(data),
        state.appearance.theme
      )

    Enum.any?(left, &(&1.id == :mcp and &1.text == "MCP control"))
  end

  defp await_session(ctx) do
    state =
      wait_until(
        ctx,
        fn state ->
          session = MingaEditor.State.Conversations.session(state)

          is_pid(session) and
            match?(
              %{
                connection: %{provider_phase: :running, target: %{session: ^session}},
                draft_save: %{target: {^session, _}, request: {:ready, _, _}}
              },
              state.workspace.agent_ui
            )
        end,
        message: "expected agent_toggle to attach a running session with its draft loaded"
      )

    MingaEditor.State.Conversations.session(state)
  end

  defp configure_model(%{editor: editor}) do
    Call.replace_state(editor, fn state ->
      ui = MingaEditor.Agent.UIState.set_model_name(state.workspace.agent_ui, "openai:test-model")
      MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)
    end)

    :ok
  end

  defp await_picker_entries(ctx) do
    wait_until(
      ctx,
      fn _state ->
        {:ok, screen} = GenServer.call(ctx.editor, {:mcp_read_screen, 0})
        match?([%{"kind" => "picker", "entries" => [_ | _]} | _], screen["popups"])
      end,
      message: "expected the picker to list its entries"
    )

    {:ok, screen} = GenServer.call(ctx.editor, {:mcp_read_screen, 0})
    hd(screen["popups"])["entries"]
  end

  defp await_queue(ctx, predicate) do
    wait_until(
      ctx,
      fn _state ->
        {:ok, screen} = GenServer.call(ctx.editor, {:mcp_read_screen, 0})
        is_map(screen["agent"]["queue"]) and predicate.(screen["agent"]["queue"])
      end,
      message: "expected the queue to change"
    )
  end

  defp prompt(ctx), do: PromptBuffer.input_text(editor_state(ctx).workspace.agent_ui)

  # Handling a recall result, the editor installs a new composer buffer and stops the old one.
  # This read runs outside the editor, so it can land on the old pid after the swap; treat that as
  # "not yet" and let the next handled message re-check.
  defp prompt_is?(ctx, text) do
    prompt(ctx) == text
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal, :shutdown] -> false
  end

  defp user_messages(session) do
    for {:user, text} <- Session.messages(session), do: text
  end
end
