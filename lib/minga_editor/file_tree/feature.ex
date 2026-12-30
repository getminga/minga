defmodule MingaEditor.FileTree.Feature do
  @moduledoc """
  FileTree feature ownership adapter.

  The Editor owns File Tree state and registers its input handler with the shared input router.
  """

  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Input
  alias MingaEditor.Input.FileTreeHandler
  alias MingaEditor.State.FileTree, as: FileTreeState

  @input_source :builtin
  @sidebar_id "file_tree"

  @doc "Contribution source used for FileTree's dynamically registered input handler."
  @spec input_source() :: :builtin
  def input_source, do: @input_source

  @doc "Stable sidebar id for FileTree."
  @spec sidebar_id() :: String.t()
  def sidebar_id, do: @sidebar_id

  @doc "Registers File Tree’s existing key and pointer handler."
  @spec register_contributions() :: :ok
  def register_contributions,
    do: Input.register_handler(@input_source, FileTreeHandler, priority: 50)

  @doc "Projects the File Tree sidebar from its Editor-owned state."
  @spec sidebar(FileTreeState.t()) :: Sidebar.entry()
  def sidebar(%FileTreeState{} = file_tree) do
    %Sidebar.Entry{
      id: @sidebar_id,
      source: @input_source,
      display_name: "File Tree",
      description: "Project files",
      priority: 10,
      preferred_width: FileTreeState.width(file_tree),
      visible?: FileTreeState.visible?(file_tree),
      focused?: FileTreeState.focused?(file_tree),
      semantic_kind: "file_tree",
      icon: "folder",
      input_handler: FileTreeHandler,
      action_handler: {MingaEditor.Commands.FileTree, :handle_sidebar_action}
    }
  end
end
