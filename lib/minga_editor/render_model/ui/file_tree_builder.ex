defmodule MingaEditor.RenderModel.UI.FileTreeBuilder do
  @moduledoc false

  alias Minga.Diagnostics, as: DiagnosticStore
  alias Minga.Keymap.Scope
  alias Minga.Language
  alias Minga.LSP.SyncServer
  alias Minga.Project.FileTree
  alias Minga.RenderModel.UI.FileTree, as: FileTreeModel
  alias Minga.RenderModel.UI.EmptyList.Action
  alias Minga.RenderModel.UI.FileTree.Editing, as: FileTreeEditingModel
  alias Minga.RenderModel.UI.FileTree.Flags, as: FileTreeFlagsModel
  alias Minga.RenderModel.UI.FileTree.Row, as: FileTreeRowModel
  alias MingaEditor.FileTree.Diagnostics, as: FileTreeDiagnostics
  alias MingaEditor.FileTree.Row
  alias MingaEditor.FileTree.Rows
  alias MingaEditor.FileTree.EmptyFolder
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias Minga.Language.Devicon
  alias MingaEditor.UI.Theme

  # Named folders resolved via Devicon.folder_icon_and_color/1

  @spec build(Context.t()) :: FileTreeModel.t()
  def build(%Context{workspace: %{file_tree: %FileTreeState{} = file_tree}} = ctx) do
    status = presented_status(ctx, file_tree)

    case {status, FileTreeState.tree(file_tree)} do
      {:hidden, %FileTree{entries: [_ | _]} = tree} ->
        build_full(tree, file_tree, ctx, :hidden)

      {:hidden, _tree} ->
        build_hidden(file_tree.project_root)

      {:ready, %FileTree{entries: entries} = tree} when is_list(entries) ->
        build_full(tree, file_tree, ctx, :ready)

      {:ready, %FileTree{entries: nil}} ->
        build_state(file_tree, :loading)

      {:empty, _tree} ->
        build_empty(file_tree, ctx)

      {status, _tree} ->
        build_state(file_tree, status)
    end
  end

  def build(%Context{workspace: %{file_tree: %{project_root: root_path}}}) do
    build_hidden(root_path)
  end

  def build(%Context{}) do
    build_hidden(nil)
  end

  @doc "Returns a compact dependency key for `SurfaceCache` and `FileTreeEncoder`."
  @spec dep_key(Context.t()) :: term()
  def dep_key(%Context{workspace: %{file_tree: %FileTreeState{} = file_tree}} = ctx) do
    status = presented_status(ctx, file_tree)

    case {status, FileTreeState.tree(file_tree)} do
      {row_status, %FileTree{} = tree}
      when (row_status == :hidden and tree.entries != [] and is_list(tree.entries)) or
             (row_status == :ready and is_list(tree.entries)) ->
        active_path = active_buffer_path(ctx)
        dirty_rev = Map.get(ctx.intent.frame, :dirty_paths_rev, 0)
        diag_ver = Map.get(ctx.intent.frame.store_versions, :diagnostics)
        badge_ver = Map.get(ctx.intent.frame.store_versions, :extension_badges)
        git_ver = Map.get(ctx.intent.frame.store_versions, :git_tracker)
        gen = FileTreeState.presentation_generation(file_tree)
        focused? = FileTreeState.focused?(file_tree)
        local_nav? = local_navigation?(file_tree)
        selected_id = selected_row_id(tree)

        editing_key =
          case FileTreeState.editing(file_tree) do
            nil -> nil
            %{type: type, text: text, token: token, index: idx} -> {type, text, token, idx}
          end

        structural = {
          gen,
          tree.root,
          tree.width,
          row_status,
          local_nav?,
          active_path,
          dirty_rev,
          diag_ver,
          badge_ver,
          git_ver,
          file_tree.git_status_version,
          file_tree.admitted_git_status_version,
          editing_key,
          ctx.intent.frame.theme.name,
          FileTreeState.content_revision(file_tree)
        }

        selection = {gen, selected_id, focused?}
        {:ready, structural, selection}

      {:hidden, _tree} ->
        {:ready, {:hidden, file_tree.project_root}, {0, "", false}}

      {other_status, _tree} ->
        {:state, FileTreeState.presentation_generation(file_tree), file_tree.project_root,
         FileTreeState.width(file_tree), other_status, FileTreeState.focused?(file_tree),
         FileTreeState.empty_selected(file_tree)}
    end
  end

  def dep_key(%Context{workspace: %{file_tree: %{project_root: root_path}}}),
    do: {:ready, {:hidden, root_path}, {0, "", false}}

  def dep_key(%Context{}), do: {:ready, {:hidden, nil}, {0, "", false}}

  @spec presented_status(Context.t(), FileTreeState.t()) :: FileTreeState.status()
  defp presented_status(
         %Context{intent: %{frame: %{active_left_sidebar: %{id: "file_tree"}}}},
         tree
       ),
       do: FileTreeState.status(tree)

  defp presented_status(_ctx, _tree), do: :hidden

  @spec build_full(FileTree.t(), FileTreeState.t(), Context.t(), FileTreeModel.status()) ::
          FileTreeModel.t()
  defp build_full(tree, file_tree, ctx, status) do
    active_path = active_buffer_path(ctx)
    dirty_path_set = dirty_paths(ctx)
    diagnostics = file_tree_diagnostics(tree.root)

    rows =
      Rows.from_tree(tree,
        active_path: active_path,
        dirty_paths: dirty_path_set,
        editing: FileTreeState.editing(file_tree),
        focused: FileTreeState.focused?(file_tree),
        git_status: tree.git_status,
        diagnostics: diagnostics,
        heat_levels: file_tree_heat_levels(),
        selected_index: tree.cursor
      )

    # One filetype read per row, against one registry snapshot for the frame.
    filetypes = rows |> Enum.map(&filetype_subject/1) |> Language.detect_filetypes()
    theme = ctx.intent.frame.theme
    rows = Enum.zip_with(rows, filetypes, &row_model(&1, &2, theme))

    %FileTreeModel{
      root_path: tree.root,
      generation: FileTreeState.presentation_generation(file_tree),
      tree_width: tree.width,
      status: status,
      focused?: FileTreeState.focused?(file_tree),
      local_navigation?: local_navigation?(file_tree),
      selected_id: selected_row_id(tree),
      rows: rows
    }
  end

  @spec build_empty(FileTreeState.t(), Context.t()) :: FileTreeModel.t()
  defp build_empty(%FileTreeState{} = file_tree, ctx) do
    root = empty_root(file_tree)
    frame = ctx.intent.frame
    vim_state = if frame.editing_model == :cua, do: :cua, else: :normal

    bindings =
      Scope.single_key_bindings(:file_tree, vim_state, keymap_server: frame.keymap_server)

    %{
      build_state(file_tree, :loading)
      | status: :empty,
        root_path: root,
        empty: EmptyFolder.empty_list(root, FileTreeState.empty_selected(file_tree), bindings),
        close_hint: %Action{
          id: "tree_close:#{FileTreeState.presentation_generation(file_tree)}",
          key: EmptyFolder.key_hint(bindings, :tree_close),
          label: "close"
        }
    }
  end

  @spec build_state(FileTreeState.t(), FileTreeState.status()) :: FileTreeModel.t()
  defp build_state(%FileTreeState{} = file_tree, status) do
    %FileTreeModel{
      root_path: file_tree.project_root,
      generation: FileTreeState.presentation_generation(file_tree),
      tree_width: FileTreeState.width(file_tree),
      status: status,
      focused?: FileTreeState.focused?(file_tree),
      selected_id: "",
      rows: []
    }
  end

  # The folder the tree shows, which is the project root until the tree is rooted elsewhere.
  @spec empty_root(FileTreeState.t()) :: String.t() | nil
  defp empty_root(file_tree) do
    case FileTreeState.tree(file_tree) do
      %FileTree{root: root} -> root
      nil -> file_tree.project_root
    end
  end

  @spec build_hidden(String.t() | nil) :: FileTreeModel.t()
  defp build_hidden(root_path) do
    %FileTreeModel{root_path: root_path, status: :hidden}
  end

  # Directories take their icon from the folder name, so they need no filetype.
  @spec filetype_subject(Row.t()) :: String.t() | nil
  defp filetype_subject(%Row{directory?: true}), do: nil
  defp filetype_subject(%Row{name: name}), do: name

  @spec row_model(Row.t(), atom(), Theme.t()) :: FileTreeRowModel.t()
  defp row_model(%Row{} = row, filetype, %Theme{} = theme) do
    {icon, icon_color} = row_icon_and_color(row, filetype, theme)

    %FileTreeRowModel{
      id: row.id,
      path: row.path,
      name: row.name,
      icon: icon,
      icon_color: icon_color,
      flags: %FileTreeFlagsModel{
        directory?: row.directory?,
        expanded?: row.expanded?,
        active?: row.active?,
        dirty?: row.dirty?,
        last_child?: row.last_child?
      },
      git_status: row.git_status,
      diagnostics: FileTreeDiagnostics.to_tuple(row.diagnostics),
      heat_level: row.heat_level,
      depth: row.depth,
      guides: row.guides,
      editing: editing_model(row.editing)
    }
  end

  @spec editing_model(FileTreeState.editing() | nil) :: FileTreeEditingModel.t() | nil
  defp editing_model(nil), do: nil

  defp editing_model(%{type: type, text: text, token: token}),
    do: %FileTreeEditingModel{type: type, text: text, token: token}

  @spec row_icon_and_color(Row.t(), atom(), Theme.t()) :: {String.t(), non_neg_integer()}
  defp row_icon_and_color(%Row{directory?: true, name: name}, _filetype, _theme),
    do: Devicon.folder_icon_and_color(name)

  defp row_icon_and_color(%Row{}, filetype, theme),
    do: {Devicon.icon(filetype), Theme.icon_color(theme, filetype)}

  @spec active_buffer_path(Context.t()) :: String.t() | nil
  defp active_buffer_path(%Context{intent: %{frame: frame}}) do
    Map.get(frame, :active_buffer_path)
  end

  @spec file_tree_diagnostics(String.t()) :: %{String.t() => FileTreeDiagnostics.t()}
  defp file_tree_diagnostics(root) when is_binary(root) do
    root
    |> SyncServer.path_to_uri()
    |> DiagnosticStore.count_tuples_by_uri_prefix()
    |> Map.new(fn {uri, counts} ->
      {SyncServer.uri_to_path(uri), FileTreeDiagnostics.new(counts)}
    end)
  rescue
    ArgumentError -> %{}
  catch
    :exit, _ -> %{}
  end

  # Extension-contributed familiarity/heat levels by absolute file path. A
  # single bulk read; directory roll-up happens in `Rows.from_tree`.
  @spec file_tree_heat_levels() :: %{String.t() => 0..4}
  defp file_tree_heat_levels do
    Minga.Extension.Badge.file_levels_map()
  rescue
    _ -> %{}
  catch
    :exit, _ -> %{}
  end

  @spec selected_row_id(FileTree.t()) :: String.t()
  defp selected_row_id(%FileTree{entries: entries, cursor: cursor}) when is_list(entries) do
    case Enum.at(entries, cursor) do
      nil -> ""
      entry -> Row.id_for(entry)
    end
  end

  @spec local_navigation?(FileTreeState.t()) :: boolean()
  defp local_navigation?(%FileTreeState{} = file_tree) do
    FileTreeState.focused?(file_tree) and file_tree.interaction == :browse
  end

  @spec dirty_paths(Context.t()) :: MapSet.t(String.t())
  defp dirty_paths(%Context{intent: %{frame: frame}}) do
    Map.get(frame, :dirty_paths, MapSet.new())
  end
end
