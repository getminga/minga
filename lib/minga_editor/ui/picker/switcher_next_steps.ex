defmodule MingaEditor.UI.Picker.SwitcherNextSteps do
  @moduledoc """
  The next steps the switcher (`SPC ,`) and the file pickers offer when a query matches nothing. Without a directory workspace, offer to open one rather than create a file or search an unavailable project.

  The switcher says exactly what it searched: the project's files under its root, with or without the files the ignore rules name, or only the open buffers when there is no project file list. It never counts open buffers as project files.

  The prompt owns every typed key, so these are result rows reached with `⌃J` / `⌃K`, never chords. In a project, Create is first, so `↩` on a query with no match creates the file (`docs/design/keys.md`, "File switcher"). Its label names the project-relative path it creates, or says Open when a file is already there.
  """

  alias Minga.Project
  alias Minga.Project.Root
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.UI.Picker.Empty
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.ProjectSearchSource

  @typedoc "A switcher next step, carried in the row's item id."
  @type step ::
          {:create, relative_path :: String.t()}
          | {:search_project, String.t()}
          | {:search_ignored, String.t()}
          | {:command, :project_add | :project_switch}

  @type availability :: :project | :projectless | {:unavailable, String.t()}

  @typedoc """
  Which project files a switcher scan covered: the inventory, which leaves out the files the ignore rules name (`:skipped`), a wider scan that includes them (`:included`), or an inventory with no ignore rules to apply (`:all`).
  """
  @type ignored :: :skipped | :included | :all

  @typedoc "What a switcher fetch searched in a project: its root, how many files and which ones."
  @type coverage :: %{root: Root.t(), files: non_neg_integer(), ignored: ignored()}

  @typedoc "A project scan the switcher runs: the cached inventory, or the rescan that includes ignored files."
  @type scan :: :inventory | :with_ignored

  @typedoc """
  What the switcher searched when nothing matched: a project's files; only the listed rows (`count`) because the project's file list is not ready, there is no project, or the project service failed; or only the listed rows because a project scan failed with a message.
  """
  @type scope ::
          {:project, coverage()}
          | {:listed, non_neg_integer(), Root.t() | nil, availability()}
          | {:failed, non_neg_integer(), Root.t(), scan(), String.t()}

  @doc "Guidance when a project has not been opened."
  @spec no_project_message() :: String.t()
  def no_project_message, do: "No directory workspace active. Open a folder or switch project."

  @doc """
  The offer for a query that matched nothing, or `nil` for an empty query. `searched` says what was searched, such as `"3 files in this project"`.
  """
  @spec empty(String.t(), String.t(), availability()) :: Empty.t() | nil
  def empty(query, searched, availability \\ :project)
      when is_binary(query) and is_binary(searched) do
    with_name(query, fn name ->
      {guidance, rows} = next_steps(name, availability)
      why = "Searched #{searched}."

      %Empty{
        title: "Nothing matches #{Empty.quoted(name)}.",
        why: if(guidance, do: why <> " " <> guidance, else: why),
        rows: rows
      }
    end)
  end

  @doc """
  The switcher's offer for a query that matched nothing, or `nil` for an empty query.

  The why line names the scope the switcher searched (`scope/0`) and the project root. `folder` is the project-relative folder Create puts a bare name in, `""` for the root.
  """
  @spec switcher_empty(String.t(), scope(), String.t()) :: Empty.t() | nil
  def switcher_empty(query, scope, folder \\ "") when is_binary(query) and is_binary(folder) do
    with_name(query, fn name ->
      %Empty{
        title: "Nothing matches #{Empty.quoted(name)}.",
        why: searched(scope),
        rows: switcher_rows(name, scope, folder)
      }
    end)
  end

  @spec with_name(String.t(), (String.t() -> Empty.t())) :: Empty.t() | nil
  defp with_name(query, offer) do
    case String.trim(query) do
      "" -> nil
      name -> offer.(name)
    end
  end

  @spec searched(scope()) :: String.t()
  defp searched({:project, %{root: root, files: files, ignored: ignored}}),
    do:
      "Searched #{count(files, "file")} in this project#{ignored_coverage(ignored)}\nRoot: #{root.path}"

  defp searched({:listed, listed, %Root{path: path}, :project}),
    do:
      "Searched #{count(listed, "listed file")} only; the project's file list is not ready.\nRoot: #{path}"

  defp searched({:failed, listed, %Root{path: path}, scan, message}),
    do:
      "#{failed_scan(scan)}: #{message}\nSearched #{count(listed, "listed file")} only.\nRoot: #{path}"

  defp searched({:listed, listed, _root, :projectless}),
    do: "Searched #{count(listed, "open buffer")} only.\n" <> no_project_message()

  defp searched({:listed, listed, _root, {:unavailable, message}}),
    do: "Searched #{count(listed, "open buffer")} only.\n" <> message

  @spec failed_scan(scan()) :: String.t()
  defp failed_scan(:with_ignored), do: "Could not search ignored files"
  defp failed_scan(:inventory), do: "Could not list the project's files"

  @spec ignored_coverage(ignored()) :: String.t()
  defp ignored_coverage(:skipped), do: ". Ignored files were skipped."
  defp ignored_coverage(:included), do: ", ignored files included."
  defp ignored_coverage(:all), do: "."

  @spec switcher_rows(String.t(), scope(), String.t()) :: [Item.t()]
  defp switcher_rows(name, {:project, %{root: root, ignored: ignored}}, folder) do
    create_rows(name, root, folder, [search_row(name) | ignored_rows(name, ignored)])
  end

  defp switcher_rows(name, {:listed, _listed, %Root{} = root, :project}, folder),
    do: create_rows(name, root, folder, [search_row(name)])

  # A failed scan is not retried from here: the user changes the query or searches the project instead.
  defp switcher_rows(name, {:failed, _listed, %Root{} = root, _scan, _message}, folder),
    do: create_rows(name, root, folder, [search_row(name)])

  defp switcher_rows(name, {:listed, _listed, _root, availability}, _folder) do
    {_guidance, rows} = next_steps(name, availability)
    rows
  end

  @spec ignored_rows(String.t(), ignored()) :: [Item.t()]
  defp ignored_rows(name, :skipped),
    do: [Empty.row({:search_ignored, name}, "Search ignored files too", "rescan")]

  defp ignored_rows(_name, _ignored), do: []

  # The row names the path it acts on. A file already there is opened, never replaced, so the row says Open.
  # A path the project refuses (absolute, or outside the root) gets no row, since running it would be refused.
  @spec create_rows(String.t(), Root.t(), String.t(), [Item.t()]) :: [Item.t()]
  defp create_rows(name, root, folder, rest) do
    relative = create_path(name, folder)

    case Root.resolve_destination(root, relative) do
      {:ok, path} ->
        if File.regular?(path),
          do: [Empty.row({:create, relative}, "Open #{relative}", "existing file") | rest],
          else: [Empty.row({:create, relative}, "Create #{relative}", "new file") | rest]

      {:error, _reason} ->
        rest
    end
  end

  # A typed folder is the user's; a bare name goes in the best-guess folder.
  @spec create_path(String.t(), String.t()) :: String.t()
  defp create_path(name, folder) do
    if String.contains?(name, "/") or folder == "", do: name, else: Path.join(folder, name)
  end

  @spec search_row(String.t()) :: Item.t()
  defp search_row(name) do
    Empty.row(
      {:search_project, name},
      "Search the project for #{name}",
      Minga.Keymap.Active.leader_key(:search_project)
    )
  end

  @spec next_steps(String.t(), availability()) :: {String.t() | nil, [Item.t()]}
  defp next_steps(name, :project) do
    {nil,
     [
       Empty.row({:create, name}, "Create #{name}", "new file"),
       search_row(name)
     ]}
  end

  defp next_steps(_name, :projectless) do
    {no_project_message(),
     [
       Empty.command_row(:project_add, "Open a folder"),
       Empty.command_row(:project_switch, "Switch project")
     ]}
  end

  defp next_steps(_name, {:unavailable, message}), do: {message, []}

  @doc "Counts a noun for the why line: `1 open buffer`, `3 open buffers`, `1,204 files`."
  @spec count(non_neg_integer(), String.t()) :: String.t()
  def count(1, noun), do: "1 #{noun}"
  def count(n, noun) when is_integer(n) and n >= 0, do: "#{delimit(n)} #{noun}s"

  @spec delimit(non_neg_integer()) :: String.t()
  defp delimit(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.graphemes()
    |> Enum.chunk_every(3)
    |> Enum.map_join(",", &Enum.join/1)
    |> String.reverse()
  end

  @doc "Runs a next step after the picker closes."
  @spec run(Item.t(), MingaEditor.State.t()) :: MingaEditor.State.t()
  def run(%Item{id: {:next_step, {:create, relative}}}, state), do: create(state, relative)

  def run(%Item{id: {:next_step, {:search_project, query}}}, state),
    do: ProjectSearchSource.search(state, query)

  def run(%Item{id: {:next_step, {:search_ignored, query}}}, state),
    do: MingaEditor.FindFileWorkflow.open_switcher(state, query: query, include_ignored: true)

  def run(%Item{id: {:next_step, {:command, _command}}} = item, state),
    do: Empty.run_command(item, state)

  # Buffers open existing files, so Create makes the file and its folders first, as the file tree's New file does.
  # A file that already exists is opened, never touched; a folder is not a file to create.
  @spec create(MingaEditor.State.t(), String.t()) :: MingaEditor.State.t()
  defp create(state, relative) do
    case Project.workspace_root(state.interaction.project_server) do
      %Root{} = root ->
        case Root.resolve_destination(root, relative) do
          {:ok, path} -> create_at(state, relative, path)
          {:error, reason} -> could_not_create(state, relative, relative, reason)
        end

      nil ->
        NoticeWorkflow.publish(state, "Open a directory workspace to create a file")
    end
  end

  @spec create_at(MingaEditor.State.t(), String.t(), String.t()) :: MingaEditor.State.t()
  defp create_at(state, relative, path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular}} -> open(state, path, relative)
      {:ok, %File.Stat{}} -> NoticeWorkflow.publish(state, "#{relative} is not a file")
      {:error, :enoent} -> create_file(state, path, relative)
      {:error, reason} -> could_not_create(state, path, relative, reason)
    end
  end

  @spec create_file(MingaEditor.State.t(), String.t(), String.t()) :: MingaEditor.State.t()
  defp create_file(state, path, relative) do
    backend = state.interaction.file_tree_new_file_backend

    with :ok <- backend.mkdir_p(Path.dirname(path)),
         :ok <- backend.touch(path) do
      open(state, path, relative)
    else
      {:error, reason} -> could_not_create(state, path, relative, reason)
    end
  end

  @spec open(MingaEditor.State.t(), String.t(), String.t()) :: MingaEditor.State.t()
  defp open(state, path, relative) do
    case MingaEditor.Handlers.BufferRegistry.open_or_activate_path(state, path) do
      {:ok, new_state, _pid, _status} -> new_state
      {:error, reason} -> could_not_create(state, path, relative, reason)
    end
  end

  @spec could_not_create(MingaEditor.State.t(), String.t(), String.t(), term()) ::
          MingaEditor.State.t()
  defp could_not_create(state, path, relative, reason) do
    Minga.Log.warning(:editor, "Could not create #{path}: #{inspect(reason)}")
    NoticeWorkflow.publish(state, "Could not create #{relative}")
  end
end
