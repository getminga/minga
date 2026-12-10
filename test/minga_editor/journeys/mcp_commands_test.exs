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

  defp prompt(ctx), do: PromptBuffer.input_text(editor_state(ctx).workspace.agent_ui)

  defp user_messages(session) do
    for {:user, text} <- Session.messages(session), do: text
  end
end
