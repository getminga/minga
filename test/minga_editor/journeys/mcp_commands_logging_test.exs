defmodule MingaEditor.Journeys.MCPCommandsLoggingTest do
  @moduledoc """
  Verifies that MCP commands log at `:info` without leaking user prompt text.
  """

  # Raises Logger's global level to :info to observe editor command audit logs.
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

    Call.replace_state(ctx.editor, fn state ->
      MingaEditor.State.accept_mcp_server(state, self(), make_ref(), :read_only)
    end)

    %{editor_ctx: ctx, options: options}
  end

  test "an outside tool opens the chat, completes a slash command, changes thinking and sends a prompt",
       %{editor_ctx: ctx, options: options} do
    Options.set(options, :mcp_commands, true)

    log =
      with_editor_info_logs(fn ->
        assert {:ok, %{"screen" => screen}} = run(ctx, "agent_toggle")
        assert screen["agent"]["title"] != nil or screen["agent"]["status"] != nil
        assert editor_state(ctx).workspace.keymap_scope == :agent
        session = await_session(ctx)
        configure_model(ctx)

        assert {:ok, %{"screen" => screen}} = run(ctx, "agent_focus_composer")
        assert screen["agent"]["composer"]["focused"] == true

        assert {:ok, %{"screen" => screen}} = run(ctx, "composer_insert", %{"text" => "/thi"})

        assert %{"entries" => [_ | _] = entries} =
                 Enum.find(screen["popups"], &(&1["kind"] == "composer_completion"))

        index = Enum.find_index(entries, &(&1["label"] =~ "thinking"))
        assert is_integer(index)

        assert {:ok, _reply} = run(ctx, "completion_accept", %{"index" => index})
        assert prompt(ctx) =~ "/thinking"

        assert {:ok, _reply} = run(ctx, "composer_clear")
        assert prompt(ctx) == ""

        assert {:ok, _reply} = run(ctx, "agent_set_thinking", %{"level" => "high"})
        assert {:ok, _reply} = run(ctx, "composer_insert", %{"text" => "hello from outside"})
        assert {:ok, %{"screen" => screen}} = run(ctx, "agent_send")
        assert screen["agent"]["status"] in ~w(thinking tool_executing idle)

        wait_until(ctx, fn _state -> "hello from outside" in user_messages(session) end,
          observe: [session],
          message: "expected the outside prompt to reach the session"
        )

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

  defp run(ctx, name, args \\ %{}) do
    {:ok, command} = Commands.validate(name, args)
    GenServer.call(ctx.editor, {:mcp_run_command, command, 0})
  end

  defp with_editor_info_logs(fun) do
    previous = Logger.level()
    Logger.configure(level: :info)

    try do
      capture_log([level: :info], fun)
    after
      Logger.configure(level: previous)
    end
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
