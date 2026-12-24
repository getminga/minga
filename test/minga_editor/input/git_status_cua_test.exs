defmodule MingaEditor.Input.GitStatusCUATest do
  use ExUnit.Case, async: true

  import Minga.Test.ScopedInputHelpers

  alias MingaEditor.Commands
  alias MingaEditor.Input.GitStatus
  alias MingaEditor.UI.Picker.CommandSource
  alias MingaEditor.UI.Picker.DirectorySource
  alias MingaEditor.UI.Picker.FileSource
  alias MingaEditor.UI.Prompt.ProjectNew

  @ctrl 0x02
  @shift 0x01

  defp cua_git_status_state do
    state = base_state(keymap_scope: :git_status)
    %{state | interaction: %{state.interaction | editing_model: :cua}}
  end

  test "CUA desktop chords dispatch commands instead of being swallowed in git_status" do
    state = cua_git_status_state()

    assert {:handled, find_file} = GitStatus.handle_key(state, ?p, @ctrl)
    assert {:picker, %{picker_ui: %{source: source}}} = find_file.shell_runtime.state.modal
    assert source in [FileSource, DirectorySource]

    assert {:handled, palette} = GitStatus.handle_key(state, ?p, @ctrl + @shift)
    assert {:picker, %{picker_ui: %{source: CommandSource}}} = palette.shell_runtime.state.modal

    assert {:handled, new_buf} = GitStatus.handle_key(state, ?n, @ctrl)
    assert length(new_buf.workspace.buffers.list) == length(state.workspace.buffers.list) + 1

    assert {:handled, new_proj} = GitStatus.handle_key(state, ?n, @ctrl + @shift)
    assert {:prompt, %{prompt_ui: %{handler: ProjectNew}}} = new_proj.shell_runtime.state.modal

    assert {:handled, tree} = GitStatus.handle_key(state, ?b, @ctrl)
    assert tree != state

    assert {:handled, review} = GitStatus.handle_key(state, ?r, @ctrl + @shift)
    assert review == Commands.execute(state, :task_review)
    assert review != state
  end
end
