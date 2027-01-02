defmodule MingaEditor.Shell.Traditional.McpPopoverTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Config.Options
  alias Minga.Test.Call
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Handlers.GuiActionHandler
  alias Minga.RenderModel.UI.PopoverCard
  alias MingaEditor.RenderModel.UI.PopoverCardBuilder
  alias MingaEditor.Shell.Traditional.McpPopoverWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Session, as: SessionState

  @moduletag :tmp_dir
  @capabilities %Capabilities{frontend_type: :native_gui, semantic_ui: true}

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "sample.ex")
    File.write!(path, "defmodule Sample, do: :ok\n")
    options = start_supervised!(Supervisor.child_spec({Options, name: nil}, id: make_ref()))

    ctx =
      start_editor("defmodule Sample, do: :ok\n",
        file_path: path,
        project_root: dir,
        shell: :traditional,
        capabilities: @capabilities,
        options_server: options
      )

    %{editor_ctx: ctx, options: options}
  end

  test "toggle does nothing when MCP server is off", %{editor_ctx: ctx} do
    state = editor_state(ctx)
    next = GuiActionHandler.execute_modeline_target(state, :mcp_popover_toggle)
    assert McpPopoverWorkflow.current_offer(next) == nil
  end

  test "builds anchored MCP status popover with mode, truthful client count, safety copy, and grants",
       %{editor_ctx: ctx, options: options} do
    Options.set(options, :mcp_commands, true)

    Call.replace_state(ctx.editor, fn state ->
      state
      |> EditorState.accept_mcp_server(self(), make_ref(), :sessions)
      |> EditorState.accept_mcp_client_count(self(), 2)
      |> EditorState.grant_mcp_operation(%{
        operation_id: "command:agent_send",
        source: :mcp_command,
        command_name: "agent_send",
        registration_id: nil,
        granted_at: 0
      })
      |> GuiActionHandler.execute_modeline_target(:mcp_popover_toggle)
    end)

    state = editor_state(ctx)
    offer = McpPopoverWorkflow.current_offer(state)
    assert is_integer(offer) and offer > 0

    card = build_mcp_card(state)

    assert %PopoverCard{
             surface_id: :mcp_status,
             card_id: 0,
             offer: ^offer,
             placement: :anchored_chrome,
             chrome_anchor: :modeline_mcp,
             size_hint: :compact,
             focused?: true,
             title: "MCP Server",
             subtitle: "2 clients connected",
             badge: "Command control"
           } = card

    assert Enum.map(card.actions, & &1.action_id) == ["mcp_setup", "mcp_stop", "dismiss"]

    assert Enum.any?(card.blocks, fn b ->
             b.kind == :paragraph and b.tone == :warning and
               b.text == "An outside tool can run commands in Minga."
           end)

    assert Enum.any?(
             card.blocks,
             &(&1.kind == :key_value and &1.label == "Mode" and &1.text == "sessions")
           )

    assert Enum.any?(
             card.blocks,
             &(&1.kind == :key_value and &1.label == "Clients" and
                 &1.text == "2 clients connected")
           )

    assert Enum.any?(
             card.blocks,
             &(&1.kind == :key_value and &1.label == "Grants" and &1.text == "command:agent_send")
           )
  end

  test "ignores stale offer, dismisses on dismiss, and hides when MCP stops", %{editor_ctx: ctx} do
    Call.replace_state(ctx.editor, fn state ->
      state
      |> EditorState.accept_mcp_server(self(), make_ref(), :read_only)
      |> GuiActionHandler.execute_modeline_target(:mcp_popover_toggle)
    end)

    state = editor_state(ctx)
    offer = McpPopoverWorkflow.current_offer(state)
    assert is_integer(offer) and offer > 0

    stale = McpPopoverWorkflow.handle_surface_action(state, offer + 99, "dismiss", 0)
    assert McpPopoverWorkflow.current_offer(stale) == offer

    dismissed = McpPopoverWorkflow.handle_surface_action(state, offer, "dismiss", 0)
    assert McpPopoverWorkflow.current_offer(dismissed) == nil
    assert build_mcp_card(dismissed).offer == 0

    reopened = GuiActionHandler.execute_modeline_target(dismissed, :mcp_popover_toggle)
    assert is_integer(McpPopoverWorkflow.current_offer(reopened))

    stopped = %{reopened | session: SessionState.clear_mcp_server(reopened.session)}
    assert build_mcp_card(stopped).offer == 0
  end

  test "mcp_stop via surface_action clears server state and closes popover", %{editor_ctx: ctx} do
    fake_server =
      spawn(fn ->
        receive do
          {:"$gen_call", from, :stop_endpoint} -> GenServer.reply(from, :ok)
        end
      end)

    Call.replace_state(ctx.editor, fn state ->
      state
      |> EditorState.accept_mcp_server(fake_server, make_ref(), :read_only)
      |> GuiActionHandler.execute_modeline_target(:mcp_popover_toggle)
    end)

    state = editor_state(ctx)
    offer = McpPopoverWorkflow.current_offer(state)
    stopped = McpPopoverWorkflow.handle_surface_action(state, offer, "mcp_stop", 0)

    assert SessionState.mcp_server(stopped.session) == nil
    assert McpPopoverWorkflow.current_offer(stopped) == nil
  end

  test "mcp_setup via surface_action closes popover and opens MCP Setup drawer", %{
    editor_ctx: ctx
  } do
    Call.replace_state(ctx.editor, fn state ->
      state
      |> EditorState.accept_mcp_server(self(), make_ref(), :read_only)
      |> GuiActionHandler.execute_modeline_target(:mcp_popover_toggle)
    end)

    state = editor_state(ctx)
    offer = McpPopoverWorkflow.current_offer(state)
    opened = McpPopoverWorkflow.handle_surface_action(state, offer, "mcp_setup", 0)

    assert McpPopoverWorkflow.current_offer(opened) == nil
    assert MingaEditor.Shell.Traditional.McpSetupDrawerWorkflow.shown(opened) != nil
  end

  defp build_mcp_card(state) do
    state
    |> MingaEditor.Frontend.Emit.Context.from_editor_state()
    |> PopoverCardBuilder.build()
    |> Enum.find(&(&1.surface_id == :mcp_status))
  end
end
