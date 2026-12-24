defmodule MingaEditor.FindFileWorkflow do
  @moduledoc "General Find file entry workflows: `SPC f f` (project search and filesystem browsing) and the `SPC ,` switcher."

  alias Minga.Project
  alias Minga.Project.Root
  alias Minga.Project.WorkspaceSnapshot
  alias MingaEditor.PickerUI
  alias MingaEditor.State
  alias MingaEditor.UI.Picker.DirectorySource
  alias MingaEditor.UI.Picker.FileSource
  alias MingaEditor.UI.Picker.FilesystemContext
  alias MingaEditor.UI.Picker.FilesystemQuery
  alias MingaEditor.UI.Picker.FindFileSession
  alias MingaEditor.UI.Picker.SwitcherSource

  @doc "Opens general Find file from one captured launch directory and Home anchor."
  @spec open(State.t()) :: State.t()
  def open(%State{} = state) do
    launch_directory = File.cwd!()
    home_directory = Path.expand("~")

    case project_snapshot(state.interaction.project_server) do
      {:ok, %WorkspaceSnapshot{} = workspace} ->
        session = FindFileSession.new(launch_directory, home_directory, workspace)
        PickerUI.open(state, FileSource, FindFileSession.project_context(session))

      {:ok, nil} ->
        open_filesystem(state, launch_directory, home_directory, nil)

      {:error, reason} ->
        PickerUI.open(state, FileSource, %{project_error: project_error(reason)})
    end
  end

  @doc "Opens the filesystem finder at the captured launch directory without project backing."
  @spec open_filesystem(State.t(), String.t() | nil) :: State.t()
  def open_filesystem(%State{} = state, conversation_origin \\ nil) do
    open_filesystem(state, File.cwd!(), Path.expand("~"), conversation_origin)
  end

  @spec open_filesystem(State.t(), String.t(), String.t(), String.t() | nil) :: State.t()
  defp open_filesystem(state, launch_directory, home_directory, conversation_origin) do
    session =
      FindFileSession.new(launch_directory, home_directory, nil,
        conversation_origin: conversation_origin
      )

    context = FilesystemContext.new(FilesystemQuery.initial(session))
    PickerUI.open(state, DirectorySource, context)
  end

  @doc """
  Opens the `SPC ,` switcher: the pinned, changed and recent files, then the rest of the project.

  The project's pins are read first, so the Pinned section is there on the first frame. Outside a project the switcher lists only its sections.

  Options: `:query` starts with that query typed, and `include_ignored: true` lists the project's files with the ones its ignore rules name, the switcher's "Search ignored files too" retry.
  """
  @spec open_switcher(State.t(), keyword()) :: State.t()
  def open_switcher(%State{} = state, opts \\ []) do
    state = MingaEditor.PinWorkflow.ensure_loaded(state)
    retry = switcher_retry(opts)

    case project_snapshot(state.interaction.project_server) do
      {:ok, %WorkspaceSnapshot{root: root} = workspace} ->
        session = FindFileSession.new(File.cwd!(), Path.expand("~"), workspace)

        context =
          session
          |> FindFileSession.project_context()
          |> Map.put(:create_folder, create_folder(state, root))
          |> Map.merge(retry)

        PickerUI.open(state, SwitcherSource, context)

      {:ok, nil} ->
        PickerUI.open(state, SwitcherSource, Map.take(retry, [:initial_query]))

      {:error, reason} ->
        context =
          Map.put(Map.take(retry, [:initial_query]), :project_error, project_error(reason))

        PickerUI.open(state, SwitcherSource, context)
    end
  end

  @spec switcher_retry(keyword()) :: map()
  defp switcher_retry(opts) do
    query = if query = opts[:query], do: %{initial_query: query}, else: %{}
    if opts[:include_ignored] == true, do: Map.put(query, :include_ignored, true), else: query
  end

  # Create puts a bare name beside the open file (the board's "best-guess folder"), else in the root.
  @spec create_folder(State.t(), Root.t()) :: String.t()
  defp create_folder(state, %Root{path: root}) do
    with pid when is_pid(pid) <- state.workspace.buffers.active,
         path when is_binary(path) <- buffer_path(pid),
         {:ok, dir} <- Root.canonical_path(Path.dirname(path)),
         {:ok, root} <- Root.canonical_path(root) do
      folder_within(dir, root)
    else
      _no_file -> ""
    end
  end

  @spec folder_within(String.t(), String.t()) :: String.t()
  defp folder_within(root, root), do: ""

  defp folder_within(dir, root) do
    if String.starts_with?(dir, root <> "/"), do: Path.relative_to(dir, root), else: ""
  end

  @spec buffer_path(pid()) :: String.t() | nil
  defp buffer_path(pid) do
    Minga.Buffer.file_path(pid)
  catch
    :exit, _ -> nil
  end

  @spec project_snapshot(GenServer.server()) ::
          {:ok, WorkspaceSnapshot.t() | nil} | {:error, term()}
  defp project_snapshot(project) do
    {:ok, Project.snapshot(project)}
  catch
    :exit, reason -> {:error, reason}
  end

  @spec project_error(term()) :: String.t()
  defp project_error(_reason), do: "Project service is unavailable"
end
