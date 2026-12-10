defmodule MingaEditor.Extension.GitStatus do
  @moduledoc """
  Enables the native Git Status sidebar for an extension.

  Minga owns the sidebar and its cached repository snapshot. Extensions own
  commit prompts and Git operations.
  """

  alias Minga.Extension.InvocationContext
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Shell.Traditional.SidebarWorkflow

  @typedoc "The displayed repository and last commit message, or why no target is available."
  @type commit_target :: SidebarWorkflow.commit_target()

  @doc "Registers the unique native surface from the extension's `init/1`. Pass the editor's sidebar table when it does not use the application registry."
  @spec register() :: :ok | {:error, term()}
  @spec register(Sidebar.table()) :: :ok | {:error, term()}
  def register(table \\ Sidebar.default_table()) do
    case InvocationContext.current_source() do
      {:ok, {:extension, _name} = source} ->
        Sidebar.register_git_status(table, source)

      _ ->
        {:error, :not_extension_callback}
    end
  end
end
