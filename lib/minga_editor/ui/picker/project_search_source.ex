defmodule MingaEditor.UI.Picker.ProjectSearchSource do
  @moduledoc """
  Picker source for project-wide search results.

  The scan runs off the editor input path: this source is async, so
  `PickerUI.open/3` shows the picker immediately with a "Searching…" indicator
  and `async_fetch/1` runs `Minga.Project.ProjectSearch.search/2` in a background
  task. The query and authorized root are captured together in the picker context. Each match is
  embedded directly in its `Item.id`, so selecting a result resolves the file and
  position without a separate cached-results lookup. When the in-process result
  cap is hit, the fetch reports a truncated status.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Buffer
  alias Minga.Language
  alias Minga.Language.Devicon
  alias Minga.Project
  alias Minga.Project.ProjectSearch
  alias Minga.Project.Root
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Empty
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.LocationSource
  alias MingaEditor.UI.Picker.Source

  @truncated_status "Results truncated to #{ProjectSearch.max_results()}"

  @impl true
  @spec title() :: String.t()
  def title, do: "Search project"

  @impl true
  @spec row_layout() :: Source.row_layout()
  def row_layout, do: :aligned_rail

  @impl true
  @spec label_style() :: Source.label_style()
  def label_style, do: :monospaced

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "jump"

  @impl true
  @spec opens_in_window?() :: boolean()
  def opens_in_window?, do: true

  @impl true
  @spec preview?() :: boolean()
  def preview?, do: true

  @impl true
  @spec async?() :: boolean()
  def async?, do: true

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(ctx) do
    case async_fetch(ctx) do
      {:ok, items, _meta} -> items
      {:error, _reason} -> []
    end
  end

  @impl true
  @spec async_fetch(Context.t()) ::
          {:ok, [Item.t()], Source.fetch_meta()} | {:error, String.t()}
  def async_fetch(%Context{
        picker_ui: %{context: %{project_query: query, project_root: root} = context}
      }),
      do: fetch_query(query, root, Map.get(context, :search_executable))

  def async_fetch(%Context{search: %{project_query: query}} = ctx)
      when is_binary(query) and query != "",
      do: fetch_query(query, Project.workspace_root(ctx.project_server), nil)

  def async_fetch(_ctx), do: {:ok, [], %{}}

  @spec fetch_query(String.t(), Root.t() | nil, {:rg | :grep, String.t()} | :none | nil) ::
          {:ok, [Item.t()], Source.fetch_meta()} | {:error, String.t()}
  defp fetch_query("", _root, _executable), do: {:ok, [], %{}}
  defp fetch_query(query, root, executable), do: search_project(query, root, executable)

  @doc "The query captured for this fetch, not the last search in the workspace."
  @spec fetch_identity(Context.t()) :: String.t() | nil
  def fetch_identity(%Context{picker_ui: %{context: %{project_query: query}}}), do: query
  def fetch_identity(%Context{}), do: nil

  @spec search_project(String.t(), Root.t() | nil, {:rg | :grep, String.t()} | :none | nil) ::
          {:ok, [Item.t()], Source.fetch_meta()} | {:error, String.t()}
  defp search_project(_query, nil, _executable),
    do: {:error, "Open a directory workspace to search its files"}

  defp search_project(query, %Root{path: path} = root, executable) do
    result =
      if executable,
        do: ProjectSearch.search(query, root, executable),
        else: search_module().search(query, root)

    case result do
      {:ok, matches, truncated?, coverage, searched_files} ->
        {:ok, build_items(matches, path), fetch_meta(truncated?, root, coverage, searched_files)}

      {:error, message} ->
        {:error, message}
    end
  end

  @search_ignored {"-u", "Search ignored files too", "-- -u"}
  @search_hidden {"--hidden", "Search hidden files too", "--hidden"}

  @doc """
  When a scan finds no matches, names its file coverage and offers only wider choices. A retry adds the missing option without changing the pattern or its filters. If the scan already included ignored and hidden files, the one row edits the search instead.
  """
  @impl true
  @spec empty(Empty.request()) :: Empty.t() | nil
  def empty(%{context: %{project_query: query, project_search: {root, coverage, searched_files}}})
      when is_binary(query) and query != "" do
    {pattern, flags} = ProjectSearch.parse_query(query)
    {why, widen} = wider_searches(coverage)

    %Empty{
      title: "No results#{searched_count(searched_files)} for #{Empty.quoted(pattern)}.",
      why: "#{why}\nKeep typing to change the query.\nRoot: #{root.path}",
      rows: next_steps(widen, pattern, flags, query, root)
    }
  end

  def empty(%{context: %{project_query: "", project_root: %Root{path: path}}}) do
    %Empty{title: "Search project", why: "Type a query to search.\nRoot: #{path}", rows: []}
  end

  def empty(%{context: %{project_query: "", project_root: nil}}) do
    %Empty{
      title: "Search project",
      why: "Open a directory workspace to search its files",
      rows: []
    }
  end

  def empty(_request), do: nil

  @spec wider_searches(ProjectSearch.coverage()) ::
          {String.t(), [{String.t(), String.t(), String.t()}]}
  defp wider_searches(:visible) do
    {"Ignored and hidden files were skipped.",
     [@search_ignored, @search_hidden, {"-uu", "Search all files", "-- -uu"}]}
  end

  defp wider_searches(:with_ignored), do: {"Hidden files were skipped.", [@search_hidden]}

  defp wider_searches(:with_hidden), do: {"Ignored files were skipped.", [@search_ignored]}

  defp wider_searches(:all), do: {"Ignored and hidden files were included.", []}

  @spec next_steps(
          [{String.t(), String.t(), String.t()}],
          String.t(),
          [String.t()],
          String.t(),
          Root.t()
        ) ::
          [Item.t()]
  defp next_steps([], _pattern, _flags, query, root),
    do: [
      Empty.row(
        {:edit, query, root},
        "Change the search",
        Minga.Keymap.Active.leader_key(:search_project)
      )
    ]

  defp next_steps(widen, pattern, flags, _query, root) do
    for {flag, label, key} <- widen do
      query = pattern <> " -- " <> Enum.join(flags ++ [flag], " ")
      Empty.row({:search, query, root}, label, key)
    end
  end

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: {:next_step, {:search, query, root}}}, state),
    do: search(state, query, root)

  def on_select(%Item{id: {:next_step, {:edit, query, root}}}, state),
    do: search(state, query, root)

  def on_select(%Item{id: %{file: _file} = match}, state) do
    open_match(state, match)
  end

  def on_select(_item, state), do: state

  @impl true
  @spec actions(Item.t()) :: [Source.action_entry()]
  def actions(%Item{id: %{file: _file, line: _line}}), do: LocationSource.location_actions()
  def actions(_item), do: []

  @impl true
  @spec on_action(term(), Item.t(), term()) :: term()
  def on_action(:open, item, state), do: on_select(item, state)

  def on_action(:open_split, item, state) do
    state
    |> Source.split_vertical_focused()
    |> then(&on_select(item, &1))
  end

  def on_action(:copy_location, %Item{id: %{file: file, line: line}}, state),
    do: LocationSource.copy_location(state, file, line)

  def on_action(_action, _item, state), do: state

  @impl true
  @spec action_disposition(term(), Item.t()) :: Source.action_disposition()
  def action_disposition(action, item), do: LocationSource.action_disposition(action, item)

  @doc "Captures the authorized root and query together when starting project search."
  @spec query_context(MingaEditor.State.t(), String.t()) :: map()
  def query_context(state, query),
    do: %{
      project_query: query,
      project_root: Project.workspace_root(state.interaction.project_server)
    }

  @doc "Opens project search in the active, explicitly authorized directory workspace."
  @spec search(MingaEditor.State.t(), String.t()) :: MingaEditor.State.t()
  def search(state, query) when is_binary(query) do
    %{project_root: root} = query_context(state, query)
    search(state, query, root)
  end

  @spec search(MingaEditor.State.t(), String.t(), Root.t() | nil) :: MingaEditor.State.t()
  defp search(state, query, root) do
    %{
      state
      | workspace:
          MingaEditor.Session.State.set_search(
            state.workspace,
            MingaEditor.State.Search.set_project_query(state.workspace.search, query)
          )
    }
    |> MingaEditor.PickerUI.open(__MODULE__, %{project_query: query, project_root: root})
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  # The search runs in `root` and reports paths relative to it, so each item carries the absolute path.
  # Opening and previewing a match then never depend on the editor's working directory.
  @spec build_items([ProjectSearch.match()], String.t()) :: [Item.t()]
  defp build_items(matches, root) do
    Enum.map(matches, fn match ->
      abs_path = Path.expand(match.file, root)
      filename = Path.basename(match.file)
      ft = Language.detect_filetype(filename)
      {icon, color} = Devicon.icon_and_color(ft)
      label = "#{icon} #{match.file}:#{match.line}"
      desc = String.trim(match.text)

      %Item{
        id: %{match | file: abs_path},
        label: label,
        description: desc,
        icon_color: color,
        search_text: "#{abs_path}:#{match.line} #{desc}"
      }
    end)
  end

  @spec searched_count(ProjectSearch.searched_files()) :: String.t()
  defp searched_count(nil), do: " (file count unavailable)"
  defp searched_count(1), do: " in 1 file"
  defp searched_count(count), do: " in #{count} files"

  # Tests swap the search for a stub, so a storyboard scenario never spawns ripgrep while tests run concurrently.
  @spec search_module() :: module()
  defp search_module, do: Application.get_env(:minga, :project_search_module, ProjectSearch)

  @spec fetch_meta(boolean(), Root.t(), ProjectSearch.coverage(), ProjectSearch.searched_files()) ::
          Source.fetch_meta()
  defp fetch_meta(true, root, coverage, searched_files),
    do: %{status: @truncated_status, project_search: {root, coverage, searched_files}}

  defp fetch_meta(false, root, coverage, searched_files),
    do: %{project_search: {root, coverage, searched_files}}

  @spec open_match(map(), ProjectSearch.match()) :: map()
  defp open_match(state, match) do
    abs_path = Path.expand(match.file)
    line = max(match.line - 1, 0)
    col = match.col

    case MingaEditor.Handlers.BufferRegistry.open_or_activate_path(state, abs_path) do
      {:ok, new_state, pid, _status} ->
        Buffer.move_to(pid, {line, col})
        new_state

      {:error, reason} ->
        Minga.Log.error(:editor, "Failed to open file: #{inspect(reason)}")
        state
    end
  end
end
