defmodule MingaEditor.Journeys.MCPCommandsTest do
  @moduledoc """
  An outside tool drives an agent session with named MCP commands (#5448).

  Each command goes through the Editor's `{:mcp_run_command, ...}` call, as the MCP server's tool does, and must do what the same key does by hand. The opt-in is off until the test turns it on, and the screen the command returns is read from the semantic UI both frontends render.
  """

  # Synchronous: one test raises Logger's global level to read the :info line a command writes to *Messages*.
  use Minga.Test.EditorCase, async: false

  import ExUnit.CaptureLog

  alias Minga.Config.Options
  alias Minga.Test.Call
  alias MingaAgent.Session
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.MCP.Commands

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

  test "an outside tool opens the chat, completes a slash command, changes thinking and sends a prompt",
       %{editor_ctx: ctx, options: options} do
    Options.set(options, :mcp_commands, true)

    log =
      with_editor_info_logs(ctx, fn ->
        assert {:ok, %{"screen" => screen}} = run(ctx, "agent_toggle")
        assert screen["agent"]["title"] != nil or screen["agent"]["status"] != nil
        assert editor_state(ctx).workspace.keymap_scope == :agent
        session = await_session(ctx)
        configure_model(ctx)

        # As `i` does by hand, focus the composer before typing.
        assert {:ok, %{"screen" => screen}} = run(ctx, "agent_focus_composer")
        assert screen["agent"]["composer"]["focused"] == true

        # Typing a slash opens the same completion list a typed `/` does.
        assert {:ok, %{"screen" => screen}} =
                 run(ctx, "composer_insert", %{"text" => "/thi"})

        assert %{"entries" => [_ | _] = entries} =
                 Enum.find(screen["popups"], &(&1["kind"] == "composer_completion"))

        index = Enum.find_index(entries, &(&1["label"] =~ "thinking"))
        assert is_integer(index)

        assert {:ok, _reply} = run(ctx, "completion_accept", %{"index" => index})
        assert prompt(ctx) =~ "/thinking"

        assert {:ok, _reply} = run(ctx, "composer_clear")
        assert prompt(ctx) == ""

        # Thinking level, then a prompt.
        assert {:ok, _reply} = run(ctx, "agent_set_thinking", %{"level" => "high"})
        assert {:ok, _reply} = run(ctx, "composer_insert", %{"text" => "hello from outside"})
        assert {:ok, %{"screen" => screen}} = run(ctx, "agent_send")
        assert screen["agent"]["status"] in ~w(thinking tool_executing idle)

        wait_until(ctx, fn _state -> "hello from outside" in user_messages(session) end,
          observe: [session],
          message: "expected the outside prompt to reach the session"
        )

        # The transcript and composer are readable without a screenshot.
        assert {:ok, screen} = GenServer.call(ctx.editor, {:mcp_read_screen, 5})
        assert screen["agent"]["composer"]["text"] == ""

        assert Enum.any?(
                 screen["agent"]["transcript"],
                 &(&1["role"] == "user" and &1["text"] == "hello from outside")
               )
      end)

    assert log =~ "MCP command: agent_toggle"
    assert log =~ "MCP command: agent_focus_composer"
    assert log =~ "MCP command: composer_insert (4 characters)"
    assert log =~ "MCP command: agent_set_thinking high"
    assert log =~ "MCP command: agent_send"
    refute log =~ "hello from outside"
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

    before = editor_state(ctx)
    assert {:ok, screen} = GenServer.call(ctx.editor, {:mcp_read_screen, 40})
    assert {:ok, _screen} = GenServer.call(ctx.editor, {:mcp_read_screen, 0})
    assert editor_state(ctx) == before
    assert Enum.any?(screen["popups"], &(&1["kind"] == "picker"))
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

  # Test config keeps Logger at :warning and the editor logs a command it runs at :info. The module is synchronous,
  # so no other test runs while the level is raised.
  defp with_editor_info_logs(_ctx, fun) do
    previous = Logger.level()
    Logger.configure(level: :info)

    try do
      capture_log([level: :info], fun)
    after
      Logger.configure(level: previous)
    end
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
