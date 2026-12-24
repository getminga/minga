defmodule MingaEditor.Commands.Project do
  @moduledoc """
  Project commands: switch project, find file in project, invalidate cache,
  add/remove known projects.
  """

  use MingaEditor.Commands.Provider

  alias MingaEditor.FindFileWorkflow
  alias MingaEditor.PickerUI
  alias MingaEditor.PromptUI
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.ModalOverlay.NewProject, as: NewProjectPayload
  alias MingaEditor.UI.Picker.FileSource
  alias Minga.Mode
  alias Minga.Project

  @type state :: EditorState.t()

  @command_specs [
    {:project_find_file, "Find file in project", false},
    {:project_invalidate, "Invalidate project cache", true},
    {:project_close, "Close project", false},
    {:project_add, "Add project", false},
    {:project_new, "New project", false},
    {:project_remove, "Remove project", false},
    {:project_switch, "Switch project", false},
    {:project_recent_files, "Recent files", false}
  ]

  @spec execute(state(), Mode.command()) :: state()

  def execute(state, :project_find_file) do
    case focused_conversation_context(state) do
      :no_conversation ->
        if active_project?(state.interaction.project_server) do
          PickerUI.open(state, FileSource, nil)
        else
          FindFileWorkflow.open(state)
        end

      :no_workspace ->
        FindFileWorkflow.open_filesystem(state)

      context ->
        PickerUI.open(state, FileSource, context)
    end
  end

  def execute(state, :project_recent_files) do
    PickerUI.open(state, MingaEditor.UI.Picker.RecentFileSource)
  end

  def execute(state, :project_switch) do
    PickerUI.open(state, MingaEditor.UI.Picker.ProjectSource)
  end

  def execute(state, :project_invalidate) do
    Project.invalidate()
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Project file cache invalidated")
  catch
    :exit, _ -> MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "No project active")
  end

  def execute(state, :project_close) do
    Project.close()

    state
    |> MingaEditor.Commands.FileTree.close()
    |> clear_file_tree_root()
  end

  def execute(state, :project_add) do
    default = project_add_default()
    PromptUI.open(state, MingaEditor.UI.Prompt.ProjectAdd, default: default)
  end

  def execute(state, :project_new) do
    ModalWorkflow.transition(state, {:new_project, NewProjectPayload.new()})
  end

  def execute(state, :project_remove) do
    PickerUI.open(state, MingaEditor.UI.Picker.ProjectRemoveSource)
  end

  @spec focused_conversation_context(state()) :: map() | :no_conversation | :no_workspace
  defp focused_conversation_context(state) do
    case MingaEditor.State.Conversations.focused_id(state) do
      id when is_binary(id) -> FileSource.conversation_context(state, id)
      nil -> :no_conversation
    end
  end

  @spec active_project?(GenServer.server()) :: boolean()
  defp active_project?(project) do
    Project.root(project) != nil
  catch
    :exit, _ -> false
  end

  @spec clear_file_tree_root(state()) :: state()
  defp clear_file_tree_root(state) do
    file_tree = FileTreeState.set_project_root(state.workspace.file_tree, nil)
    %{state | workspace: SessionState.set_file_tree(state.workspace, file_tree)}
  end

  @spec project_add_default() :: String.t()
  defp project_add_default do
    case Project.resolve_root() do
      root when is_binary(root) -> Project.collapse_home(root)
      nil -> ""
    end
  end

  commands(@command_specs)
end
