defmodule MingaEditor.UI.Picker.FindFileSession do
  @moduledoc """
  Immutable anchors captured when the general file finder opens.

  The launch and Home directories never follow later process or project changes. A project-backed
  finder also retains the exact project root needed to restore ordinary fuzzy search after the user
  removes an explicit filesystem path.
  """

  alias Minga.Project.Root
  alias Minga.Project.WorkspaceSnapshot

  @enforce_keys [:launch_directory, :home_directory]
  defstruct [
    :launch_directory,
    :home_directory,
    :project_root,
    :project_activation_id,
    :conversation_origin
  ]

  @type t :: %__MODULE__{
          launch_directory: String.t(),
          home_directory: String.t(),
          project_root: Root.t() | nil,
          project_activation_id: WorkspaceSnapshot.activation_id() | nil,
          conversation_origin: String.t() | nil
        }

  @doc "Builds one finder session from captured absolute directory anchors."
  @spec new(String.t(), String.t(), WorkspaceSnapshot.t() | nil, keyword()) :: t()
  def new(launch_directory, home_directory, workspace, opts \\ [])
      when is_binary(launch_directory) and is_binary(home_directory) and is_list(opts) do
    {project_root, project_activation_id} = project_identity(workspace)

    %__MODULE__{
      launch_directory: Path.expand(launch_directory),
      home_directory: Path.expand(home_directory),
      project_root: project_root,
      project_activation_id: project_activation_id,
      conversation_origin: Keyword.get(opts, :conversation_origin)
    }
  end

  @doc "Returns the original FileSource context for a project-backed general finder."
  @spec project_context(t()) :: %{find_file_session: t()} | nil
  def project_context(%__MODULE__{project_root: nil}), do: nil

  def project_context(%__MODULE__{project_root: %Root{}} = session),
    do: %{find_file_session: session}

  @doc "Returns whether removing filesystem intent should restore project fuzzy search."
  @spec project_backed?(t()) :: boolean()
  def project_backed?(%__MODULE__{project_root: %Root{}}), do: true
  def project_backed?(%__MODULE__{}), do: false

  @spec project_identity(WorkspaceSnapshot.t() | nil) ::
          {Root.t() | nil, WorkspaceSnapshot.activation_id() | nil}
  defp project_identity(nil), do: {nil, nil}

  defp project_identity(%WorkspaceSnapshot{root: root, activation_id: activation_id}),
    do: {root, activation_id}
end
