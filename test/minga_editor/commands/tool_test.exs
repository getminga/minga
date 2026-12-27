defmodule MingaEditor.Commands.ToolTest do
  use Minga.Test.EditorCase, async: true

  alias MingaEditor.Commands.Tool
  alias MingaEditor.Shell.Traditional.ToolsDrawerWorkflow

  test "bare tool commands open the Tools drawer with the matching initial filter" do
    ctx = start_editor("hello")
    state = editor_state(ctx)

    manage = Tool.execute(state, :tool_manage)
    assert ToolsDrawerWorkflow.focused?(manage)
    assert ToolsDrawerWorkflow.shown(manage).filter == :all

    install = Tool.execute(state, :tool_install)
    assert ToolsDrawerWorkflow.focused?(install)
    assert ToolsDrawerWorkflow.shown(install).filter == :all

    update = Tool.execute(state, :tool_update)
    assert ToolsDrawerWorkflow.focused?(update)
    assert ToolsDrawerWorkflow.shown(update).filter == :updates

    uninstall = Tool.execute(state, :tool_uninstall)
    assert ToolsDrawerWorkflow.focused?(uninstall)
    assert ToolsDrawerWorkflow.shown(uninstall).filter == :installed
  end

  test "named tool commands stay direct without opening a drawer" do
    ctx = start_editor("hello")
    state = editor_state(ctx)

    unknown = Tool.execute_named(state, :install, "definitely_not_a_real_tool_atom_xyz")
    refute ToolsDrawerWorkflow.focused?(unknown)
    assert unknown.shell_runtime.state.notice.message =~ "Unknown tool"
  end
end
