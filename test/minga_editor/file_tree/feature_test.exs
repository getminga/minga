defmodule MingaEditor.FileTree.FeatureTest do
  # File-tree toggle reads the process-global Minga.Project singleton.
  use ExUnit.Case, async: false

  alias Minga.Frontend.Adapter.GUI
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Project.FileTree
  alias Minga.Protocol.Opcodes
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.RenderModel.UI.Builder
  alias MingaEditor.State.FileTree, as: FileTreeState

  import MingaEditor.RenderPipeline.TestHelpers

  @op_file_tree Opcodes.gui_file_tree()

  setup do
    table = Module.concat(__MODULE__, "Sidebar#{System.unique_integer([:positive])}")
    start_supervised!({Sidebar, name: table, notify: false})

    %{sidebar_registry: table}
  end

  test "FileTree state is stored as a direct workspace field" do
    workspace = %MingaEditor.Session.State{}
    file_tree = %FileTreeState{project_root: "/tmp/project"}

    workspace = MingaEditor.Session.State.set_file_tree(workspace, file_tree)

    assert workspace.file_tree == file_tree
    assert MingaEditor.Session.State.file_tree_state(workspace) == file_tree
    assert MingaEditor.Session.State.get_feature_state(workspace, :builtin, :file_tree) == nil
  end

  test "native File Tree publishes its width on open and clears visibility on close", %{
    sidebar_registry: table
  } do
    state = gui_state(sidebar_registry: table)
    tree = FileTree.new(File.cwd!(), width: 26)
    file_tree = FileTreeState.open(%FileTreeState{}, tree, nil)

    {visible, caches} = file_tree_command(state, file_tree, Caches.new())

    assert <<@op_file_tree, _len::32, 4, flags, _status, _generation::32, sel_len::16,
             _::binary-size(sel_len), root_len::16, _::binary-size(root_len), 26::16, _::binary>> =
             visible

    assert Bitwise.band(flags, 1) == 1

    {hidden, _caches} = file_tree_command(state, FileTreeState.close(file_tree), caches)
    assert <<@op_file_tree, _len::32, 4, flags, 0, _::binary>> = hidden
    assert Bitwise.band(flags, 1) == 0
  end

  defp file_tree_command(state, file_tree, caches) do
    :ok = MingaEditor.FileTree.Feature.sync_sidebar(file_tree, Sidebar.table_for(state))

    updated = %{
      state
      | workspace: MingaEditor.Session.State.set_file_tree(state.workspace, file_tree)
    }

    ui = updated |> Context.from_editor_state() |> Builder.build_ui()
    {commands, caches} = GUI.encode_ui(ui, caches)
    {Enum.find(commands, &match?(<<@op_file_tree, _::binary>>, &1)), caches}
  end

  test "workspace replacement re-syncs the active FileTree sidebar", %{sidebar_registry: table} do
    state = base_state(cols: 80, rows: 24, sidebar_registry: table)
    open_tree = %FileTreeState{} |> FileTreeState.open(FileTree.new(File.cwd!(), width: 24), nil)
    open_workspace = MingaEditor.Session.State.set_file_tree(state.workspace, open_tree)

    state = then(state, fn state -> %{state | workspace: open_workspace} end)
    :ok = MingaEditor.FileTree.Feature.sync_sidebar(open_tree, table)

    assert %{id: "file_tree", visible?: true, preferred_width: 24} =
             Sidebar.get(table, "file_tree")

    closed_workspace =
      MingaEditor.Session.State.set_file_tree(state.workspace, FileTreeState.close(open_tree))

    _state = then(state, fn state -> %{state | workspace: closed_workspace} end)
    :ok = MingaEditor.FileTree.Feature.sync_sidebar(FileTreeState.close(open_tree), table)
    assert %{id: "file_tree", visible?: false} = Sidebar.get(table, "file_tree")
  end

  test "dropping FileTree feature state is safe and toggle recreates it", %{
    sidebar_registry: table
  } do
    state = base_state(cols: 80, rows: 24, sidebar_registry: table)

    state =
      then(state, fn state ->
        %{
          state
          | workspace:
              then(
                state.workspace,
                &MingaEditor.Session.State.set_file_tree(&1, %FileTreeState{
                  project_root: File.cwd!()
                })
              )
        }
      end)

    state =
      then(state, fn state ->
        %{state | workspace: then(state.workspace, &MingaEditor.Session.State.drop_file_tree/1)}
      end)

    assert FileTreeState.tree(state.workspace.file_tree) == nil

    state = MingaEditor.Commands.FileTree.toggle(state)

    assert %FileTree{} = FileTreeState.tree(state.workspace.file_tree)
  end
end
